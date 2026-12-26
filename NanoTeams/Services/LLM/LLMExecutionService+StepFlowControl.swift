import Foundation

/// Extension for step flow control: no-tool-call handling and escalation caps.
extension LLMExecutionService {

    /// The no-tool-call nudge for a producing role with deliverables outstanding. Dated to
    /// the note's own position: the sentence stays true after "B" is submitted, because it
    /// reports the state AS OF the turn before the note (R3.8.4 — "You haven't submitted
    /// all expected artifacts yet" was a claim about the reader's now, re-read on every
    /// later request). Names are quoted verbatim: extensions, prefixes and rewordings cause
    /// name-resolution misses. Registered in `RuntimePromptRegistry`.
    nonisolated static func missingArtifactsNudge(missing: [String], mode: ToolCallingMode = .promptTaught) -> String {
        let quoted = missing.map { "\"\($0)\"" }.joined(separator: ", ")
        let shape = mode == .promptTaught ? Self.callShapeClause(allowedToolNames: [ToolNames.createArtifact], mode: .promptTaught) : ""
        return "The turn immediately before this note called no tool. Missing deliverables as of that turn: \(quoted). Submit each via create_artifact, copying the quoted name exactly as shown.\(shape)"
    }

    /// True when the step has a pending supervisor-feedback revision. Reads the
    /// freshest task from the delegate so mid-iteration mutations are observed.
    func isStepInRevision(stepID: String, taskID: Int) -> Bool {
        guard let delegate,
              let t = delegate.loadedTask(taskID),
              let ri = t.runs.indices.last,
              let s = t.runs[ri].steps.first(where: { $0.id == stepID })
        else { return false }
        return s.revisionComment != nil
    }

    // MARK: - No-Tool-Call Handling

    /// Handles the case where the LLM produced no tool calls.
    ///
    /// Contract: thirteen nudge paths append one correction and return `.continueLoop`.
    /// Terminal values leave here only by DELEGATION, never as a self-declared completion —
    /// `.completed` from `checkArtifactCompleteness` (every deliverable submitted, the
    /// `artifactStop` below) or from `noteNonProductiveTurn`'s chat-mode advisory backstop at
    /// `maxNonProductiveTurns`; `.needsSupervisorInput` from the seven cap escalations
    /// (native call rejected ×3 — sharing the malformed-JSON counter — output truncated ×2,
    /// reasoning-channel ×2, thinking drift ×2, refusal loop, malformed JSON ×3, unrecognised
    /// sentinel ×3, and the non-productive cap for every other role); `.toolFailure` when an
    /// escalation cannot persist its question. Until 2026-09-06 this comment said "always
    /// returns `.continueLoop`", and the playbook's R3.1.4 / REC.6 Checks repeated it.
    /// Producing roles get artifact-missing reminders; other roles get tool-use nudges.
    ///
    /// - Parameter allowedToolNames: the set `executeToolCalls` authorizes against this
    ///   iteration (`PlanningPhasePolicy.Authorization.allowed`). Every nudge below that
    ///   names a tool filters through it — see the builders in `+ToolLoopState`.
    /// - Parameter wireIsMidPlanning: the phase verdict `applyPlanningPhase` derived this
    ///   iteration (`Authorization.wireIsMidPlanning`). Replaces a per-call
    ///   `PlanningPhasePolicy.isMidPlanning` rescan of the whole wire — two O(conversation)
    ///   substring passes per no-tool turn; no default, because a default would assert a fact
    ///   about the caller's wire.
    func handleNoToolCalls(
        stepID: String,
        result: StreamingResult,
        roleForMessage: Role,
        task: NTMSTask,
        runIndex: Int,
        stepIndex _: Int,
        tracker _: ToolCallTracker,
        roleDefinition: TeamRoleDefinition?,
        allowedToolNames: Set<String>,
        /// Every name that IS a tool this step — the registry plus what the step
        /// advertised. Distinct from `allowedToolNames`, which is what the step may
        /// DISPATCH: the two branches below ask "was this an attempt at a call", and a real
        /// tool the role happens to lack still is one.
        knownNames: Set<String> = ToolNames.allNames,
        wireIsMidPlanning: Bool,
        runtime: ToolRuntime?,
        conversationMessages: inout [ChatMessage]
    ) async -> LLMStepStop {
        // The one bound that doesn't care HOW the model failed. Every cap below it is
        // shape-specific (drift = 2, Harmony parse failure = 3), so a model that varies
        // its failure shape from turn to turn slips past all of them — and
        // `maxToolIterations` is unlimited, so nothing downstream is watching either.
        //
        // Incremented FIRST, before any branch can return, and the terminal is taken here
        // rather than per-branch so no future branch can accidentally bypass it. That is
        // not hypothetical: the `.repetitiveNonTool` arm below used to return above the
        // counter, which froze it and made that path unbounded.
        //
        // Safe to pre-empt the branches below, because each of them either nudges and
        // retries or escalates on a cap far under this one. In particular a producing
        // role's artifact-completeness check cannot be starved: submitting an artifact is
        // a productive turn, which zeroes this counter, so a completable role never
        // reaches the cap.
        if let stop = await noteNonProductiveTurn(
            stepID: stepID, taskID: task.id, roleDefinition: roleDefinition)
        {
            return stop
        }

        let context = NoToolTurnContext(
            stepID: stepID,
            result: result,
            roleForMessage: roleForMessage,
            task: task,
            runIndex: runIndex,
            roleDefinition: roleDefinition,
            allowedToolNames: allowedToolNames,
            knownNames: knownNames,
            wireIsMidPlanning: wireIsMidPlanning,
            runtime: runtime,
            stepKey: TaskStepKey(taskID: task.id, stepID: stepID)
        )

        if let stop = await handleStreamLevelNoToolDefect(
            context: context, conversationMessages: &conversationMessages
        ) {
            return stop
        }

        let originalContent = result.assistantContent
        let cleanedContent = ModelTokenCleaner.clean(originalContent)
        let nearMissSentinel = HarmonySentinelNormalizer.unrepairedSentinel(in: originalContent)
            ?? HarmonySentinelNormalizer.unrepairedSentinel(in: result.harmonyBuffer)

        if let stop = await handleEnvelopeOrPlanningNoToolTurn(
            context: context,
            originalContent: originalContent,
            cleanedContent: cleanedContent,
            nearMissSentinel: nearMissSentinel,
            conversationMessages: &conversationMessages
        ) {
            return stop
        }

        return await handleProducingOrAdvisoryNoToolTurn(
            context: context,
            cleanedContent: cleanedContent,
            conversationMessages: &conversationMessages
        )
    }

    private struct NoToolTurnContext {
        let stepID: String
        let result: StreamingResult
        let roleForMessage: Role
        let task: NTMSTask
        let runIndex: Int
        let roleDefinition: TeamRoleDefinition?
        let allowedToolNames: Set<String>
        let knownNames: Set<String>
        let wireIsMidPlanning: Bool
        let runtime: ToolRuntime?
        let stepKey: TaskStepKey

