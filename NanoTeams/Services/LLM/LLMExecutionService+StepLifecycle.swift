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
            await self.runStepExecutionTask(
                stepID: stepID,
                taskID: taskID,
                stepKey: stepKey,
                task: task,
                runIndex: runIndex,
                stepIndex: stepIndex,
                step: step,
                stepRuntime: stepRuntime,
                initialTools: stepRuntime.tools,
                isAutovisor: isAutovisor,
                resumeConversation: resumeConversation,
                hasSupervisorAnswer: hasSupervisorAnswer,
                hasRevisionFeedback: hasRevisionFeedback,
                workFolderRoot: workFolderRoot,
                delegate: delegate
            )
        }

        executionStates[stepKey]?.runningTask = taskHandle
    }

    private struct ResolvedStepConfig {
        var config: LLMConfig
        let slot: ModelNotServed.Slot
    }

    private struct VisionToolRefresh {
        let tools: [ToolSchema]
        let visionAvailable: Bool
    }

    private struct StepLoopContext {
        let stepID: String
        let taskID: Int
        let stepKey: TaskStepKey
        let task: NTMSTask
        let runIndex: Int
        let stepIndex: Int
        let stepRuntime: StepRuntime
        let isAutovisor: Bool
        let resumeConversation: (messages: [ChatMessage], source: ConversationReplay.Source)?
        let fullConversation: [ChatMessage]
        let slot: ModelNotServed.Slot
        let tracker: ToolCallTracker
        let memoryStore: MemoryTagStore
        let delegate: LLMExecutionDelegate

        var config: LLMConfig
        var tools: [ToolSchema]
        var resolvedVisionAvailable: Bool
        var conversation: [ChatMessage]
        var cumulativeUsage = TokenUsage()
        var safetyIterations = 0
        var llmErrorCount = 0
    }

    private func runStepExecutionTask(
        stepID: String,
        taskID: Int,
        stepKey: TaskStepKey,
        task: NTMSTask,
        runIndex: Int,
        stepIndex: Int,
        step: StepExecution,
        stepRuntime: StepRuntime,
        initialTools: [ToolSchema],
        isAutovisor: Bool,
        resumeConversation: (messages: [ChatMessage], source: ConversationReplay.Source)?,
        hasSupervisorAnswer: Bool,
        hasRevisionFeedback: Bool,
        workFolderRoot: URL,
        delegate: LLMExecutionDelegate
    ) async {
        // Drop any stale prefix chain before preflight can swap the config's (server, model).
        await forgetPrefixChainForFreshConversation(stepID: stepID, taskID: taskID)

        var resolved = await resolveStepConfigWithPreflight(
            stepRuntime: stepRuntime, stepID: stepID, taskID: taskID
        )
        switch await resolveServedModel(config: resolved.config, client: stepRuntime.client) {
        case .resolved(let resolvedConfig):
            resolved.config = resolvedConfig
        case .foreignServer(let message):
            await completeStepFailure(stepID: stepID, taskID: taskID, errorMessage: message)
            return
        }

        let visionRefresh = await refreshVisionToolsIfNeeded(
            stepRuntime: stepRuntime,
            config: resolved.config,
            currentTools: initialTools,
            isAutovisor: isAutovisor,
            stepKey: stepKey,
            delegate: delegate
        )
        let toolCallingMode = await resolveAndPinToolCallingMode(
            resumeConversation: resumeConversation,
            step: step,
            config: resolved.config,
            stepKey: stepKey,
            stepID: stepID,
            taskID: taskID
        )
        resolved.config.toolCallingMode = toolCallingMode

        let fullConversation = buildChatMessages(
            for: task, stepID: stepID, tools: visionRefresh.tools,
            supervisorMode: stepRuntime.supervisorMode, toolCallingMode: toolCallingMode)
        recordActiveModel(stepID: stepID, taskID: taskID, config: resolved.config)

        let conversation = await buildInitialStepConversation(
            stepID: stepID,
            taskID: taskID,
            stepKey: stepKey,
            step: step,
            resumeConversation: resumeConversation,
            fullConversation: fullConversation,
            hasSupervisorAnswer: hasSupervisorAnswer,
            hasRevisionFeedback: hasRevisionFeedback,
            isAutovisor: isAutovisor,
            tools: visionRefresh.tools,
            toolCallingMode: toolCallingMode
        )

        var context = StepLoopContext(
            stepID: stepID,
            taskID: taskID,
            stepKey: stepKey,
            task: task,
            runIndex: runIndex,
            stepIndex: stepIndex,
            stepRuntime: stepRuntime,
            isAutovisor: isAutovisor,
            resumeConversation: resumeConversation,
            fullConversation: fullConversation,
            slot: resolved.slot,
            tracker: ToolCallTracker(fileResolver: .fileTools(workFolderRoot: workFolderRoot)),
            memoryStore: MemoryTagStore(workFolderRoot: workFolderRoot),
            delegate: delegate,
            config: resolved.config,
            tools: visionRefresh.tools,
            resolvedVisionAvailable: visionRefresh.visionAvailable,
            conversation: conversation
        )
        context.memoryStore.seedTagCounters(replaying: context.conversation)
        reseedMessageLoopRing(stepKey: stepKey, from: context.conversation)
        seedCompactionStateOnEntry(stepID: stepID, taskID: taskID, step: step)

        await executeStepToolLoop(context: &context)
    }

    private func resolveStepConfigWithPreflight(
        stepRuntime: StepRuntime,
        stepID: String,
        taskID: Int
    ) async -> ResolvedStepConfig {
        let effective = stepRuntime.effectiveConfig
        let global = stepRuntime.globalConfig
        guard effective.provider != global.provider
            || effective.baseURLString != global.baseURLString else {
            return ResolvedStepConfig(config: effective, slot: stepRuntime.effectiveSlot)
        }
        let preflight = await Self.preflightCheck(
            effectiveConfig: effective,
            globalConfig: global,
            stepID: stepID,
            taskID: taskID,
            service: self
        )
        return ResolvedStepConfig(config: preflight.config, slot: preflight.slot)
    }

    private func refreshVisionToolsIfNeeded(
        stepRuntime: StepRuntime,
        config: LLMConfig,
        currentTools: [ToolSchema],
        isAutovisor: Bool,
        stepKey: TaskStepKey,
        delegate: LLMExecutionDelegate
    ) async -> VisionToolRefresh {
        var resolvedVisionAvailable = stepRuntime.resolvedVisionAvailable
        guard stepRuntime.roleHoldsAnalyzeImage else {
            return VisionToolRefresh(tools: currentTools, visionAvailable: resolvedVisionAvailable)
        }
        let visionAvailable = await isVisionAvailable(
            for: config, client: stepRuntime.client, stepKey: stepKey)
        guard visionAvailable != resolvedVisionAvailable else {
            return VisionToolRefresh(tools: currentTools, visionAvailable: resolvedVisionAvailable)
        }
        resolvedVisionAvailable = visionAvailable
        let liveMacOSPolicy = delegate.macOSIntegrationsPolicy
        let updatedTools = resolveStepTools(
            roleDefinition: stepRuntime.roleDefinition,
            roleForMessage: stepRuntime.roleForMessage,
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
        return VisionToolRefresh(tools: updatedTools, visionAvailable: resolvedVisionAvailable)
    }

    private func resolveAndPinToolCallingMode(
        resumeConversation: (messages: [ChatMessage], source: ConversationReplay.Source)?,
        step: StepExecution,
        config: LLMConfig,
        stepKey: TaskStepKey,
        stepID: String,
        taskID: Int
    ) async -> ToolCallingMode {
        if resumeConversation != nil, let pinned = step.replayToolCallingMode {
            return pinned
        }
        let mode = await resolveToolCallingMode(config: config, stepKey: stepKey)
        await pinToolCallingMode(stepID: stepID, taskID: taskID, mode: mode)
        return mode
    }

    private func buildInitialStepConversation(
        stepID: String,
        taskID: Int,
        stepKey: TaskStepKey,
        step: StepExecution,
        resumeConversation: (messages: [ChatMessage], source: ConversationReplay.Source)?,
        fullConversation: [ChatMessage],
        hasSupervisorAnswer: Bool,
        hasRevisionFeedback: Bool,
        isAutovisor: Bool,
        tools: [ToolSchema],
        toolCallingMode: ToolCallingMode
    ) async -> [ChatMessage] {
        var conversation: [ChatMessage]
        if let resume = resumeConversation, hasSupervisorAnswer {
            conversation = resumeWithSupervisorAnswer(
                resumeMessages: resume.messages, step: step, isAutovisor: isAutovisor)
        } else if let resume = resumeConversation, hasRevisionFeedback,
                  let feedback = step.revisionComment {
            let outbound = MessageSourceContext.supervisorFeedbackPrefix
                + MessageSourceContext.rawFeedback(feedback)
            conversation = resume.messages + [ChatMessage(role: .user, content: outbound)]
            await appendSupervisorFeedbackMessage(
                stepID: stepID, taskID: taskID, step: step, content: outbound)
        } else if let resume = resumeConversation {
            conversation = resume.messages
        } else {
            conversation = fullConversation
            if hasRevisionFeedback, let feedback = step.revisionComment {
                // Display only — wire copy is already inside `fullConversation`.
                let outbound = MessageSourceContext.supervisorFeedbackPrefix
                    + MessageSourceContext.rawFeedback(feedback)
                await appendSupervisorFeedbackMessage(
                    stepID: stepID, taskID: taskID, step: step, content: outbound)
            }
        }
        if resumeConversation != nil, isAutovisor {
            refreshAutovisorPromptToolsIfChanged(
                in: &conversation, stepKey: stepKey, tools: tools, toolCallingMode: toolCallingMode)
        }
        return conversation
    }

    private func resumeWithSupervisorAnswer(
        resumeMessages: [ChatMessage],
        step: StepExecution,
        isAutovisor: Bool
    ) -> [ChatMessage] {
        let rawAnswer = step.effectiveSupervisorAnswer ?? ""
        let answer = isAutovisor ? AutovisorClockContext.prepending(to: rawAnswer) : rawAnswer
        let answerJSON = buildCollaborationToolResult(
            toolName: ToolNames.askSupervisor,
            response: answer)
        var resumed = resumeMessages
        if !SupervisorAskWireResolution.resolve(
            ids: SupervisorAskWireResolution.pendingAskCallIDs(in: resumed),
            with: answerJSON, in: &resumed)
        {
            resumed.append(ChatMessage(role: .tool, content: answerJSON))
        }
        return resumed
    }

    private func appendSupervisorFeedbackMessage(
        stepID: String,
        taskID: Int,
        step: StepExecution,
        content: String
    ) async {
        await appendLLMMessage(
            stepID: stepID, taskID: taskID, role: .user,
            content: content,
            sourceRole: .supervisor,
            sourceContext: .supervisorFeedback,
            authorLabel: step.revisionCommentAuthor,
            isFromAutomatedSupervisor: step.revisionCommentIsFromAutomatedSupervisor)
    }

    private func refreshAutovisorPromptToolsIfChanged(
        in conversation: inout [ChatMessage],
        stepKey: TaskStepKey,
        tools: [ToolSchema],
        toolCallingMode: ToolCallingMode
    ) {
        let promptChanged = Self.refreshAutovisorSystemPromptTools(
            in: &conversation, tools: tools, mode: toolCallingMode)
        let nativeToolsChanged: Bool
        if toolCallingMode == .native,
           let previousHash = lastNativeToolsHashByStep[stepKey]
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

    private func executeStepToolLoop(context: inout StepLoopContext) async {
        let effectiveLimit = LLMConstants.maxToolIterations == 0
            ? Int.max : LLMConstants.maxToolIterations
        do {
            while context.safetyIterations < effectiveLimit {
                if try await runSingleStepLoopPass(context: &context) { return }
            }
            await persistStepProgress(context: context)
            await completeStepWithWarning(
                stepID: context.stepID, taskID: context.taskID,
                warning: "Tool loop iteration limit reached.")
        } catch is CancellationError {
            await persistStepProgress(context: context)
            context.delegate.clearStreamingPreview(stepID: context.stepID, taskID: context.taskID)
        } catch {
            await handlePermanentStepError(error, context: context)
        }
    }

    private func runSingleStepLoopPass(context: inout StepLoopContext) async throws -> Bool {
        if Task.isCancelled { throw CancellationError() }
        if await handlePendingStepLoopControls(context: &context) { return true }
        context.safetyIterations += 1
        let stop: LLMStepStop
        do {
            stop = try await runIterationForStep(context: &context)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if try await handleStepIterationError(error, context: &context) { return false }
            throw error
        }
        context.llmErrorCount = 0
        executionStates[context.stepKey]?.overflowCompactionsSinceLastResponse = 0
        return await handleStepIterationStop(stop, context: context)
    }

    private func persistStepProgress(context: StepLoopContext) async {
        await persistWireTranscript(stepID: context.stepID, taskID: context.taskID, messages: context.conversation)
        await persistTokenUsage(stepID: context.stepID, taskID: context.taskID, usage: context.cumulativeUsage)
    }

    private func handlePendingStepLoopControls(context: inout StepLoopContext) async -> Bool {
        if executionStates[context.stepKey]?.finishRequested == true {
            executionStates[context.stepKey]?.finishRequested = false
            await persistStepProgress(context: context)
            await finishStepGraceful(stepID: context.stepID, taskID: context.taskID)
            return true
        }
        if executionStates[context.stepKey]?.parkForEventsRequested == true {
            executionStates[context.stepKey]?.parkForEventsRequested = false
            let parkQuestion = executionStates[context.stepKey]?.parkQuestionOverride
            executionStates[context.stepKey]?.parkQuestionOverride = nil
            await persistStepProgress(context: context)
            await parkStepForEvents(
                stepID: context.stepID, taskID: context.taskID,
                question: parkQuestion ?? AutovisorConstants.idleParkQuestion)
            return true
        }
        return false
    }

    private func runIterationForStep(context: inout StepLoopContext) async throws -> LLMStepStop {
        var resolvedModelUpdate: String?
        var updatedTools: [ToolSchema]?
        defer {
            // Apply mid-step resolved model updates even when `runOneLLMToolIteration` throws
            // (overflow/retryable errors) so error banners and retries use the replacement model.
            if let resolvedModelUpdate { context.config.modelName = resolvedModelUpdate }
            if let updatedTools { context.tools = updatedTools }
        }
        return try await runOneLLMToolIteration(
            stepID: context.stepID,
            roleForMessage: context.stepRuntime.roleForMessage,
            client: context.stepRuntime.client,
            config: context.config,
            tools: context.tools,
            runtime: context.stepRuntime.runtime,
            mcpTools: context.stepRuntime.mcpTools,
            task: context.task,
            runIndex: context.runIndex,
            stepIndex: context.stepIndex,
            supervisorMode: context.stepRuntime.supervisorMode,
            conversationMessages: &context.conversation,
            tracker: context.tracker,
            memoryStore: context.memoryStore,
            cumulativeUsage: &context.cumulativeUsage,
            networkLogger: context.stepRuntime.networkLogger,
            onResolvedModel: { resolvedModel in resolvedModelUpdate = resolvedModel },
            mainModelSupportsVision: context.resolvedVisionAvailable,
            onToolsUpdated: { nextTools in updatedTools = nextTools }
        )
    }

    private func handleStepIterationError(
        _ error: Error,
        context: inout StepLoopContext
    ) async throws -> Bool {
        let refreshed = Self.refreshedTaskSnapshot(context.task, delegate: context.delegate)
            .runs[context.runIndex].steps[context.stepIndex]
        if ContextOverflowClassifier.isContextOverflow(error),
           await compactAfterServerRefusal(
               stepID: context.stepID, taskID: context.taskID, step: refreshed,
               conversationMessages: &context.conversation)
        {
            context.safetyIterations -= 1
            return true
        }
        guard LLMRetryPolicy.isRetryable(error) else { return false }
        try repairConversationOrRethrow(error, context: &context)

        context.llmErrorCount += 1
        context.safetyIterations -= 1
        let maxRetries = Self.effectiveMaxRetries(
            configured: context.delegate.maxLLMRetries, isAutovisor: context.isAutovisor)
        if maxRetries > 0, context.llmErrorCount > maxRetries { throw error }
        let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        let retryDelay = LLMRetryPolicy.delaySeconds(
            after: error, attempt: context.llmErrorCount, default: retryDelaySeconds)
        let retryNote = LLMRetryNotice.text(
            attempt: context.llmErrorCount, maxRetries: maxRetries,
            errorDescription: message, delaySeconds: retryDelay)
        await appendOrReplaceRetryNotice(stepID: context.stepID, taskID: context.taskID, content: retryNote)
        try await Task.sleep(for: .seconds(retryDelay))
        return true
    }

    private func repairConversationOrRethrow(_ error: Error, context: inout StepLoopContext) throws {
        if ConversationRepairService.repairConversationIfNeeded(&context.conversation) {
            executionStates[context.stepKey]?.expectedPrefixResetPending = true
            reseedMessageLoopRing(stepKey: context.stepKey, from: context.conversation)
        } else if LLMRetryPolicy.requiresConversationRepair(error) {
            throw error
        }
    }

    private nonisolated static func effectiveMaxRetries(configured: Int, isAutovisor: Bool) -> Int {
        guard isAutovisor else { return configured }
        return configured > 0
            ? min(configured, AutovisorConstants.maxTransientRetriesPerPass)
            : AutovisorConstants.maxTransientRetriesPerPass
    }

    private func handleStepIterationStop(_ stop: LLMStepStop, context: StepLoopContext) async -> Bool {
        switch stop {
        case .continueLoop:
            return false
        case .completed:
            await persistStepProgress(context: context)
            await completeStepSuccess(stepID: context.stepID, taskID: context.taskID)
            return true
        case .needsSupervisorInput(let question, let inquiry):
            await persistStepProgress(context: context)
            let persisted = await setNeedsSupervisorInput(
                stepID: context.stepID, taskID: context.taskID, question: question, inquiry: inquiry)
            if !persisted {
                await completeStepFailure(
                    stepID: context.stepID,
                    taskID: context.taskID,
                    errorMessage: "Failed to persist Supervisor question; step aborted.")
            }
            return true
        case .toolFailure(let message):
            await persistStepProgress(context: context)
            await completeStepFailure(stepID: context.stepID, taskID: context.taskID, errorMessage: message)
            return true
        }
    }

    private func handlePermanentStepError(_ error: Error, context: StepLoopContext) async {
        // Leave a fresh entry unpinned when its wire is still exactly the prompt it built.
        let leftFresh = context.resumeConversation == nil && context.conversation == context.fullConversation
        if leftFresh {
            await pinToolCallingMode(stepID: context.stepID, taskID: context.taskID, mode: nil)
        }
        await persistWireTranscript(stepID: context.stepID, taskID: context.taskID, messages: leftFresh ? [] : context.conversation)
        await persistTokenUsage(stepID: context.stepID, taskID: context.taskID, usage: context.cumulativeUsage)
        let serverMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        let message = permanentErrorMessage(error, serverMessage: serverMessage, context: context)
        await completeStepFailure(stepID: context.stepID, taskID: context.taskID, errorMessage: message)
    }

    private func permanentErrorMessage(
        _ error: Error,
        serverMessage: String,
        context: StepLoopContext
    ) -> String {
        if case .modelNotServed(let mismatch)? = error as? LLMClientError {
            return mismatch.userDescription(slot: context.slot)
        }
        if ContextOverflowClassifier.isContextOverflow(error) {
            return ContextBudgetPolicy.overflowFailureMessage(
                modelName: context.config.modelName,
                serverMessage: serverMessage,
                provider: context.config.provider,
                compaction: compactionOutcomeForFailure(stepID: context.stepID, taskID: context.taskID),
                shortening: .of(
                    messages: context.conversation,
                    workFolderContext: context.delegate.snapshot?.workFolder.settings.context ?? ""),
                overflow: ContextOverflowClassifier.typedOverflow(of: error))
        }
        return serverMessage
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