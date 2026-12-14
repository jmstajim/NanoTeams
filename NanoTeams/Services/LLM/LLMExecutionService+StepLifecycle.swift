import Foundation

/// Extension containing the step execution lifecycle: setup, tool loop, and error
/// recovery. Extracted from the main LLMExecutionService file for SRP.
extension LLMExecutionService {

    // MARK: - Step Execution

    /// Starts LLM execution for a step if it's in the running state.
    func startStepExecution(
        stepID: String,
        taskID: Int,
        task: NTMSTask,
        runIndex: Int,
        stepIndex: Int
    ) {
        let stepKey = TaskStepKey(taskID: taskID, stepID: stepID)
        // Cancel any still-registered execution for this key BEFORE replacing the
        // entry. The pre-fix order replaced first and then cancelled — which
        // targeted the FRESH state's nil runningTask, silently leaking the
        // previous execution on a same-key re-entry.
        executionStates[stepKey]?.runningTask?.cancel()
        executionStates[stepKey] = StepExecutionState()
        guard let delegate else { return }
        guard let workFolderRoot = delegate.workFolderURL else { return }
        guard task.runs.indices.contains(runIndex),
              task.runs[runIndex].steps.indices.contains(stepIndex),
              task.runs[runIndex].steps[stepIndex].status == .running else { return }

        let step = task.runs[runIndex].steps[stepIndex]
        let stepRuntime = resolveStepRuntime(
            step: step, task: task, runID: task.runs[runIndex].id,
            workFolderRoot: workFolderRoot, delegate: delegate)
        let globalConfig = stepRuntime.globalConfig
        let effectiveConfig = stepRuntime.effectiveConfig
        let client = stepRuntime.client
        var tools = stepRuntime.tools
        let runtime = stepRuntime.runtime
        let networkLogger = stepRuntime.networkLogger
        let supervisorMode = stepRuntime.supervisorMode
        let roleForMessage = stepRuntime.roleForMessage
        let isAutovisor = stepRuntime.resolvedTeam?.templateID == AutovisorConstants.teamTemplateID
        if isAutovisor {
            executionStates[stepKey]?.autovisorToolsSnapshot = .init(
                humanPresent: stepRuntime.humanPresent,
                macOSPolicy: stepRuntime.macOSPolicy)
        }

        // Re-entry: continue the conversation this step actually sent instead of
        // re-synthesizing one. `resume` is nil only for a genuinely fresh step.
        // The two re-entry triggers are made mutually exclusive below: an
        // UNDELIVERED answer outranks a revision comment.
        let resumeConversation = ConversationReplay.resume(from: step)
        // `.legacyConversation` is a documented guaranteed prefix-cache miss ("not byte-identical
        // to what was sent"). Recording WHERE the conversation came from is what lets the
        // detector tell that apart from a genuinely fresh step, which is inherent and never
        // reported — the two are otherwise both "this step's first request".
        executionStates[stepKey]?.replaySource = resumeConversation?.source
        // `supervisorAnswerPendingDelivery`, NOT the answer itself: `supervisorAnswer` is
        // a display field that survives until the NEXT park, so keying on it made this a
        // standing condition — every later re-entry of the same step (an ordinary
        // pause/resume was enough) re-appended the identical `ask_supervisor` envelope and
        // the model executed the instruction again. Observed in the wild as a role
        // submitting its deliverable twice.
        let hasSupervisorAnswer =
            step.supervisorAnswerPendingDelivery && step.effectiveSupervisorAnswer != nil
        // Derived from the branch above rather than re-testing the answer, so a DELIVERED
        // answer no longer outranks a fresh revision: "Request Changes" on a step that had
        // ever been answered used to replay the stale answer instead of the feedback.
        let hasRevisionFeedback = step.revisionComment != nil && !hasSupervisorAnswer

        let taskHandle = Task { [weak self] in
            guard let self else { return }

            // A conversation built from scratch shares nothing with what this step sent in a
            // previous run, so the ledger's chain for this owner is not a baseline — it is a
            // different conversation that happens to carry the same owner key. Dropping it is
            // what makes `.firstRequestForOwner`, and its exemption, reachable at all.
            //
            // Runs BEFORE the config block below on purpose: `preflightCheck` can replace
            // `effectiveConfig` with `globalConfig`, and a role override can be edited between
            // runs, so a `(server, model)`-keyed drop would clear one slot and leave the stale
            // chain live under the other. Owner-scoped makes that trap unrepresentable.
            await self.forgetPrefixChainForFreshConversation(stepID: stepID, taskID: taskID)

            // Resolve effective config with provider-aware pre-flight check. The slot travels
            // with whichever config won, so a refusal names the place the person fixes it.
            var config: LLMConfig
            let slot: ModelNotServed.Slot
            if effectiveConfig.provider != globalConfig.provider
                || effectiveConfig.baseURLString != globalConfig.baseURLString
            {
                // Different provider or server — pre-flight check needed
                let preflight = await Self.preflightCheck(
                    effectiveConfig: effectiveConfig,
                    globalConfig: globalConfig,
                    stepID: stepID,
                    taskID: taskID,
                    service: self
                )
                config = preflight.config
                slot = preflight.slot
            } else {
                config = effectiveConfig
                slot = stepRuntime.effectiveSlot
            }

            // The served model, AFTER the config is final and BEFORE the mode is resolved and
            // pinned. On a server that chooses its own model (Splash), automatically select the
            // model it currently serves when the configured name is blank or stale, so the
            // tool-calling probe checks the actual served model instead of answering `nil` and
            // pinning prompt-taught for the life of the step. Another server answering on the
            // address still fails here before anything is sent. Re-entries resolve too, keeping
            // their pinned transcript mode.
            switch await self.resolveServedModel(config: config, client: client) {
            case .resolved(let resolvedConfig):
                config = resolvedConfig
            case .foreignServer(let message):
                await self.completeStepFailure(
                    stepID: stepID, taskID: taskID, errorMessage: message)
                return
            }

            // Re-evaluate vision availability AFTER `preflightCheck` and `resolveServedModel` so
            // `analyze_image` stays advertised when the step's own model reports `vision: true`
            // (even with `Settings → Vision` off) and is withheld if preflight fell back from a
            // vision override onto a text-only global model. On Splash, `resolveServedModel` has
            // already populated `mainModelVisionCache` via `noteServedModel` (zero extra probes).
            var resolvedVisionAvailable = stepRuntime.resolvedVisionAvailable
            if stepRuntime.roleHoldsAnalyzeImage {
                let visionAvailable = await self.isVisionAvailable(
                    for: config, client: client, stepKey: stepKey)
                if visionAvailable != resolvedVisionAvailable {
                    resolvedVisionAvailable = visionAvailable
                    let liveMacOSPolicy = delegate.macOSIntegrationsPolicy
                    tools = self.resolveStepTools(
                        roleDefinition: stepRuntime.roleDefinition,
                        roleForMessage: roleForMessage,
                        team: stepRuntime.resolvedTeam,
                        humanPresent: stepRuntime.humanPresent,
                        workSuperseded: stepRuntime.workSuperseded,
                        mcpTools: stepRuntime.mcpTools,
                        storage: stepRuntime.storage,
                        mainModelSupportsVision: visionAvailable)
                    if isAutovisor {
                        executionStates[stepKey]?.autovisorToolsSnapshot = .init(
                            humanPresent: stepRuntime.humanPresent,
                            macOSPolicy: liveMacOSPolicy)
                    }
                }
            }

            // The tool-calling mode, AFTER the config is final: the probe is keyed by
            // (server, model), and `preflightCheck` above can have swapped the override's for
            // the global's. A re-entry continues under the mode its transcript was written in
            // (`replayToolCallingMode`); only a genuinely fresh step asks the provider, and
            // pins the answer on the step so every later entry of this conversation agrees.
            // "Re-entry" is the replay's own answer (`resumeConversation`), not the record's
            // emptiness: a record holding only notes to the person replays nothing, and is fresh.
            let toolCallingMode: ToolCallingMode
            if resumeConversation != nil, let pinned = step.replayToolCallingMode {
                toolCallingMode = pinned
            } else {
                toolCallingMode = await self.resolveToolCallingMode(config: config, stepKey: stepKey)
                await self.pinToolCallingMode(stepID: stepID, taskID: taskID, mode: toolCallingMode)
            }
            config.toolCallingMode = toolCallingMode

            // Rendered HERE, after the mode is known, because the `{toolCalling}` chip is a
            // function of it. It used to be rendered before this task opened — before
            // `preflightCheck` could even change the config — which was harmless only while
            // the prompt depended on nothing the config decided.
            let fullConversation = self.buildChatMessages(
                for: task, stepID: stepID, tools: tools, supervisorMode: supervisorMode,
                toolCallingMode: toolCallingMode)

            // Pin the resolved (base, model) as in-use for this step so a
            // residency reconcile fired by another engine's transition can't
            // unload the model this step will reuse across tool-execution gaps.
            self.recordActiveModel(stepID: stepID, taskID: taskID, config: config)

            var cumulativeUsage = TokenUsage()
            // Declared outside the `do` so the cancellation arm can persist it: a pause
            // must leave behind the conversation the step was mid-way through, or resume
            // re-synthesizes and loses the working history.
            var conversation: [ChatMessage] = []

            do {
                // LLM run with tool loop, capped to prevent infinite cycling.
                var safetyIterations = 0
                // The write guard names files as the file tools resolve them, so two spellings
                // of one path are one file (`ToolCallTracker.fileKey`).
                let tracker = ToolCallTracker(fileResolver: .fileTools(workFolderRoot: workFolderRoot))
                let memoryStore = MemoryTagStore(workFolderRoot: workFolderRoot)
                var llmErrorCount = 0

                // Re-entry replays the transcript this step actually sent and appends
                // the new turn — an append-only, byte-identical prefix, so the server's
                // prompt cache re-evaluates only what's new.
                //
                // The fall-through is `ConversationReplay`, NOT a `PromptBuilder` rebuild.
                // `buildChatMessages` never reads `step.llmConversation` or
                // `step.toolCalls`; it reads `step.messages`, which in a Harmony tool loop
                // receives nothing for envelope-only assistant turns and never receives
                // tool results at all. Rebuilding there silently dropped the entire
                // working history — every read, every write, every denied command — so the
                // model re-did the work it had already done.
                if let resume = resumeConversation, hasSupervisorAnswer {
                    // Append-only continuation: everything already processed, plus the
                    // answer as the tool result resolving the pending `ask_supervisor`.
                    // The `.supervisorAnswer` LLMMessage was appended to
                    // `step.llmConversation` atomically by
                    // `StepMessagingService.answerSupervisorQuestion`, so no
                    // duplicate append here. (Auto-answer path appends from
                    // `handleAutoSupervisorAnswer` within the same iteration
                    // and doesn't re-enter through here.)
                    //
                    // ONE-SHOT. `persistWireTranscript` clears
                    // `supervisorAnswerPendingDelivery` in the same mutation that stores
                    // the transcript containing this envelope, so the next re-entry of
                    // this step takes the plain-replay branch below instead of appending
                    // the answer a second time.
                    let rawAnswer = step.effectiveSupervisorAnswer ?? ""
                    let answer = isAutovisor ? AutovisorClockContext.prepending(to: rawAnswer) : rawAnswer
                    let answerJSON = self.buildCollaborationToolResult(
                        toolName: ToolNames.askSupervisor,
                        response: answer)
                    // The answer REPLACES the `{"status":"pending"}` placeholder the park left
                    // under the ask's id (`SupervisorAskWireResolution` — the auto-answer path's
                    // producer too). Only a transcript persisted before ids rode the wire has no
                    // placeholder to resolve; there the answer is appended and pairs with the
                    // preceding turn's ask positionally (`NativeToolTurnPairing`).
                    var resumed = resume.messages
                    if !SupervisorAskWireResolution.resolve(
                        ids: SupervisorAskWireResolution.pendingAskCallIDs(in: resumed),
                        with: answerJSON, in: &resumed)
                    {
                        resumed.append(ChatMessage(role: .tool, content: answerJSON))
                    }
                    conversation = resumed
                } else if let resume = resumeConversation, hasRevisionFeedback,
                          let feedback = step.revisionComment {
                    // `revisionComment` is raw by contract, but tasks persisted by older
                    // builds stored the already-prefixed message content in it —
                    // `rawFeedback` strips before prefixing so legacy data can't resurrect
                    // the doubled "Supervisor Feedback: Supervisor Feedback:" output.
                    let outbound = MessageSourceContext.supervisorFeedbackPrefix
                        + MessageSourceContext.rawFeedback(feedback)
                    conversation = resume.messages
                        + [ChatMessage(role: .user, content: outbound)]
                    // Persist to llmConversation for activity feed display.
                    // `.supervisorFeedback` renders it as the Supervisor's own utterance —
                    // crowned bubble, no secondary label, and the `Supervisor Feedback: `
                    // marker above stripped for display only (it stays on the wire, where
                    // it is what separates this turn from the tool result before it).
                    // A `sourceContext` of some kind is mandatory, not decorative: without
                    // one, `sourceContextDisplayLabel` falls back to the generic
                    // "(consultation)" for any message carrying a `sourceRole`.
                    await self.appendLLMMessage(
                        stepID: stepID, taskID: taskID, role: .user,
                        content: outbound,
                        sourceRole: .supervisor,
                        sourceContext: .supervisorFeedback,
                        authorLabel: step.revisionCommentAuthor,
                        isFromAutomatedSupervisor: step.revisionCommentIsFromAutomatedSupervisor)
                } else if let resume = resumeConversation {
                    // A step that suspended WITHOUT a Supervisor answer or a
                    // revision — an ordinary pause, or a stop/resume — still has
                    // a transcript, and it is still the byte-identical prefix the
                    // server holds. Before this branch it fell through to
                    // `fullConversation`, discarding every read, write and denial
                    // the step had accumulated: the same history loss the
                    // stateless work fixed for the other two re-entry doors, just
                    // through a third one. Nothing is appended — resuming a pause
                    // adds no new turn.
                    conversation = resume.messages
                } else {
                    conversation = fullConversation
                    if hasRevisionFeedback, let feedback = step.revisionComment {
                        // No transcript to replay, so the branch above could not fire and
                        // the correction had no feed bubble at all — the case is a step
                        // corrected before it ever completed a request (`correctRole`
                        // Branch B on a step paused that early), where the cancellation
                        // arm stored an empty transcript and `llmConversation` is still
                        // empty.
                        //
                        // DISPLAY ONLY — `conversation` is deliberately untouched. On this
                        // path the wire copy is already in `fullConversation`: the trigger
                        // site appended a `StepMessage`, and `PromptBuilder` relays every
                        // `.supervisor` step message as a `user` turn. Appending here too
                        // would send the correction twice.
                        await self.appendLLMMessage(
                            stepID: stepID, taskID: taskID, role: .user,
                            content: MessageSourceContext.supervisorFeedbackPrefix
                                + MessageSourceContext.rawFeedback(feedback),
                            sourceRole: .supervisor,
                            sourceContext: .supervisorFeedback,
                            authorLabel: step.revisionCommentAuthor,
                            isFromAutomatedSupervisor: step.revisionCommentIsFromAutomatedSupervisor)
                    }
                }

                // In `.promptTaught` mode the tool catalog lives inside `conversation[0]`. In
                // `.native` mode the `tools` array rides the request separately, while the
                // untrusted-data boundaries (`macOSResultBoundary`, `mcpResultBoundary`) still
                // live inside `conversation[0]`. When a parked Autovisor step resumes with an
                // expanded toolset — e.g. a background `wait_for_events` pass woken by a
                // Supervisor message (`humanPresent`: false → true, adding `ask_supervisor_form`
                // and `.ask` macOS tools/actions) or a new macOS/MCP integration toggled on
                // while parked — refresh ONLY the inline tool-calling body. Ordinary
                // continuations where no catalog entry or boundary is missing keep
                // `conversation[0]` byte-identical for the append-only prefix cache.
                if resumeConversation != nil, isAutovisor {
                    let promptChanged = Self.refreshAutovisorSystemPromptTools(
                        in: &conversation, tools: tools, mode: toolCallingMode)
                    let nativeToolsChanged: Bool
                    if toolCallingMode == .native,
                       let previousHash = self.lastNativeToolsHashByStep[stepKey]
                    {
                        let currentText = NativeLMStudioClient.nativeToolsText(tools: tools)
                        let currentHash = PromptPrefixFingerprint.fold(
                            PromptPrefixFingerprint.fnvOffsetBasis, currentText)
                        nativeToolsChanged = currentHash != previousHash
                    } else {
                        nativeToolsChanged = false
                    }
                    if promptChanged || nativeToolsChanged {
                        executionStates[stepKey]?.expectedPrefixResetPending = true
                    }
                }

                // A replayed transcript still carries the previous entry's tags,
                // and this store's counters start at zero — seed them past every
                // tag already on the wire so a resumed step can never mint a
                // handle the conversation already uses for a different payload.
                // (A fresh conversation has no tags; the scan is a no-op there.)
                memoryStore.seedTagCounters(replaying: conversation)
                // Same shape one field over: a replayed transcript already carries the
                // assistant turns the message-loop detector counts, and the fresh
                // `StepExecutionState` starts with an empty ring. Seed it once past everything
                // on the wire — Θ(Δ) because the walk stops at three qualifying turns, honestly
                // Θ(N) only on a wire holding fewer, and once per entry either way.
                self.reseedMessageLoopRing(stepKey: stepKey, from: conversation)
                // A step that re-enters over its budget must not have to spend a whole
                // request to rediscover it. The persisted fill is the SERVER's own count from
                // the request that parked it, so the verdict is derivable now — state that is
                // derived, not carried, exactly like the planning phase's.
                self.seedCompactionStateOnEntry(stepID: stepID, taskID: taskID, step: step)

                // No per-role iteration ceiling: the global maxToolIterations is 0
                // (unbounded) for every step, the Autovisor manager included.
                let effectiveLimit = LLMConstants.maxToolIterations == 0
                    ? Int.max : LLMConstants.maxToolIterations
                while safetyIterations < effectiveLimit {
                    if Task.isCancelled { throw CancellationError() }
                    if executionStates[stepKey]?.finishRequested == true {
                        executionStates[stepKey]?.finishRequested = false
                        await self.persistWireTranscript(stepID: stepID, taskID: taskID, messages: conversation)
                        await self.persistTokenUsage(stepID: stepID, taskID: taskID, usage: cumulativeUsage)
                        await self.finishStepGraceful(stepID: stepID, taskID: taskID)
                        return
                    }
                    // Autovisor idle park (`wait_for_events`): end the pass by parking
                    // at `.needsSupervisorInput` with the wire transcript persisted, so a
                    // human message continues the SAME conversation on re-entry.
                    // Deliberately bypasses the `.supervisorQuestion` machinery — the
                    // manager team is `.autonomous`, and the in-loop auto-answer would
                    // answer the park itself (same direct-park pattern as the
                    // `StepFlowControl` escalation caps). The re-entry appends the
                    // Supervisor's answer as a single synthesized `ask_supervisor`-shaped
                    // tool result (the `hasSupervisorAnswer` branch above).
                    if executionStates[stepKey]?.parkForEventsRequested == true {
                        executionStates[stepKey]?.parkForEventsRequested = false
                        // nil = the standard idle park; the thinking-loop terminal
                        // overrides it so a loop break is distinguishable from idle.
                        let parkQuestion = executionStates[stepKey]?.parkQuestionOverride
                        executionStates[stepKey]?.parkQuestionOverride = nil
                        await self.persistWireTranscript(stepID: stepID, taskID: taskID, messages: conversation)
                        await self.persistTokenUsage(stepID: stepID, taskID: taskID, usage: cumulativeUsage)
                        await self.parkStepForEvents(
                            stepID: stepID, taskID: taskID,
                            question: parkQuestion ?? AutovisorConstants.idleParkQuestion)
                        return
                    }
                    safetyIterations += 1

                    let stop: LLMStepStop
                    do {
                        stop = try await self.runOneLLMToolIteration(
                            stepID: stepID,
                            roleForMessage: roleForMessage,
                            client: client,
                            config: config,
                            tools: tools,
                            runtime: runtime,
                            mcpTools: stepRuntime.mcpTools,
                            task: task,
                            runIndex: runIndex,
                            stepIndex: stepIndex,
                            supervisorMode: supervisorMode,
                            conversationMessages: &conversation,
                            tracker: tracker,
                            memoryStore: memoryStore,
                            cumulativeUsage: &cumulativeUsage,
                            networkLogger: networkLogger,
                            onResolvedModel: { resolvedModel in
                                config.modelName = resolvedModel
                            },
                            mainModelSupportsVision: resolvedVisionAvailable,
                            onToolsUpdated: { updatedTools in
                                tools = updatedTools
                            }
                        )
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        // Permanent error (wrong model / 404, auth 401/403, bad URL)
                        // → fail the step now instead of looping forever. Throwing
                        // propagates to the outer catch → `completeStepFailure`, which
                        // produces the error bubble. No "attempt N" retry note is
                        // appended for these. Transient errors fall through to retry.
                        // The prompt did not FIT. `isRetryable` reads this first and answers
                        // false — correctly, because a byte-identical resend cannot change the
                        // answer. What CAN change it is making the conversation smaller, and
                        // that is a compaction epoch, so this arm sits ahead of the gate. No
                        // summary is requested: that request carries the same conversation and
                        // would be refused for the same reason, so the seed is built from what
                        // the app already holds. One attempt per response — a second refusal
                        // means the pinned head does not fit on its own, and falls through.
                        // The refreshed snapshot at the CAPTURED indices, exactly as
                        // `runOneLLMToolIteration` reads its own `step` — the seed is built
                        // from the notes the step recorded most recently, and re-resolving by
                        // id here would be a second, divergent convention in one file.
                        let refreshed = Self.refreshedTaskSnapshot(task, delegate: delegate)
                            .runs[runIndex].steps[stepIndex]
                        if ContextOverflowClassifier.isContextOverflow(error),
                           await self.compactAfterServerRefusal(
                               stepID: stepID, taskID: taskID, step: refreshed,
                               conversationMessages: &conversation)
                        {
                            safetyIterations -= 1
                            continue
                        }
                        if !LLMRetryPolicy.isRetryable(error) { throw error }
                        // The repair truncates a poisoned tail, which is a DELIBERATE prefix
                        // reset — necessary, because the alternative is an unrecoverable HTTP
                        // 400/500 loop. Arm the same one-shot the planning boundary uses so the
                        // next request is not reported as a cache defect. Only when it actually
                        // fired: the flag is consumed on the next report, so arming it on a no-op
                        // would swallow a genuine miss instead. When the error requires repair
                        // (HTTP 400) and nothing was repaired, throw immediately instead of
                        // looping forever on an unchanged payload.
                        if ConversationRepairService.repairConversationIfNeeded(&conversation) {
                            executionStates[TaskStepKey(taskID: taskID, stepID: stepID)]?
                                .expectedPrefixResetPending = true
                            // The repair removed a tail and appended a `.user` turn. The removed
                            // assistant turn carries `toolCalls != nil`, which almost never
                            // qualifies for the message-loop ring — but `toolCalls == []` would,
                            // so re-derive rather than argue.
                            self.reseedMessageLoopRing(stepKey: stepKey, from: conversation)
                        } else if LLMRetryPolicy.requiresConversationRepair(error) {
                            throw error
                        }
                        // LLM server error — retry instead of killing the step. The
                        // conversation is already the whole request, so the retry needs
                        // no rebuild; repair above only fixes a poisoned tail.
                        llmErrorCount += 1
                        safetyIterations -= 1
                        let configuredMaxRetries = delegate.maxLLMRetries
                        let maxRetries: Int
                        if isAutovisor {
                            maxRetries = configuredMaxRetries > 0
                                ? min(configuredMaxRetries, AutovisorConstants.maxTransientRetriesPerPass)
                                : AutovisorConstants.maxTransientRetriesPerPass
                        } else {
                            maxRetries = configuredMaxRetries
                        }
                        if maxRetries > 0, llmErrorCount > maxRetries { throw error }
                        let msg = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                        // The server's own wait when it named one (`Retry-After`), else
                        // exponential backoff with bounded jitter.
                        let retryDelay = LLMRetryPolicy.delaySeconds(
                            after: error, attempt: llmErrorCount, default: retryDelaySeconds)
                        let retryNote = LLMRetryNotice.text(
                            attempt: llmErrorCount, maxRetries: maxRetries,
                            errorDescription: msg, delaySeconds: retryDelay)
                        // Collapse a burst of retries into ONE live-updating bubble
                        // instead of appending a fresh message per attempt.
                        await appendOrReplaceRetryNotice(stepID: stepID, taskID: taskID, content: retryNote)
                        try await Task.sleep(for: .seconds(retryDelay))
                        continue
                    }
                    llmErrorCount = 0
                    // A response arrived, so the refusal arc above starts over: the next
                    // overflow is a new one and deserves its own single attempt.
                    executionStates[stepKey]?.overflowCompactionsSinceLastResponse = 0

                    switch stop {
                    case .completed:
                        await self.persistWireTranscript(stepID: stepID, taskID: taskID, messages: conversation)
                        await self.persistTokenUsage(stepID: stepID, taskID: taskID, usage: cumulativeUsage)
                        await self.completeStepSuccess(stepID: stepID, taskID: taskID)
                        return
                    case .needsSupervisorInput(let question, let inquiry):
                        await self.persistWireTranscript(stepID: stepID, taskID: taskID, messages: conversation)
                        await self.persistTokenUsage(stepID: stepID, taskID: taskID, usage: cumulativeUsage)
                        let persisted = await self.setNeedsSupervisorInput(
                            stepID: stepID, taskID: taskID, question: question, inquiry: inquiry)
                        // Defense-in-depth: the inner caller (handleNoToolCalls cap branches)
                        // already handles persistence failures; this outer call is the last
                        // line of defense for ask_supervisor and other direct paths. Without
                        // this, a silent no-op leaves the engine pinned to .needsSupervisorInput
                        // with no question and no recovery.
                        if !persisted {
                            await self.completeStepFailure(
                                stepID: stepID,
                                taskID: taskID,
                                errorMessage: "Failed to persist Supervisor question; step aborted.")
                        }
                        return
                    case .continueLoop:
                        continue
                    case .toolFailure(let message):
                        await self.persistWireTranscript(stepID: stepID, taskID: taskID, messages: conversation)
                        await self.persistTokenUsage(stepID: stepID, taskID: taskID, usage: cumulativeUsage)
                        await self.completeStepFailure(stepID: stepID, taskID: taskID, errorMessage: message)
                        return
                    }
                }

                await self.persistWireTranscript(stepID: stepID, taskID: taskID, messages: conversation)
                await self.persistTokenUsage(stepID: stepID, taskID: taskID, usage: cumulativeUsage)
                await self.completeStepWithWarning(
                    stepID: stepID, taskID: taskID, warning: "Tool loop iteration limit reached.")
            } catch is CancellationError {
                await self.persistWireTranscript(stepID: stepID, taskID: taskID, messages: conversation)
                await self.persistTokenUsage(stepID: stepID, taskID: taskID, usage: cumulativeUsage)
                delegate.clearStreamingPreview(stepID: stepID, taskID: taskID)
            } catch {
                // Persist the transcript and the accumulated usage before failing — a
                // permanent error can arrive after earlier iterations already spent tokens
                // and did real work. Mirrors every other terminal arm (success / acceptance
                // / toolFailure / warning).
                //
                // The transcript matters even though the step is about to be `.failed`:
                // `resetStepForRevision` acts on `.failed` as well as `.done` and preserves
                // the conversation, so a change request against a step that died on a
                // permanent error re-runs it. Without this the re-run falls back to
                // `ConversationReplay`'s lossy display-record rebuild for no reason.
                //
                // Except where nothing happened: a FRESH entry whose wire is still exactly the
                // prompt it built — no answer appended, no epoch, no repair, no queued message
                // moved in — holds no conversation, only a mode resolved before any response
                // vouched for it. On a server that chooses its model that mode is the fail-closed
                // one whenever the listing could not be read, and persisting it with the prompt
                // pinned prompt-taught for the life of the step after the person fixed the name.
                // So the step is left fresh: the pin taken back, and no transcript (an empty one is
                // not persisted) — the next entry renders and resolves both again, and its replay
                // reads the display record, which holds no model turn (`ConversationReplay.resume`).
                let leftFresh = resumeConversation == nil && conversation == fullConversation
                if leftFresh { await self.pinToolCallingMode(stepID: stepID, taskID: taskID, mode: nil) }
                await self.persistWireTranscript(stepID: stepID, taskID: taskID, messages: leftFresh ? [] : conversation)
                await self.persistTokenUsage(stepID: stepID, taskID: taskID, usage: cumulativeUsage)
                let serverMessage =
                    (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                // The two permanent errors whose cause the user can act on name the remedy
                // beside the server's sentence: the prompt that did not fit (R2.7.4), and a model
                // the server stopped serving mid-step — the server's own 404, read by its client
                // as `ModelNotServed` — which names the slot this step's config came from.
                let message: String
                if case .modelNotServed(let mismatch)? = error as? LLMClientError {
                    message = mismatch.userDescription(slot: slot)
                } else if ContextOverflowClassifier.isContextOverflow(error) {
                    message = ContextBudgetPolicy.overflowFailureMessage(
                        modelName: config.modelName,
                        serverMessage: serverMessage,
                        provider: config.provider,
                        compaction: self.compactionOutcomeForFailure(
                            stepID: stepID, taskID: taskID),
                        shortening: .of(
                            messages: conversation,
                            workFolderContext: delegate.snapshot?.workFolder.settings.context ?? ""),
                        overflow: ContextOverflowClassifier.typedOverflow(of: error))
                } else {
                    message = serverMessage
                }
                await self.completeStepFailure(stepID: stepID, taskID: taskID, errorMessage: message)
            }
        }

        executionStates[stepKey]?.runningTask = taskHandle
    }

    // MARK: - Step runtime resolution

    /// Everything a step's execution resolves from task + team state before it opens its
    /// task: the effective config, a client, the toolset, and the run's loggers.
    ///
    /// Extracted so an out-of-loop context compaction can send its summary request with the
    /// step's OWN model and the run's own network log, instead of re-deriving a second,
    /// almost-identical resolution that would drift from this one. What deliberately stays
    /// in `startStepExecution` is the pair that belongs to STARTING: the fresh-conversation
    /// prefix-chain drop and `preflightCheck` — the first has to run before the second, and
    /// a compaction neither starts a conversation nor may silently fall back to the global
    /// server on a role whose override is unreachable.
    struct StepRuntime {
        let globalConfig: LLMConfig
        /// `var`: the out-of-loop compaction stamps the suspended step's PINNED tool-calling
        /// mode onto it — the one field of a config that is decided per step rather than per
        /// role, and the resolver here is deliberately synchronous (see `buildEffectiveConfig`).
        var effectiveConfig: LLMConfig
        /// Where `effectiveConfig` was configured — the role's override, or Settings → LLM
        /// (`resolveEffectiveConfig`). The pre-flight can replace both with the global's.
        let effectiveSlot: ModelNotServed.Slot
        let client: any LLMClient
        let tools: [ToolSchema]
        let runtime: ToolRuntime
        let networkLogger: NetworkLogger?
        let supervisorMode: SupervisorMode
        let roleForMessage: Role
        /// The external catalogue this step froze at entry — the same value `tools` and the
        /// registry were built from. Kept so every iteration can ask whether the live
        /// catalogue has moved since, which is the only way a mid-step change is detectable
        /// at all: the schema goes on saying what it said at entry, deliberately.
        let mcpTools: MCPResolvedTools
        /// Frozen schema inputs retained so `startStepExecution` can re-run tool resolution once
        /// after `preflightCheck` / `resolveServedModel` if the resolved model's vision capability
        /// differs from the synchronous cache reading.
        let roleDefinition: TeamRoleDefinition?
        let resolvedTeam: Team?
        let humanPresent: Bool
        let macOSPolicy: MacOSIntegrationPolicy
        let workSuperseded: Bool
        let storage: EffectiveToolset.Storage
        let roleHoldsAnalyzeImage: Bool
        let resolvedVisionAvailable: Bool
    }

    /// Refreshes the inline tool catalog (`.promptTaught`) or untrusted-data boundary (`.native`)
    /// inside `conversationMessages[0]` to match `tools`. Returns `true` iff `conversationMessages[0]`
    /// actually changed so the caller can arm `expectedPrefixResetPending`.
    @discardableResult
    nonisolated static func refreshAutovisorSystemPromptTools(
        in conversationMessages: inout [ChatMessage],
        tools: [ToolSchema],
        mode: ToolCallingMode
    ) -> Bool {
        switch mode {
        case .promptTaught:
            return NativeLMStudioClient.refreshPromptTaughtToolCatalogIfExpanded(
                in: &conversationMessages, tools: tools)
        case .native:
            return NativeLMStudioClient.refreshNativeToolBoundaryIfNeeded(
                in: &conversationMessages, tools: tools)
        }
    }

    func resolveStepTools(
        roleDefinition: TeamRoleDefinition?,
        roleForMessage: Role,
        team: Team?,
        humanPresent: Bool,
        workSuperseded: Bool,
        mcpTools: MCPResolvedTools,
        storage: EffectiveToolset.Storage,
        mainModelSupportsVision: Bool?
    ) -> [ToolSchema] {
        let stage1 = roleDefinition.map {
            toolSchemas(forDefinition: $0, team: team, humanPresent: humanPresent,
                        workSuperseded: workSuperseded, mcpTools: mcpTools,
                        mainModelSupportsVision: mainModelSupportsVision)
        } ?? toolSchemas(for: roleForMessage, team: team, humanPresent: humanPresent,
                         workSuperseded: workSuperseded, mcpTools: mcpTools,
                         mainModelSupportsVision: mainModelSupportsVision)
        return EffectiveToolset.applyStorageFilters(stage1, storage: storage)
    }

    func resolveStepRuntime(
        step: StepExecution,
        task: NTMSTask,
        runID: Int,
        workFolderRoot: URL,
        delegate: LLMExecutionDelegate
    ) -> StepRuntime {
        let isDefaultStorage = workFolderRoot == NTMSOrchestrator.defaultStorageURL
        let globalConfig = delegate.globalLLMConfig

        // Resolve per-role LLM override from team settings
        let resolvedTeam = resolveTeam(task: task)
        let roleForMessage = step.role
        let effectiveID = step.effectiveRoleID
        let roleDefinition = resolvedTeam?.findRole(byIdentifier: effectiveID)
        let roleOverride = roleDefinition?.llmOverride

        // Build effective config applying per-role override
        let resolvedConfig = Self.resolveEffectiveConfig(
            globalConfig: globalConfig,
            roleOverride: roleOverride
        )
        let effectiveConfig = resolvedConfig.config

        let client = clientFactory()
        let supervisorMode = resolvedTeam?.settings.supervisorMode ?? .manual
        // Enter stage 1 with the DEFINITION resolved on line 36 (an exact
        // `$0.id ==` hit) instead of round-tripping `roleForMessage` through
        // `findRole` again — that reverse lookup returns the FIRST role sharing a
        // `systemRoleID`, so a role duplicated in the team editor would silently
        // run with its twin's toolset. Falls back to the `Role` path only when no
        // definition exists, which is exactly where the fallback IDs belong.
        // Whether a human is there to approve a held `bash` / computer-use action decides
        // which of those tools ship at all (`ApprovalGatedAvailability`) — the same answer the
        // two gates read for this task, so the schema and the gate cannot disagree.
        let humanPresent = approvalHumanPresent(task: task, step: step, supervisorMode: supervisorMode)
        // An approved change request marks this role `.revisionRequested` without cancelling
        // its step, so the step plays on knowing its output will be replaced. While that is
        // true the role must not build: the amendment target is rewriting the same tree.
        let workSuperseded = RunService.runIndex(in: task, runID: runID)
            .map { Self.isWorkSuperseded(run: task.runs[$0], roleID: step.effectiveRoleID) } ?? false
        // ONE read of the external catalogue, used twice below — for the schema the model is
        // shown and for the handlers the runtime registers. The manager can rebuild the
        // snapshot at any moment, so two reads could ship a tool the registry has no handler
        // for, or register one the prompt never named.
        let mcpTools = resolvedMCPTools(humanPresent: humanPresent)
        let storage: EffectiveToolset.Storage =
            isDefaultStorage ? .defaultStorage : .realFolder(root: workFolderRoot)
        let roleHoldsAnalyzeImage = roleDefinition?.toolIDs.contains(ToolNames.analyzeImage)
            ?? (SystemTemplates.fallbackToolIDs[roleForMessage.baseID]
                ?? SystemTemplates.fallbackCustomRoleToolIDs).contains(ToolNames.analyzeImage)
        let resolvedVisionAvailable = delegate.visionLLMConfig != nil
            || cachedMainModelSeesImages(config: effectiveConfig) == true
        let macOSPolicy = delegate.macOSIntegrationsPolicy
        let tools = resolveStepTools(
            roleDefinition: roleDefinition,
            roleForMessage: roleForMessage,
            team: resolvedTeam,
            humanPresent: humanPresent,
            workSuperseded: workSuperseded,
            mcpTools: mcpTools,
            storage: storage,
            mainModelSupportsVision: resolvedVisionAvailable)

        let paths = NTMSPaths(workFolderRoot: workFolderRoot)
        // For delegated child tasks, log paths nest under the parent's directory tree.
        let ancestors = delegate.snapshot?.tasksIndex.ancestorIDs(of: task.id) ?? []
        let networkLogger: NetworkLogger? = delegate.loggingEnabled
            ? NetworkLogger.forRun(logURL: paths.networkLogJSONL(taskID: task.id, runID: runID, ancestors: ancestors))
            : nil
        let toolCallsLogURL: URL? = delegate.loggingEnabled
            ? paths.toolCallsJSONL(taskID: task.id, runID: runID, ancestors: ancestors)
            : nil
        // What this step runs on is recorded by the provider client at its first request
        // (`NetworkLogger.noteProvenanceIfNeeded`) — per (log, server, model), which is
        // what makes a `roleOverride` pointing one run at several models visible.

        let (_, runtime) = ToolRegistry.defaultRegistry(
            workFolderRoot: workFolderRoot, toolCallsLogURL: toolCallsLogURL,
            networkLogger: networkLogger,
            isDefaultStorage: isDefaultStorage,
            searchExploratoryByDefault: delegate.searchExploratoryByDefault,
            readFileMaxLines: delegate.readFileMaxLines,
            searchMaxResults: delegate.searchMaxResults,
            searchContextBefore: delegate.searchContextBefore,
            searchContextAfter: delegate.searchContextAfter,
            mcpTools: mcpTools,
            // Under the task's ATTACHMENTS, not under `internal/`: the point of writing a
            // screenshot out is that a later call can read it back, and `analyze_image`
            // takes the project-relative path this yields.
            mcpAttachmentsDir: paths.mcpAttachmentsDir(taskID: task.id, ancestors: ancestors),
            macOSAdapters: delegate.macOSAdapters
        )
        return StepRuntime(
            globalConfig: globalConfig,
            effectiveConfig: effectiveConfig,
            effectiveSlot: resolvedConfig.slot,
            client: client,
            tools: tools,
            runtime: runtime,
            networkLogger: networkLogger,
            supervisorMode: supervisorMode,
            roleForMessage: roleForMessage,
            mcpTools: mcpTools,
            roleDefinition: roleDefinition,
            resolvedTeam: resolvedTeam,
            humanPresent: humanPresent,
            macOSPolicy: macOSPolicy,
            workSuperseded: workSuperseded,
            storage: storage,
            roleHoldsAnalyzeImage: roleHoldsAnalyzeImage,
            resolvedVisionAvailable: resolvedVisionAvailable)
    }
}