        var runID: Int {
            task.runs.indices.contains(runIndex) ? task.runs[runIndex].id : (task.runs.last?.id ?? 0)
        }
    }

    private func appendRetryNudge(
        _ text: String,
        stepID: String,
        taskID: Int,
        conversationMessages: inout [ChatMessage]
    ) async -> LLMStepStop {
        conversationMessages.append(ChatMessage(role: .user, content: text))
        await appendLLMMessage(
            stepID: stepID, taskID: taskID, role: .user, content: text,
            sourceContext: .retryNudge)
        return .continueLoop
    }

    private func escalateOrResetCap(
        context: NoToolTurnContext,
        counter: WritableKeyPath<StepExecutionState, Int>,
        limit: Int,
        failurePrefix: String,
        question: () -> String
    ) async -> LLMStepStop? {
        if isStepInRevision(stepID: context.stepID, taskID: context.task.id) {
            executionStates[context.stepKey]?[keyPath: counter] = 0
            return nil
        }
        let newCount = (executionStates[context.stepKey]?[keyPath: counter] ?? 0) + 1
        executionStates[context.stepKey]?[keyPath: counter] = newCount
        guard newCount >= limit else { return nil }
        executionStates[context.stepKey]?[keyPath: counter] = 0
        let text = question()
        let escalated = await setNeedsSupervisorInput(
            stepID: context.stepID, taskID: context.task.id, question: text)
        guard escalated else {
            return .toolFailure(
                message: "\(failurePrefix) but Supervisor escalation failed to persist; aborting step. Question would have been: \(text)")
        }
        return .needsSupervisorInput(question: text)
    }

    private func handleStreamLevelNoToolDefect(
        context: NoToolTurnContext,
        conversationMessages: inout [ChatMessage]
    ) async -> LLMStepStop? {
        if let rejection = context.result.nativeCallRejection {
            return await handleNativeCallRejection(
                rejection, context: context, conversationMessages: &conversationMessages)
        }
        if context.result.serverDoneReason == StreamEvent.lengthDoneReason {
            return await handleOutputTruncated(
                context: context, conversationMessages: &conversationMessages)
        }
        executionStates[context.stepKey]?.consecutiveTruncatedTurns = 0

        let reasoningCallNames = context.result.sawHarmonyMarker
            ? []
            : ConversationRepairService.reasoningChannelToolCallNames(in: context.result.thinkingContent)
        if !reasoningCallNames.isEmpty {
            return await handleReasoningEnvelope(
                namedCalls: reasoningCallNames, context: context, conversationMessages: &conversationMessages)
        }
        if let stop = await handleThinkingDriftIfPresent(
            context: context, conversationMessages: &conversationMessages
        ) {
            return stop
        }
        return await handleMessageLoopIfDetected(
            context: context, conversationMessages: &conversationMessages)
    }

    private func handleNativeCallRejection(
        _ rejection: String,
        context: NoToolTurnContext,
        conversationMessages: inout [ChatMessage]
    ) async -> LLMStepStop {
        await recordNonDispatchedAttempt(
            stepID: context.stepID, taskID: context.task.id, runID: context.runID,
            name: "rejected_tool_call", code: "NATIVE_CALL_REJECTED",
            message: "The server could not parse the model's native tool call; not dispatched. "
                + "Server: \(rejection)",
            envelope: [context.result.assistantContent, context.result.nativeCallAttempt]
                .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n"),
            runtime: context.runtime)
        if let stop = await escalateOrResetCap(
            context: context,
            counter: \.consecutiveHarmonyParseFailureCount,
            limit: 3,
            failurePrefix: "Native-call rejection cap exceeded",
            question: { Self.nativeCallRejectedEscalationQuestion(roleName: context.roleForMessage.displayName) }
        ) {
            return stop
        }
        let nudge = NoToolTurnNudges.nativeCallRejected(
            reason: rejection, allowedToolNames: context.allowedToolNames)
        return await appendRetryNudge(
            nudge, stepID: context.stepID, taskID: context.task.id,
            conversationMessages: &conversationMessages)
    }

    private func handleOutputTruncated(
        context: NoToolTurnContext,
        conversationMessages: inout [ChatMessage]
    ) async -> LLMStepStop {
        if armCeilingCompactionIfNeeded(
            stepKey: context.stepKey,
            result: context.result,
            wireIsMidPlanning: context.wireIsMidPlanning,
            conversationMessages: conversationMessages
        ) {
            return .continueLoop
        }
        if let stop = await escalateOrResetCap(
            context: context,
            counter: \.consecutiveTruncatedTurns,
            limit: 2,
            failurePrefix: "Output-truncation cap exceeded",
            question: { Self.outputTruncatedEscalationQuestion(roleName: context.roleForMessage.displayName) }
        ) {
            return stop
        }
        let nudge = NoToolTurnNudges.outputTruncated(
            allowedToolNames: context.allowedToolNames, mode: context.result.toolCallingMode)
        return await appendRetryNudge(
            nudge, stepID: context.stepID, taskID: context.task.id,
            conversationMessages: &conversationMessages)
    }

    private func handleReasoningEnvelope(
        namedCalls: [String],
        context: NoToolTurnContext,
        conversationMessages: inout [ChatMessage]
    ) async -> LLMStepStop {
        if let stop = await escalateOrResetCap(
            context: context,
            counter: \.consecutiveReasoningEnvelopeCount,
            limit: 2,
            failurePrefix: "Reasoning-channel cap exceeded",
            question: { Self.reasoningEnvelopeEscalationQuestion(roleName: context.roleForMessage.displayName) }
        ) {
            return stop
        }
        let nudge = NoToolTurnNudges.reasoningChannel(
            namedCalls: namedCalls,
            allowedToolNames: context.allowedToolNames,
            mode: context.result.toolCallingMode)
        return await appendRetryNudge(
            nudge, stepID: context.stepID, taskID: context.task.id,
            conversationMessages: &conversationMessages)
    }

    private func handleThinkingDriftIfPresent(
        context: NoToolTurnContext,
        conversationMessages: inout [ChatMessage]
    ) async -> LLMStepStop? {
        let assistantTrimmedLength = context.result.assistantContent
            .trimmingCharacters(in: .whitespacesAndNewlines).count
        let thinkingTrimmedLength = context.result.thinkingContent
            .trimmingCharacters(in: .whitespacesAndNewlines).count
        let isDrift = ConversationRepairService.isThinkingDrift(
            thinkingLength: thinkingTrimmedLength,
            contentLength: assistantTrimmedLength,
            toolCallCount: context.result.resolvedToolCalls.count
        )
        guard isDrift, !isStepInRevision(stepID: context.stepID, taskID: context.task.id) else {
            executionStates[context.stepKey]?.consecutiveDriftTurnCount = 0
            return nil
        }
        if let stop = await escalateOrResetCap(
            context: context,
            counter: \.consecutiveDriftTurnCount,
            limit: 2,
            failurePrefix: "Drift cap exceeded",
            question: {
                Self.driftEscalationQuestion(
                    roleName: context.roleForMessage.displayName,
                    thousandsOfCharacters: thinkingTrimmedLength / 1000)
            }
        ) {
            return stop
        }
        let nudge = NoToolTurnNudges.thinkingDrift(thousandsOfCharacters: thinkingTrimmedLength / 1000)
        return await appendRetryNudge(
            nudge, stepID: context.stepID, taskID: context.task.id,
            conversationMessages: &conversationMessages)
    }

