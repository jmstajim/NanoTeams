import Foundation

/// Stateless executor for tool calls within a single meeting turn.
/// Handles the LLM → tools → LLM loop for meeting participants.
enum MeetingToolExecutor {

    /// The context for ONE speaker's turn: the meeting's base context (its `stepID` is the
    /// initiator's step, where the runtime state and the build-gate caption belong) with
    /// `roleID` rewritten to the speaker's DEFINITION id, so `tool_calls.jsonl` and the
    /// network log attribute the call to whoever made it. Until 2026-09-11
    /// every speaker's call carried the initiator's id — a Diff Reviewer building during a
    /// verifier-convened vote was logged as the verifier building, `queuedMS` included.
    /// Falls back to `speaker.baseID` for a fixture with no team.
    nonisolated static func turnContext(
        base: ToolExecutionContext, speaker: Role, team: Team?
    ) -> ToolExecutionContext {
        var context = base
        context.roleID = team?.findRole(byIdentifier: speaker.baseID)?.id ?? speaker.baseID
        return context
    }

    /// Receives the in-flight batch task each time a turn dispatches tool calls
    /// to the cooperative pool. The orchestrator stores the handle so a paused
    /// run can cancel it; passing `nil` signals "no batch in flight, clear any
    /// stored handle."
    typealias BatchCancellationRegistrar = @MainActor (Task<[ToolExecutionResult], Never>?) -> Void

    /// Maximum consecutive transient retries for a single meeting LLM stream call.
    static let maxTransientRetries = 2

    /// Wraps `MeetingStreamingService.streamParticipantResponse` in a bounded transient
    /// retry loop (up to `maxRetries` retries on retryable, non-cancellation errors).
    static func streamParticipantResponseWithRetry(
        messages: [ChatMessage],
        client: any LLMClient,
        config: LLMConfig,
        tools: [ToolSchema],
        logger: NetworkLogger? = nil,
        stepID: String? = nil,
        maxRetries: Int = maxTransientRetries,
        retryDelaySeconds: UInt64 = 1
    ) async throws -> TeamMeetingService.MeetingStreamResult {
        var attempt = 0
        while true {
            do {
                return try await MeetingStreamingService.streamParticipantResponse(
                    messages: messages,
                    client: client,
                    config: config,
                    tools: tools,
                    logger: logger,
                    stepID: stepID
                )
            } catch {
                guard attempt < maxRetries,
                      !Task.isCancelled,
                      !CancellationClassifier.isCancellation(error),
                      LLMRetryPolicy.isRetryable(error) else {
                    throw error
                }
                attempt += 1
                let delay = LLMRetryPolicy.delaySeconds(
                    after: error,
                    attempt: attempt,
                    default: retryDelaySeconds)
                if delay > 0 {
                    try await Task.sleep(for: .seconds(delay))
                }
            }
        }
    }

    /// Executes tool calls for a single meeting turn. If the LLM returns tool calls,
    /// executes them and re-calls the LLM with results, up to maxToolIterationsPerTurn.
    ///
    /// `conversationSoFar` is the FULL stateless render of the conversation the
    /// initial stream was grounded on (system prompt + artifact context + chat
    /// history + the meeting turn). Follow-up calls CONTINUE that stack —
    /// appending the assistant tool-call turn + tool results each iteration —
    /// so the model keeps the exact system prompt and grounding it spoke from.
    /// The pre-fix rebuild via `buildMeetingMessages` swapped in a different
    /// system prompt mid-turn and dropped the artifact grounding, letting a
    /// small model contradict its own pre-tool statement.
    static func executeTurnToolLoop(
        initialResult: TeamMeetingService.MeetingStreamResult,
        conversationSoFar: [ChatMessage],
        meetingContext: TeamMeetingService.MeetingContext,
        client: any LLMClient,
        config: LLMConfig,
        tools: [ToolSchema],
        runtime: ToolRuntime,
        toolContext: ToolExecutionContext,
        stepID: String? = nil,
        networkLogger: NetworkLogger? = nil,
        cancellationRegistrar: BatchCancellationRegistrar? = nil,
        /// Records each follow-up request against the meeting turn's prompt-prefix chain.
        ///
        /// A closure rather than the ledger itself: this is a stateless enum with no owner and no
        /// notion of which chain it belongs to, and the caller has both. Binding the chain id at
        /// the call site is also what guarantees the initial stream and its follow-ups land on the
        /// SAME chain — recomputing the id in two frames is how a key comes to disagree with
        /// itself (CLAUDE.md Грабли 2026-07-26).
        recordPrefixChain: (([ChatMessage]) async -> Void)? = nil,
        transientRetryDelaySeconds: UInt64 = 1
    ) async throws -> (
        content: String, thinking: String,
        /// How the LAST stream of the turn ended — the one whose `content` is returned.
        ending: ModelReplyEnding,
        toolSummaries: [MeetingToolSummary],
        conclusion: TeamMeetingService.MeetingConclusion?
    ) {
        var currentResult = initialResult
        var conversation = conversationSoFar
        var allThinking = initialResult.thinking
        var collectedToolSummaries: [MeetingToolSummary] = []
        var iteration = 0
        let allowedToolNames = Set(tools.map(\.name))

        while !currentResult.resolvedToolCalls.isEmpty
            && iteration < meetingContext.limits.maxMeetingToolIterationsPerTurn
        {
            if Task.isCancelled { throw CancellationError() }
            let partitioned = partitionMeetingCalls(
                currentResult.resolvedToolCalls, allowedToolNames: allowedToolNames)
            if partitioned.validCalls.isEmpty && partitioned.rejectedResults.isEmpty { break }
            iteration += 1
            let freshResults = await executeMeetingBatch(
                runtime: runtime, toolContext: toolContext,
                validCalls: partitioned.validCalls,
                rejectedResults: partitioned.rejectedResults,
                cancellationRegistrar: cancellationRegistrar)
            let toolResults = freshResults + partitioned.rejectedResults.map(\.result)
            collectedToolSummaries.append(contentsOf: toolSummaries(from: toolResults))
            if let conclusion = firstConclusion(in: freshResults) {
                return (currentResult.content, allThinking, currentResult.ending, collectedToolSummaries, conclusion)
            }
            appendMeetingTurnToConversation(
                result: currentResult, allCalls: partitioned.validCalls + partitioned.rejectedCalls,
                toolResults: toolResults, into: &conversation)
            await recordPrefixChain?(conversation)
            currentResult = try await streamParticipantResponseWithRetry(
                messages: conversation, client: client, config: config, tools: tools,
                logger: networkLogger, stepID: stepID, retryDelaySeconds: transientRetryDelaySeconds)
            if !currentResult.thinking.isEmpty {
                allThinking += (allThinking.isEmpty ? "" : "\n") + currentResult.thinking
            }
        }
        return (currentResult.content, allThinking, currentResult.ending, collectedToolSummaries, nil)
    }