    private func handleMessageLoopIfDetected(
        context: NoToolTurnContext,
        conversationMessages: inout [ChatMessage]
    ) async -> LLMStepStop? {
        guard !isStepInRevision(stepID: context.stepID, taskID: context.task.id) else { return nil }
        let recent = executionStates[context.stepKey]?.recentNoToolAssistantContents
            ?? ConversationRepairService.recentNoToolAssistantContents(in: conversationMessages)
        switch ConversationRepairService.classifyMessageLoop(recentNoToolAssistantContents: recent) {
        case .refusalLoop(let count, _):
            let question = Self.refusalLoopEscalationQuestion(
                roleName: context.roleForMessage.displayName, count: count)
            let escalated = await setNeedsSupervisorInput(
                stepID: context.stepID, taskID: context.task.id, question: question)
            guard escalated else {
                return .toolFailure(message: "Refusal-loop cap exceeded but Supervisor escalation failed to persist; aborting step.")
            }
            return .needsSupervisorInput(question: question)
        case .repetitiveNonTool(let count):
            let retryMessage = Self.repetitiveNonToolNudge(
                count: count,
                allowedToolNames: context.allowedToolNames,
                questionnaire: SupervisorQuestionShape.isQuestionnaire(
                    ModelTokenCleaner.clean(context.result.assistantContent)),
                mode: context.result.toolCallingMode)
            return await appendRetryNudge(
                retryMessage, stepID: context.stepID, taskID: context.task.id,
                conversationMessages: &conversationMessages)
        case .noLoop:
            return nil
        }
    }

    private func handleEnvelopeOrPlanningNoToolTurn(
        context: NoToolTurnContext,
        originalContent: String,
        cleanedContent: String,
        nearMissSentinel: String?,
        conversationMessages: inout [ChatMessage]
    ) async -> LLMStepStop? {
        if context.result.sawHarmonyMarker,
           let stop = await handleHarmonyMarkerWithoutCalls(
               context: context, conversationMessages: &conversationMessages)
        {
            return stop
        }
        if !originalContent.isEmpty && cleanedContent.isEmpty {
            let retryMessage = NoToolTurnNudges.tokensOnly(
                allowedToolNames: context.allowedToolNames, mode: context.result.toolCallingMode)
            return await appendRetryNudge(
                retryMessage, stepID: context.stepID, taskID: context.task.id,
                conversationMessages: &conversationMessages)
        }
        if context.wireIsMidPlanning {
            return await handlePlanningPhaseNoToolTurn(
                context: context,
                cleanedContent: cleanedContent,
                nearMissSentinel: nearMissSentinel,
                conversationMessages: &conversationMessages)
        }
        if let nearMissSentinel, checkArtifactCompleteness(stepID: context.stepID, taskID: context.task.id) == nil {
            return await handleUnrecognisedSentinel(
                sentinel: nearMissSentinel,
                originalContent: originalContent,
                context: context,
                conversationMessages: &conversationMessages)
        }
        return nil
    }

    private func handleHarmonyMarkerWithoutCalls(
        context: NoToolTurnContext,
        conversationMessages: inout [ChatMessage]
    ) async -> LLMStepStop? {
        let envelopeSource = context.result.harmonyBuffer.isEmpty
            ? context.result.assistantContent : context.result.harmonyBuffer
        let issue = ToolCallParsingHelpers.classifyHarmonyCallIssue(
            in: envelopeSource, knownNames: context.knownNames)
        await recordFailedToolCallAttemptIfNeeded(
            stepID: context.stepID, taskID: context.task.id, runID: context.runID,
            issue: issue, envelope: envelopeSource, runtime: context.runtime)
        let retryMessage: String?
        switch issue {
        case .missingToolName:
            executionStates[context.stepKey]?.consecutiveHarmonyParseFailureCount = 0
            retryMessage = NoToolTurnNudges.missingToolName(
                allowedToolNames: context.allowedToolNames, mode: context.result.toolCallingMode)
        case .toolNameInsideArguments:
            executionStates[context.stepKey]?.consecutiveHarmonyParseFailureCount = 0
            retryMessage = NoToolTurnNudges.toolNameInsideArguments(
                allowedToolNames: context.allowedToolNames, mode: context.result.toolCallingMode)
        case .malformedJSON:
            if let stop = await escalateOrResetCap(
                context: context,
                counter: \.consecutiveHarmonyParseFailureCount,
                limit: 3,
                failurePrefix: "Parse-failure cap exceeded",
                question: { Self.malformedJSONEscalationQuestion(roleName: context.roleForMessage.displayName) }
            ) {
                return stop
            }
            let defect = ToolCallParsingHelpers.malformedJSONDiagnostic(
                in: envelopeSource, knownNames: context.knownNames)
                .map { "parser error: \($0)" }
                ?? "e.g. a missing closing brace `}`, an unescaped quote inside a string, or a trailing comma"
            retryMessage = NoToolTurnNudges.malformedJSON(
                defect: defect,
                allowedToolNames: context.allowedToolNames,
                failingToolName: ToolCallParsingHelpers.intendedToolName(
                    in: envelopeSource, knownNames: context.knownNames),
                mode: context.result.toolCallingMode)
        case .noCallEnvelope:
            retryMessage = NoToolTurnNudges.noCallEnvelope(
                allowedToolNames: context.allowedToolNames, mode: context.result.toolCallingMode)
        case .noEnvelopeAttempt:
            retryMessage = nil
        }
        guard let retryMessage else { return nil }
        return await appendRetryNudge(
            retryMessage, stepID: context.stepID, taskID: context.task.id,
            conversationMessages: &conversationMessages)
    }

    private func handlePlanningPhaseNoToolTurn(
        context: NoToolTurnContext,
        cleanedContent: String,
        nearMissSentinel: String?,
        conversationMessages: inout [ChatMessage]
    ) async -> LLMStepStop {
        if nearMissSentinel != nil
            || BareToolCallSalvage.looksLikeToolCallAttempt(cleanedContent, knownNames: context.knownNames)
        {
            let nudge = NoToolTurnNudges.planningSalvage(
                allowedToolNames: context.allowedToolNames, mode: context.result.toolCallingMode)
            return await appendRetryNudge(
                nudge, stepID: context.stepID, taskID: context.task.id,
                conversationMessages: &conversationMessages)
        }
        let plan = cleanedContent.isEmpty ? "(no plan provided)" : cleanedContent
        if let delegate, isExecutionLive(stepID: context.stepID, taskID: context.task.id) {
            _ = await delegate.mutateTask(taskID: context.task.id) { task in
                guard let runIndex = task.runs.indices.last,
                      let stepIndex = task.runs[runIndex].steps.firstIndex(where: { $0.id == context.stepID })
                else { return }
                if task.runs[runIndex].steps[stepIndex].scratchpad == nil {
                    task.runs[runIndex].steps[stepIndex].scratchpad = plan
                }
            }
        }
        return await appendRetryNudge(
            NoToolTurnNudges.planRecorded(),
            stepID: context.stepID, taskID: context.task.id,
            conversationMessages: &conversationMessages)
    }

    private func handleUnrecognisedSentinel(
        sentinel: String,
        originalContent: String,
        context: NoToolTurnContext,
        conversationMessages: inout [ChatMessage]
    ) async -> LLMStepStop {
        await recordNonDispatchedAttempt(
            stepID: context.stepID, taskID: context.task.id, runID: context.runID,
            name: "unparsed_tool_call", code: "UNPARSED_SENTINEL",
            message: "Tool-call sentinel `\(sentinel)` was not recognised; not dispatched.",
            envelope: originalContent, runtime: context.runtime)
        if let stop = await escalateOrResetCap(
            context: context,
            counter: \.consecutiveHarmonyParseFailureCount,
            limit: 3,
            failurePrefix: "Sentinel-failure cap exceeded",
            question: {
                Self.unrecognisedSentinelEscalationQuestion(
                    roleName: context.roleForMessage.displayName, sentinel: sentinel)
            }
        ) {
            return stop
        }
        let nudge = NoToolTurnNudges.unrecognisedSentinel(
            sentinel: sentinel,
            allowedToolNames: context.allowedToolNames,
            mode: context.result.toolCallingMode)
        return await appendRetryNudge(
            nudge, stepID: context.stepID, taskID: context.task.id,
            conversationMessages: &conversationMessages)
    }

    private func handleProducingOrAdvisoryNoToolTurn(
        context: NoToolTurnContext,
        cleanedContent: String,
        conversationMessages: inout [ChatMessage]
    ) async -> LLMStepStop {
        if let roleDef = context.roleDefinition, !roleDef.dependencies.producesArtifacts.isEmpty {
            if let artifactStop = checkArtifactCompleteness(stepID: context.stepID, taskID: context.task.id) {
                return artifactStop
            }
            let retryMessage: String
            if isStepInRevision(stepID: context.stepID, taskID: context.task.id) {
                retryMessage = NoToolTurnNudges.revisionArtifacts(
                    allowedToolNames: context.allowedToolNames, mode: context.result.toolCallingMode)
            } else {
                let missing = outstandingArtifactNames(
                    stepID: context.stepID, task: context.task,
                    fallback: roleDef.dependencies.producesArtifacts)
                retryMessage = Self.missingArtifactsNudge(
                    missing: missing, mode: context.result.toolCallingMode)
            }
            return await appendRetryNudge(
                retryMessage, stepID: context.stepID, taskID: context.task.id,
                conversationMessages: &conversationMessages)
        }
        let retryMessage = Self.noToolCallNudge(
            allowedToolNames: context.allowedToolNames,
            questionnaire: SupervisorQuestionShape.isQuestionnaire(cleanedContent),
            mode: context.result.toolCallingMode)
        return await appendRetryNudge(
            retryMessage, stepID: context.stepID, taskID: context.task.id,
            conversationMessages: &conversationMessages)
    }

    /// The deliverables `stepID` still owes, read from the same record
    /// `checkArtifactCompleteness` reads (`delegate.loadedTask`, falling back to the
    /// iteration's `task`) so the nudge and the completion terminal agree. `fallback` is the
    /// role definition's list, used only when the step carries no `expectedArtifacts` of
    /// its own — the shape test fixtures build; a production step is created with the
    /// role's list, and reaching this branch means at least one of them is outstanding.
    private func outstandingArtifactNames(stepID: String, task: NTMSTask, fallback: [String]) -> [String] {
        let current = delegate?.loadedTask(task.id) ?? task
        guard let step = current.runs.last?.steps.first(where: { $0.id == stepID }) else { return fallback }
        let missing = step.missingArtifactNames
        return missing.isEmpty ? fallback : missing
    }

    // MARK: - Failed Tool-Call Surfacing

    /// Surfaces a tool-call attempt the parser could not dispatch (`.malformedJSON` with an
    /// actual `<|call|>` block, or `.missingToolName`) as a visible, errored `StepToolCall`
    /// card. Without it the failed attempt is invisible in Team Activity — only a retry nudge
    /// appears in the conversation. UI/audit-only: the card lives in `step.toolCalls` (which
    /// the feed renders one card per entry) and never reaches the LLM wire conversation, which
    /// is built from `step.llmConversation`. A `<|channel|>`-only buffer or an inlined role
    /// turn (`.noEnvelopeAttempt`) is NOT a tool-call attempt → no card (avoids noise).
    private func recordFailedToolCallAttemptIfNeeded(
        stepID: String,
        taskID: Int,
        runID: Int,
        issue: ToolCallParsingHelpers.HarmonyCallIssue,
        envelope: String,
        // No default, deliberately. The production caller holds a non-optional `ToolRuntime`
        // (`+ToolIteration`), so `= nil` served only the DEBUG test helper — and turned a
        // convenience into a silent parity break: `if let runtime` below writes the feed card
        // and drops BOTH per-run audit rows, so a future caller that forgot the argument
        // would ship a run whose logs disagree with its own feed. Same class as rule #199;
        // now the compiler carries the claim a comment used to.
        runtime: ToolRuntime?
    ) async {
        let name: String
        let code: String
        let message: String
        switch issue {
        case .missingToolName(let inferred):
            name = inferred ?? "unknown_tool"
            code = "MISSING_TOOL_NAME"
            message = "Tool-call JSON parsed but had no top-level `name` field; not dispatched."
        case .toolNameInsideArguments(let nested):
            // Named after what the model actually wrote, not `unknown_tool`: the card is the
            // human's record of what the parser saw, and "unknown" was false — the id was
            // right there, one level too deep. The CODE stays `MISSING_TOOL_NAME` so the
            // `jq` audits in `.claude/skills/train-app` keep matching; the message is what
            // separates the two cases.
            name = nested
            code = "MISSING_TOOL_NAME"
            message = "Tool-call JSON put the tool id inside `arguments` (`\(nested)`), "
                + "and no tool of that name is registered; not dispatched."
        case .malformedJSON:
            // Only surface when an actual call block was attempted — a channel-only or
            // token-only buffer is a formatting hiccup, not a tool-call attempt.
            guard envelope.contains(CallMarkerStrategy.callMarker) else { return }
            name = "malformed_tool_call"
            code = "MALFORMED_TOOL_CALL"
            message = "Tool-call JSON could not be parsed; not dispatched."
        case .noCallEnvelope, .noEnvelopeAttempt:
            // No call block was opened, so there is no attempt to surface. (Before the
            // split, `.noCallEnvelope` reached here as `.malformedJSON` and was filtered
            // by the guard above — same outcome, now stated rather than incidental.)
            return
        }
        await recordNonDispatchedAttempt(
            stepID: stepID, taskID: taskID, runID: runID,
            name: name, code: code, message: message, envelope: envelope, runtime: runtime)
    }