    private struct PartitionedMeetingCalls {
        var validCalls: [StepToolCall] = []
        var rejectedCalls: [StepToolCall] = []
        var rejectedResults: [(result: ToolExecutionResult, reason: String)] = []
    }

    private static func partitionMeetingCalls(
        _ calls: [StepToolCall], allowedToolNames: Set<String>
    ) -> PartitionedMeetingCalls {
        var partitioned = PartitionedMeetingCalls()
        for call in calls {
            let canonical = ToolRegistry.resolveToolName(call.name)
            if allowedToolNames.contains(canonical) {
                partitioned.validCalls.append(call)
            } else {
                let reason = LLMExecutionService.nameShapedReason(canonical: canonical)
                partitioned.rejectedCalls.append(call)
                partitioned.rejectedResults.append((
                    LLMExecutionService.makeUnavailableToolResult(
                        call: call, canonicalName: canonical, scope: "in this meeting", reason: reason),
                    reason == .unknownToolName
                        ? "unknown tool name in this meeting"
                        : "tool not authorized in this meeting"))
            }
        }
        return partitioned
    }

    private static func executeMeetingBatch(
        runtime: ToolRuntime,
        toolContext: ToolExecutionContext,
        validCalls: [StepToolCall],
        rejectedResults: [(result: ToolExecutionResult, reason: String)],
        cancellationRegistrar: BatchCancellationRegistrar?
    ) async -> [ToolExecutionResult] {
        let batchTask = Task.detached(priority: .userInitiated) {
            [runtime, toolContext, validCalls, rejectedResults] in
            for (rejected, reason) in rejectedResults {
                runtime.logNonExecutedCall(
                    taskID: toolContext.taskID, runID: toolContext.runID, roleID: toolContext.roleID,
                    toolName: rejected.toolName, argumentsJSON: rejected.argumentsJSON,
                    resultJSON: rejected.outputJSON, errorMessage: reason)
            }
            return await runtime.executeAll(context: toolContext, toolCalls: validCalls)
        }
        cancellationRegistrar?(batchTask)
        let freshResults = await batchTask.value
        cancellationRegistrar?(nil)
        return freshResults
    }

    private static func toolSummaries(from results: [ToolExecutionResult]) -> [MeetingToolSummary] {
        results.map { result in
            MeetingToolSummary(
                toolName: result.toolName,
                arguments: String(result.argumentsJSON.prefix(500)),
                result: String(result.outputJSON.prefix(1000)),
                isError: result.isError)
        }
    }

    private static func firstConclusion(
        in results: [ToolExecutionResult]
    ) -> TeamMeetingService.MeetingConclusion? {
        for result in results {
            if case .concludeMeeting(let decision, let rationale, let nextSteps)? = result.signal {
                return .init(decision: decision, rationale: rationale, nextSteps: nextSteps)
            }
        }
        return nil
    }

    private static func appendMeetingTurnToConversation(
        result: TeamMeetingService.MeetingStreamResult,
        allCalls: [StepToolCall],
        toolResults: [ToolExecutionResult],
        into conversation: inout [ChatMessage]
    ) {
        conversation.append(ChatMessage(
            role: .assistant,
            content: result.content.isEmpty ? nil : result.content,
            toolCalls: allCalls.map { call in
                ChatToolCall(
                    id: call.providerID ?? call.id.uuidString,
                    name: call.name,
                    argumentsJSON: call.argumentsJSON)
            }))
        for (call, toolResult) in zip(allCalls, toolResults) {
            let wireContent = WireToolOutputGuard.clampIfNeeded(
                toolName: toolResult.toolName, outputJSON: toolResult.outputJSON)
            conversation.append(ChatMessage(
                role: .tool, content: wireContent,
                toolCallID: toolResult.providerID ?? call.providerID ?? call.id.uuidString))
        }
    }
}