    /// Writes one errored `StepToolCall` card and mirrors it into both per-run logs.
    ///
    /// Extracted from `recordFailedToolCallAttemptIfNeeded` when the near-miss branch
    /// needed the same surfacing: the CLASSIFICATION of a non-dispatched attempt differs
    /// per branch (a `HarmonyCallIssue` behind the marker latch, an unrecognised sentinel
    /// in front of it), but what happens to it afterwards is one behaviour and belongs in
    /// one place. Deliberately NOT reached by adding a `HarmonyCallIssue` case: that enum
    /// classifies a buffer in which a marker was already found, and a near-miss is by
    /// definition a buffer where none was.
    private func recordNonDispatchedAttempt(
        stepID: String,
        taskID: Int,
        runID: Int,
        name: String,
        code: String,
        message: String,
        envelope: String,
        runtime: ToolRuntime?
    ) async {
        let rawEnvelope = Self.extractCallEnvelope(from: envelope) ?? envelope
        let resultJSON = JSONUtilities.jsonStringForToolArgs([
            "ok": false,
            "error": ["code": code, "message": message],
        ])
        let card = StepToolCall(
            name: name, argumentsJSON: rawEnvelope, resultJSON: resultJSON, isError: true)
        await appendToolCalls(stepID: stepID, taskID: taskID, toolCalls: [card])

        // Mirror into BOTH per-run logs (tool_calls.jsonl + network_log.json) with the
        // SAME name/envelope as the card, so both audits match the feed. Off the main
        // actor (the loggers do synchronous file I/O).
        if let runtime {
            Task.detached { [runtime] in
                runtime.logNonExecutedCall(
                    taskID: taskID,
                    runID: runID,
                    roleID: stepID,
                    toolName: name,
                    argumentsJSON: rawEnvelope,
                    resultJSON: resultJSON,
                    errorMessage: message
                )
            }
        }
    }

    /// Extracts the `{…}` JSON body of the first `<|call|>` block for the failed card's
    /// arguments. Returns nil when no call envelope is present (caller stores the buffer
    /// verbatim — `StepToolCall.argumentsJSON` may hold partial/invalid JSON by contract).
    private static func extractCallEnvelope(from text: String) -> String? {
        guard let callRange = text.range(of: CallMarkerStrategy.callMarker) else { return nil }
        let tail = text[callRange.upperBound...]
        let start = ToolCallParsingHelpers.skipWhitespace(in: tail, from: tail.startIndex)
        guard start < tail.endIndex, tail[start] == "{" else { return nil }
        // The `<|end|>`-bounded RAW bytes, not the walker's span: the card exists to show
        // the model's attempt verbatim, and the walker's EOF salvage TRUNCATES mid-value
        // and pads synthetic closers — bytes the model never emitted. CubeCraft task 8
        // run 0 recorded `old_text` cut at its `]` plus a fabricated `}}`, and the
        // truncation read as the model's defect during diagnosis when the model's actual
        // `old_text` was complete. The walker remains the fallback for a buffer with no
        // end marker (a cut-off stream), where no better boundary exists.
        if let (body, _) = ToolCallParsingHelpers.endMarkerBoundedBody(
            in: tail, from: start, endMarker: CallMarkerStrategy.endMarker)
        {
            return body.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return ToolCallParsingHelpers.extractJSONBracedValue(in: tail, from: start)?.0
    }

    // MARK: - Stream Loop Break (top-level)

    /// Recovers a TOP-LEVEL step whose stream was broken mid-flight by an in-stream
    /// thinking loop (`performStreamingCall` already discarded the looping
    /// generation). `LoopRecoveryPolicy` decides:
    ///  - within the retry budget → append a correction turn and re-enter the loop.
    ///    The correction is load-bearing: the discarded turn never entered the
    ///    conversation and `performStreamingCall` takes it by value, so WITHOUT a
    ///    perturbation the next request is byte-identical to the one that just
    ///    looped and re-enters the same loop (observed in production: two 40-second
    ///    breaks 46ms apart, then a silently-ended Autovisor pass);
    ///  - budget exhausted → a mode-aware terminal: manual → escalate to Supervisor;
    ///    autonomous chat-mode → park with the diagnostic when something will wake
    ///    the role again, else graceful finish; autonomous non-chat → fail the step
    ///    (honest, no busy-spin).
    func handleStreamLoopBreak(
        stepID: String,
        signal: LoopSignal,
        task: NTMSTask,
        roleForMessage: Role,
        supervisorMode: SupervisorMode,
        allowedToolNames: Set<String>,
        conversationMessages: inout [ChatMessage]
    ) async -> LLMStepStop {
        let stepKey = TaskStepKey(taskID: task.id, stepID: stepID)
        let n = (executionStates[stepKey]?.consecutiveThinkingLoopBreaks ?? 0) + 1
        executionStates[stepKey]?.consecutiveThinkingLoopBreaks = n
        let team = resolveTeam(task: task)
        let decision = LoopRecoveryPolicy.decide(
            signal: signal,
            breakCount: n,
            maxRetries: LLMConstants.maxThinkingLoopBreaks,
            supervisorMode: supervisorMode,
            isChatMode: team?.isChatMode ?? false,
            // Only the Autovisor manager or an external-agent-owned task has a waker
            // (its recurrence + event wakes, or the external agent answering). Resolved
            // here rather than inside the pure policy so no team identity leaks into it.
            canParkForSupervisor: team?.templateID == AutovisorConstants.teamTemplateID
                || task.origin?.isExternalAgent == true,
            roleName: roleForMessage.displayName,
            allowedToolNames: allowedToolNames
        )
        switch decision {
        case .retryWithNudge(let nudge):
            // Appended, never spliced or rewritten in place: removing or rewriting an
            // earlier nudge would change an EARLY byte, invalidating the server's KV
            // prefix from that point — a full re-prefill to save ~115 tokens, in the one
            // subsystem built to keep that prefix intact. An append is the only
            // prefix-preserving mutation.
            //
            // `maxThinkingLoopBreaks` bounds nudges within ONE episode only:
            // `consecutiveThinkingLoopBreaks` resets on every clean stream
            // (`+ToolIteration`), so `break → nudge → clean stream → break` is reachable and
            // a step can carry several. That is why `nudgePrefix` is anchored to the note's
            // own position instead of to "your previous turn" — each copy has to stay true
            // when it is read again dozens of turns later (both providers are stateless;
            // nothing prunes the conversation).
            conversationMessages.append(ChatMessage(role: .user, content: nudge))
            await appendLLMMessage(
                stepID: stepID, taskID: task.id, role: .user, content: nudge,
                sourceContext: .loopCorrection)
            return .continueLoop
        case .terminal(let terminal):
            executionStates[stepKey]?.consecutiveThinkingLoopBreaks = 0
            switch terminal {
            case .escalateSupervisor(let question):
                let escalated = await setNeedsSupervisorInput(
                    stepID: stepID, taskID: task.id, question: question)
                guard escalated else {
                    return .toolFailure(message: "Thinking-loop cap exceeded but Supervisor escalation failed to persist; aborting step. Question would have been: \(question)")
                }
                return .needsSupervisorInput(question: question)
            case .parkForSupervisor(let question):
                // Same loop-top handoff as `.finishGraceful` and the idle park, and
                // for the same reason the idle park uses it: the lifecycle guard
                // persists the wire transcript BEFORE publishing the park. Calling
                // `setNeedsSupervisorInput` here instead would publish "parked,
                // answer me" while the transcript is still empty, and the queued-
                // message backstop it fires synchronously could resume the step
                // against nothing.
                executionStates[stepKey]?.parkQuestionOverride = question
                executionStates[stepKey]?.parkForEventsRequested = true
                return .continueLoop
            case .finishGraceful:
                // Mirror the loop-top handoff pattern (same as the idle park): flag
                // finish so the step-lifecycle while-loop guard calls
                // `finishStepGraceful` at the top of the next iteration (preserving
                // the transcript/usage persist sequence). Calling it directly here
                // would bypass that.
                executionStates[stepKey]?.finishRequested = true
                return .continueLoop
            case .failStep(let message):
                return .toolFailure(message: message)
            }
        }
    }

    /// Increments `consecutiveNonProductiveTurns` and terminates the step once the cap is
    /// reached. Called after ANY non-productive turn — no tool calls at all, only
    /// `ask_supervisor` (auto-answered, so not progress), or a batch whose every result
    /// came back an error. Returns a stop when the cap is reached AND the terminal
    /// actually landed; `nil` otherwise, leaving room for
    /// `LLMConstants.maxNonProductiveTurns - 1` nudges to recover first.
    ///
    /// **Counted for EVERY role, not just an advisory one under autonomous mode.** The old
    /// guards (`isAdvisory && isAutonomousSupervisorMode`) plus a chat-mode-only terminal
    /// left five shapes with no bound at all: a repetitive-text turn (which returned above
    /// the counter entirely), a producing role, manual supervisor mode, an unresolved role
    /// definition, and an advisory role in a non-chat team. `maxToolIterations` is `0`, so
    /// each of those was an infinite loop, not a slow one.
    ///
    /// Revision is the one deliberate exemption — the Supervisor is already driving, so
    /// the runaway this bounds cannot happen unobserved.
    ///
    /// The TERMINAL is role-shaped, and that distinction is the whole point of this
    /// function's shape:
    ///  - **Autovisor manager** → park for events (`.continueLoop` + the loop-top
    ///    flag). Its designed terminal is the `wait_for_events` idle park, which
    ///    preserves the conversation for a human continuation, reads as idle in the
    ///    sidebar (`autovisorIsIdleParked`), and keeps the recurrence/event supersede
    ///    protections live. Finishing it `.done` instead abandons the transcript on
    ///    the next human message, drops those protections, and hands the queue to the
    ///    `.done`-chat give-up path.
    ///  - **every other chat advisory role** (autonomous mode) → finish `.done` (below).
    ///  - **everything else** — a producing role, manual supervisor mode, a non-chat
    ///    advisory role, an unresolved role definition → escalate to the Supervisor.
    ///    Never force `.done` there: a producing role that never submitted its artifacts
    ///    would strand the pipeline with the role marked complete and no deliverable, and
    ///    in manual mode there is a human who can simply answer. `TeamEngine.runLoop`'s
    ///    transition to `.needsSupervisorInput` is mode-independent, so the Autovisor or
    ///    the human picks it up either way.
    ///
    /// Important: the finish path writes `roleStatuses[roleID] = .done` directly, bypassing
    /// `handleRoleCompleted`. That function would route an `.finalOnly` (default)
    /// acceptance into `.needsAcceptance`, which the engine's chat-mode arm in the
    /// `readyRoleIDs.isEmpty` block does NOT exit cleanly — leaving the role at
    /// `.needsAcceptance` deadlocks into `transition(to: .failed)` with
    /// "Execution stalled". Setting role.done here mirrors the semantics of
    /// `NTMSOrchestrator.finishAdvisoryRole` and lets the engine's chat-mode
    /// all-terminal arm transition to `.done`. Bypass is gated to chat-mode
    /// teams — non-chat teams (e.g. a custom FAANG variant with an advisory
    /// role) route through `handleRoleCompleted` so the engine's `.finalOnly`
    /// acceptance plumbing fires correctly.
    ///
    /// CLAUDE.md §7 discipline: `mutateTask`'s `Bool` return only means
    /// "persisted" — the closure can short-circuit (run/step indices fail to
    /// resolve after restart/revision) and `mutateTask` still returns true.
    /// We use a captured `didApply` flag to detect that and refuse to
    /// announce completion when the mutation didn't actually run.
    /// The park question for a manager that hit the non-productive-turn cap.
    ///
    /// DUAL-MASTER: it renders as the pending question in the activity-feed composer and
    /// QuickCapture answer mode (human), AND it reaches the model — `PromptBuilder` emits an
    /// unanswered `step.supervisorQuestion` as a `.user` turn, and `+PipelineContext` repeats
    /// it for every downstream role. So it names the observable fact and the capability to
    /// change, never the Settings pane: truthful for the human, actionable-shaped for the
    /// model. Deliberately NOT `AutovisorConstants.idleParkQuestion` — see the call site.
    /// Shared formatting wrapper for the cap escalations `handleNoToolCalls` raises (each
    /// caller already carries its own `RuntimePromptRegistry` row).
    ///
    /// Addressed to the Supervisor, which under `SupervisorMode.autonomous` is an LLM
    /// (`SupervisorAutoAnswerService`) and whose answer is replayed into the role's own next
    /// request — so these are model-facing text too, and `Ratchet/NudgeTextPinTests` reads
    /// them for politeness tokens and reader's-present anchoring.
    private nonisolated static func roleEscalationQuestion(
        roleName: String,
        _ detail: String
    ) -> String {
        "Role \(roleName) \(detail)"
    }

    nonisolated static func reasoningEnvelopeEscalationQuestion(roleName: String) -> String {
        roleEscalationQuestion(roleName: roleName, """
            wrote its tool call inside its reasoning \
            on two consecutive turns. Nothing dispatches from there, so both turns did \
            nothing — the model is not moving the call into its reply on its own. Advise \
            how to proceed (give an explicit next step, restart the role with a \
            different model, or mark the step failed).
            """)
    }

    /// runtime-prompt
    nonisolated static func driftEscalationQuestion(
        roleName: String, thousandsOfCharacters: Int
    ) -> String {
        roleEscalationQuestion(roleName: roleName, """
            produced two consecutive long reasoning \
            responses (~\(thousandsOfCharacters)k characters of internal thinking \
            in the second response) without calling any tool. The model is reasoning instead of acting \
            — advise how to proceed (clarify the task, give an explicit next step, \
            or mark the step failed).
            """)
    }

    /// runtime-prompt
    nonisolated static func refusalLoopEscalationQuestion(roleName: String, count: Int) -> String {
        roleEscalationQuestion(roleName: roleName, """
            emitted \(count) consecutive refusal messages without \
            calling any tools. The model appears stuck — advise how to proceed (answer the \
            underlying need, provide explicit instructions, or mark the step failed).
            """)
    }

    /// runtime-prompt
    nonisolated static func malformedJSONEscalationQuestion(roleName: String) -> String {
        // The example defect is safe to name now that `.noCallEnvelope` is its own case: the
        // arm that raises this fires only when a `<|call|>` block really was opened and its
        // payload really is broken JSON. Before the split it also fired for envelopes
        // containing no JSON at all, misdiagnosing the fault to the HUMAN reading this.
        roleEscalationQuestion(roleName: roleName, """
            produced 3 consecutive malformed \
            tool-call JSON envelopes (often an unescaped `"` inside a string literal — \
            a common defect when models emit HTML/JS content inside `create_artifact`). \
            The model cannot self-correct from generic retry hints. Restart the role \
            with a different model, simplify the brief to avoid embedded markup, or \
            mark the step failed and re-plan.
            """)
    }

    /// runtime-prompt
    nonisolated static func unrecognisedSentinelEscalationQuestion(
        roleName: String, sentinel: String
    ) -> String {
        roleEscalationQuestion(roleName: roleName, """
            produced 3 consecutive tool calls whose \
            opening sentinel the parser could not recognise — the model writes \
            `\(sentinel)` where the format is `<|call|>`. On an append-only wire \
            it is copying its own broken form back from the conversation, so a nudge \
            cannot reach it. Restart the role with a different model, or mark the step \
            failed and re-plan.
            """)
    }

    /// runtime-prompt
    nonisolated static func nativeCallRejectedEscalationQuestion(roleName: String) -> String {
        roleEscalationQuestion(roleName: roleName, """
            produced 3 consecutive tool calls the server's parser could not \
            read — the model is not producing the call syntax it was trained on, and a \
            correction cannot show it a syntax the app never sees. Restart the role with a \
            different model, or mark the step failed and re-plan.
            """)
    }

    /// runtime-prompt
    nonisolated static func outputTruncatedEscalationQuestion(roleName: String) -> String {
        roleEscalationQuestion(roleName: roleName, """
            hit the server's output limit on two consecutive turns without \
            calling any tool — the model is reasoning in circles until it is cut off. Advise \
            how to proceed (name the exact tool and arguments to use, restart the role with a \
            different model, or mark the step failed).
            """)
    }

    nonisolated static func noToolParkQuestion(turns: Int) -> String {
        """
        The Autovisor produced \(turns) consecutive turns without calling any tool, so this review pass \
        could not end normally (it never reached wait_for_events). Send a message to steer it, or switch \
        the model it runs on if this keeps happening.
        """
    }

    /// The Supervisor question for a role that hit the cap with no role-shaped terminal of
    /// its own. Human facing: it names the observable fact and the three things the human
    /// (or the Autovisor answering on their behalf) can actually do.
    nonisolated static func nonProductiveEscalationQuestion(roleName: String, turns: Int) -> String {
        roleEscalationQuestion(roleName: roleName, """
            produced \(turns) consecutive turns without completing a single tool \
            call, so this step cannot advance on its own. Advise how to proceed (clarify \
            the task, give an explicit next step, or mark the step failed).
            """)
    }

    func noteNonProductiveTurn(
        stepID: String,
        taskID: Int,
        roleDefinition: TeamRoleDefinition?
    ) async -> LLMStepStop? {
        let stepKey = TaskStepKey(taskID: taskID, stepID: stepID)
        guard !isStepInRevision(stepID: stepID, taskID: taskID),
              executionStates[stepKey] != nil
        else { return nil }
        executionStates[stepKey]!.consecutiveNonProductiveTurns += 1
        let count = executionStates[stepKey]!.consecutiveNonProductiveTurns
        guard count >= LLMConstants.maxNonProductiveTurns else { return nil }

        // Hard guard: without a delegate, the bypass path can't land at all —
        // falling through and announcing completion would write a fake
        // assistant message and return `.completed` despite step still being
        // `.running`. Keep counter incremented (so the next iteration notices
        // the cap is past) and bail out by returning nil.
        guard let delegate else {
            return nil
        }

        // The Autovisor manager parks instead of finishing. Same loop-top handoff
        // the idle park and the thinking-loop terminal use, for the same reason:
        // the lifecycle guard persists the wire transcript BEFORE publishing the
        // park, and `setNeedsSupervisorInput` synchronously fires the queued-message
        // backstop — publishing from here could resume the step against an empty
        // transcript. Costs no LLM round-trip: the guard runs above
        // `safetyIterations += 1`, so `.continueLoop` parks without another call.
        //
        // The question is the DIAGNOSTIC, never `idleParkQuestion`: that constant is
        // matched verbatim by `taskHasIdleParkStep` and the sidebar gates the
        // manager's attention badge on `!isIdleParked`, so reusing it would render a
        // manager that stopped driving its own loop pixel-identical to a healthy
        // `wait_for_events` idle — hiding exactly what the human needs to see.
        if isAutovisorStep(stepID: stepID, taskID: taskID) {
            executionStates[stepKey]!.consecutiveNonProductiveTurns = 0
            executionStates[stepKey]!.parkQuestionOverride = Self.noToolParkQuestion(turns: count)
            executionStates[stepKey]!.parkForEventsRequested = true
            return .continueLoop
        }

        // Chat-mode-only bypass (I6): direct status writes are safe only when
        // the engine's chat-mode arm consumes them. Non-chat teams must route
        // through `handleRoleCompleted` so acceptance/checkpointing plumbing
        // fires. If we can't determine chat-mode (no team, no task), prefer
        // safety: don't bypass — escalate below instead of finishing.
        let isChatMode = (delegate.loadedTask(taskID).flatMap(resolveTeam(task:))?.isChatMode) ?? false
        if let roleDef = roleDefinition, roleDef.isAdvisory, isChatMode,
           isAutonomousSupervisorMode(taskID: taskID) {
            // CLAUDE.md §7 capture-flag discipline lives in the shared helper.
            guard await markChatModeAdvisoryStepDone(stepID: stepID, taskID: taskID) else {
                // Don't reset the counter — leave it at its current value so a
                // retry on the next iteration will re-attempt rather than silently
                // burying the threshold breach. Don't post a "finished" message
                // either — that would lie about state that didn't change.
                return nil
            }

            executionStates[stepKey]!.consecutiveNonProductiveTurns = 0
            let finishNote = "Advisory role auto-finished after \(count) consecutive turns without productive tool calls."
            await appendLLMMessage(stepID: stepID, taskID: taskID, role: .assistant, content: finishNote)
            return .completed
        }

        // Everything else escalates to the Supervisor rather than looping forever: a
        // producing role (whose natural terminal, artifact completeness, a non-productive
        // loop never reaches), manual supervisor mode (there IS a human to ask), an
        // advisory role in a non-chat team, or a role definition that didn't resolve.
        // Same failed-persist discipline as the drift and refusal caps above — a silent
        // transition to "needs Supervisor input" with no question rendered is strictly
        // worse than the loop it replaced.
        let roleName = roleDefinition?.name ?? stepID
        let question = Self.nonProductiveEscalationQuestion(roleName: roleName, turns: count)
        let escalated = await setNeedsSupervisorInput(
            stepID: stepID, taskID: taskID, question: question)
        guard escalated else {
            return .toolFailure(message: "Non-productive-turn cap exceeded but Supervisor escalation failed to persist; aborting step. Question would have been: \(question)")
        }
        // Reset so a post-supervisor continuation starts clean (mirrors the drift cap).
        executionStates[stepKey]?.consecutiveNonProductiveTurns = 0
        return .needsSupervisorInput(question: question)
    }

    /// Writes `step.done` + `roleStatuses[roleID] = .done` directly, the chat-mode
    /// advisory completion that lets the engine's chat-mode all-terminal arm reach
    /// `.done` (bypassing `handleRoleCompleted`'s `.finalOnly` → `.needsAcceptance`
    /// routing, which deadlocks in chat mode). Shared by `noteNonProductiveTurn`
    /// (the no-tool backstop) and `finishStepGraceful` (loop-recovery
    /// `.finishGraceful` terminal + `requestFinish`).
    /// Returns `true` only when the mutation actually landed — CLAUDE.md §7: a
    /// `mutateTask == true` return can hide a closure that short-circuited.
    func markChatModeAdvisoryStepDone(stepID: String, taskID: Int) async -> Bool {
        await mutateCurrentRunAndStep(stepID: stepID, taskID: taskID) { run, stepIndex in
            let now = MonotonicClock.shared.now()
            let roleID = run.steps[stepIndex].effectiveRoleID
            run.steps[stepIndex].status = .done
            run.steps[stepIndex].completedAt = now
            run.roleStatuses[roleID] = .done
            run.updatedAt = now
        }
    }

    /// Completes a step whose `finishRequested` flag was set (the loop-recovery
    /// `.finishGraceful` terminal, or `requestFinish`). Chat-mode advisory roles
    /// finish directly as `.done` via `markChatModeAdvisoryStepDone` + the proven
    /// `completeStepSuccess` terminal sequence (mirrors `noteNonProductiveTurn`);
    /// any other team routes through `completeStepNeedsAcceptance`, preserving the
    /// acceptance flow the non-chat advisory "Finish Role" path expects.
    func finishStepGraceful(stepID: String, taskID: Int) async {
        let isChatMode: Bool = {
            guard let delegate,
                  let task = delegate.loadedTask(taskID) else { return false }
            return resolveTeam(task: task)?.isChatMode ?? false
        }()
        if isChatMode {
            _ = await markChatModeAdvisoryStepDone(stepID: stepID, taskID: taskID)
            await completeStepSuccess(stepID: stepID, taskID: taskID)
        } else {
            await completeStepNeedsAcceptance(stepID: stepID, taskID: taskID)
        }
    }

    /// Gates `noteNonProductiveTurn` — BOTH its terminals, the manager's park and the
    /// chat-advisory finish: with a human Supervisor in the loop
    /// (`.manual`), the role can wait indefinitely for a "Finish Role" click; without
    /// one (`.autonomous`), it would loop forever once it stops calling tools.
    private func isAutonomousSupervisorMode(taskID: Int) -> Bool {
        guard let delegate,
              let task = delegate.loadedTask(taskID),
              let team = resolveTeam(task: task)
        else { return false }
        return team.settings.supervisorMode == .autonomous
    }

    // MARK: - Message-loop ring

    /// Rebuilds `StepExecutionState.recentNoToolAssistantContents` from `wire` — the same walk
    /// `ConversationRepairService.detectMessageLoop` performs, run ONCE per event that replaces
    /// or shrinks the array rather than once per iteration.
    ///
    /// Three PRODUCTION call sites, each a shrink/replace event (the two DEBUG helpers in
    /// `+TestHelpers`, `_testHandleNoToolCalls` and `_testSeedMessageLoopRing`, route through it
    /// as well and are excluded from the pin's count):
    ///  1. Step entry (`+StepLifecycle`, beside `seedTagCounters`) — a replayed transcript
    ///     already carries the turns the detector counts, and the fresh state starts empty.
    ///  2. The planning boundary (`+PlanningPhase`, `.crossBoundary`) — the slice keeps the
    ///     prefix before the brief, which may hold qualifying turns; the reset just cleared them.
    ///  3. A poisoned-tail repair (`+StepLifecycle`, `repairConversationIfNeeded` returned true)
    ///     — the removed assistant turn carries `toolCalls != nil`, which almost never
    ///     qualifies, but `toolCalls == []` would, so re-derive rather than argue.
    ///
    /// The single APPEND site (`appendAssistantTurn`, +Streaming) pushes instead of reseeding.
    /// Internal, not private (CLAUDE.md Swift Style #13): called from `+StepLifecycle`,
    /// `+PlanningPhase` and `+TestHelpers`.
    func reseedMessageLoopRing(stepKey: TaskStepKey, from wire: [ChatMessage]) {
        executionStates[stepKey]?.recentNoToolAssistantContents =
            ConversationRepairService.recentNoToolAssistantContents(in: wire)
    }

    // MARK: - Context-ceiling truncation guard

    /// Remaining-token margin below which a `length`-cut no-tool turn triggers compaction instead
    /// of appending `NoToolTurnNudges.outputTruncated` into an HTTP 400 overflow.
    static let truncationCeilingCompactionMarginTokens = 4_096

    /// Arms a compaction epoch and suppresses the `outputTruncated` nudge when a `length`-cut
    /// turn has reached the context window ceiling and automatic compaction can run.
    private func armCeilingCompactionIfNeeded(
        stepKey: TaskStepKey,
        result: StreamingResult,
        wireIsMidPlanning: Bool,
        conversationMessages: [ChatMessage]
    ) -> Bool {
        guard delegate?.autoCompactEnabled ?? false,
              !wireIsMidPlanning,
              executionStates[stepKey]?.autoCompactExhausted == false,
              CompactionPolicy.plan(for: conversationMessages, retainTail: false) != nil,
              isNearContextCeiling(stepKey: stepKey, result: result)
        else { return false }
        executionStates[stepKey]?.consecutiveTruncatedTurns = 0
        if executionStates[stepKey]?.compactRequested == nil {
            executionStates[stepKey]?.compactRequested = .budgetExceeded
        }
        return true
    }

    /// True when server-measured `promptTokens + outputTokens` leaves no more than
    /// `min(truncationCeilingCompactionMarginTokens, window / 4)` tokens in the known window.
    func isNearContextCeiling(stepKey: TaskStepKey, result: StreamingResult) -> Bool {
        guard let fill = executionStates[stepKey]?.lastContextFill,
              let window = fill.window, window > 0
        else { return false }
        let promptTokens = result.serverPrefill?.promptTokens
            ?? result.tokenUsage?.inputTokens
            ?? executionStates[stepKey]?.lastServerPromptTokens
            ?? (fill.isEstimate ? nil : fill.promptTokens)
        guard let promptTokens, promptTokens > 0 else { return false }
        let outputTokens = max(0, result.tokenUsage?.outputTokens ?? 0)
        let margin = min(Self.truncationCeilingCompactionMarginTokens, window / 4)
        return window - (promptTokens + outputTokens) <= margin
    }
}
