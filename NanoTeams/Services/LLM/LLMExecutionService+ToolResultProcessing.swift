import Foundation

/// Extension for orchestrating tool result processing: iterates results, dispatches to
/// collaboration or regular handlers (in +ToolResultDispatching), and records learning events.
extension LLMExecutionService {

    // MARK: - Skip predicate for async-finalized signals

    /// Returns `false` when the result's signal indicates an interim placeholder
    /// envelope that will be rewritten asynchronously by a dedicated finalizer
    /// (`appendExploratorySearchResult`, `appendVisionResult`). In that case the
    /// finalizer records the FINAL envelope into the tracker itself — recording
    /// the placeholder here would poison the loop detector's next-iteration
    /// `recentCalls` snapshot.
    ///
    /// All other signals (and `nil` for plain results) are recorded synchronously
    /// in the pre-record loop, since their `outputJSON` is final at this point.
    nonisolated static func shouldRecordInTrackerPreFinalize(signal: ToolSignal?) -> Bool {
        switch signal {
        case .exploratorySearch, .visionAnalysis, .computerUse:
            return false
        default:
            return true
        }
    }

    /// Single source of truth for "this signal is handled by the deferred
    /// `appendCollaborationResult` path" (its real envelope/side-effects run there,
    /// not in `processRegularToolResult`). Adding a collaboration/delegation/manager
    /// signal to `ToolSignal` WITHOUT adding it here silently routes it to the
    /// regular path — for `wait_for_events` that meant `parkForEventsRequested` was
    /// never set and the manager looped forever. Keep in sync with the `switch` in
    /// `appendCollaborationResult`.
    nonisolated static func isCollaborationDeferredSignal(_ signal: ToolSignal?) -> Bool {
        switch signal {
        case .teammateConsultation, .teamMeeting, .changeRequest, .delegateToTeam,
             .cancelDelegation, .resumeDelegation, .forwardToTeam,
             .listTasks, .taskStatus, .createManagedTask, .controlTask, .manageRole,
             .answerTaskQuestion, .messageTask, .scheduleTask, .setWorkFolderContext,
             .waitForEvents:
            return true
        default:
            return false
        }
    }

    /// True for the Autovisor management signals. Unlike the rich-UI
    /// collaboration tools (delegation / consultation / meeting), these have NO
    /// separate UI surface — the tool-call card is the only place their result
    /// appears. So `appendCollaborationResult` reflects their real deferred
    /// response (success OR failure) onto the persisted `StepToolCall`, instead of
    /// leaving the synchronous `{"status":"pending"}` placeholder the handler
    /// emitted. Adding a manager signal WITHOUT listing it here leaves its card
    /// stuck on "pending" for the human supervising the manager.
    ///
    /// Invariant every listed handler MUST uphold: return a well-formed
    /// `makeSuccessEnvelope` / `makeErrorEnvelope` (always carries an `ok` field).
    /// A raw / non-envelope string parses as `EnvelopeStatus.indeterminate`, and
    /// `reflectEnvelope`'s `cardIsError = (envelopeStatus(env) == .failure)` would
    /// then render a broken result falsely green — so a non-envelope manager
    /// handler must never be added.
    nonisolated static func isAutovisorSignal(_ signal: ToolSignal?) -> Bool {
        AutovisorCommand(signal: signal) != nil
    }

    // MARK: - Tool Result Processing

    /// Result of processing all tool execution results for a single iteration.
    nonisolated struct ToolResultsOutcome {
        var shouldStopForSupervisor: Bool = false
        var supervisorQuestion: String?
        /// EVERY `ask_supervisor` call in the batch, in emit order — not just the first.
        ///
        /// The questions are merged into one `supervisorQuestion`, and one answer resolves all of
        /// them, but each call appended its own `{"status":"pending"}` tool result. Recording a
        /// single provider id meant the answer replaced one of them and left the rest pending on
        /// the wire for the remainder of the step, resent every iteration — a value reporting
        /// INTENT while the model waits for something that already arrived, which invites it to
        /// re-ask a question the merged answer already covered.
        var supervisorToolCallProviderIDs: [String] = []
        /// Every question of the batch as STRUCTURE, accumulated only when at least one
        /// `ask_supervisor_form` call arrived.
        ///
        /// Empty for a batch of plain asks, and that is the point: chat-mode teams route every
        /// assistant turn through `ask_supervisor`, so the common path must stay exactly what
        /// it was. When a form IS present, plain asks in the same batch join it as free-text
        /// entries rather than being stranded in the merged headline — otherwise the human
        /// would see a form card while one of the questions lived only in the text above it.
        var supervisorInquiryQuestions: [SupervisorInquiryQuestion] = []
        /// Whether a form call arrived. Distinct from `supervisorInquiryQuestions.isEmpty`,
        /// which a batch of plain asks alongside a form would also make false.
        var hasSupervisorForm: Bool = false

        /// The structured questionnaire this batch parks on, or `nil` when it parked on plain
        /// text alone. The headline is the merged `supervisorQuestion`, so both halves of the
        /// park describe the same thing.
        var supervisorInquiry: SupervisorInquiry? {
            guard hasSupervisorForm, let headline = supervisorQuestion,
                  !supervisorInquiryQuestions.isEmpty
            else { return nil }
            return SupervisorInquiry(headline: headline, questions: supervisorInquiryQuestions)
        }
        /// The batch with every DEFERRED signal's placeholder replaced by what it actually
        /// resolved to.
        ///
        /// Deferred handlers return `{"status":"pending"}` with `isError: false` synchronously and
        /// finish minutes later, so the array the caller holds describes intent, not outcome.
        /// `ToolTurnProductivity.classify` reads exactly that flag and is the sole writer that
        /// resets the no-tool ceiling — so an all-failed Autovisor turn used to count as
        /// productive. The merge belongs here, next to the finalizers that know the outcomes,
        /// rather than being re-derived by the caller.
        var effectiveResults: [ToolExecutionResult] = []
    }

    /// Processes all tool results: updates persisted state, handles teammate/meeting/scratchpad,
    /// records learning insights, and injects guidance messages.
    func processToolResults(
        resolvedToolCalls: [StepToolCall],
        results: [ToolExecutionResult],
        stepID: String,
        roleForMessage: Role,
        task: NTMSTask,
        runIndex: Int,
        stepIndex: Int,
        assistantContent _: String,
        client: any LLMClient,
        config: LLMConfig,
        tracker: ToolCallTracker,
        memoryStore: MemoryTagStore,
        wireIsMidPlanning: Bool,
        allowedToolNames: Set<String>,
        /// The step's MCP schemas. `ToolHandlerRegistry` has never heard of them, so without
        /// them a failed MCP call is the one failure whose note cannot name what the tool
        /// requires. Default empty: every caller that ships no MCP ships none.
        dynamicSchemas: [ToolSchema] = [],
        conversationMessages: inout [ChatMessage],
        networkLogger: NetworkLogger? = nil
    ) async -> ToolResultsOutcome {
        var outcome = ToolResultsOutcome()
        var effectiveResults = results

        // Update tool calls with their results.
        // Vision signals write an interim "analyzing" placeholder here;
        // appendVisionResult() will overwrite with the final result.
        for (call, result) in zip(resolvedToolCalls, results) {
            await updateToolCallResult(stepID: stepID, taskID: task.id, toolCallID: call.id, result: result)
        }

        // Record tool calls in the tracker (loop-detector input).
        //
        // `.exploratorySearch` and `.visionAnalysis` results carry an interim
        // `{"status":"exploring"}` / `{"status":"analyzing"}` placeholder
        // at this point — their envelopes get rewritten asynchronously by
        // `appendExploratorySearchResult` / `appendVisionResult`. We skip them
        // here (via `shouldRecordInTrackerPreFinalize`) and let those finalizers
        // record the real envelope; otherwise the `recentCalls` snapshot the
        // loop detector reads next iteration would see the placeholder
        // instead of the real result.
        for (call, result) in zip(resolvedToolCalls, results) {
            guard Self.shouldRecordInTrackerPreFinalize(signal: result.signal) else { continue }
            tracker.record(
                toolName: call.name,
                argumentsJSON: call.argumentsJSON,
                resultJSON: result.outputJSON,
                isError: result.isError
            )
        }

        for (idx, executed) in results.enumerated() {
            // The parser's repair note rides the result into whichever branch builds this
            // call's tool turn — each one splices it (`ToolExecutionResult.argumentRepairNote`).
            var result = executed
            result.argumentRepairNote = resolvedToolCalls[idx].argumentRepairNote
            // Collaboration / delegation / manager signals run their real
            // side-effects in the deferred handler. Gated by the single-source
            // predicate so a new signal can't silently fall through to the
            // regular path (see `isCollaborationDeferredSignal`).
            if Self.isCollaborationDeferredSignal(result.signal) {
                // Each handler is awaited in turn and can suspend for seconds, and the step can
                // be stopped meanwhile — Pause cancels its task, a folder transition cancels every
                // step's task at its first line. The gate is the step's OWN task, an identity:
                // `isExecutionLive` reads `executionStates[TaskStepKey]`, and a `TaskStepKey`
                // collides across folders (ids are per folder, template role ids deterministic),
                // so after a transition it can answer for the next folder's step. A call the
                // stopped step never reached is answered "not run" in the model's turn — keeping
                // every call paired with one result — and nowhere else.
                guard !Task.isCancelled else {
                    effectiveResults[idx].isError = true
                    conversationMessages.append(ChatMessage(
                        role: .tool,
                        content: buildCollaborationErrorResult(
                            toolName: result.toolName, message: DeferredCallReplies.notRun),
                        toolCallID: result.providerID))
                    continue
                }
                effectiveResults[idx].isError = await appendCollaborationResult(
                    result: result,
                    toolCallID: resolvedToolCalls[idx].id,
                    roleForMessage: roleForMessage,
                    stepID: stepID,
                    task: task,
                    runIndex: runIndex,
                    stepIndex: stepIndex,
                    client: client,
                    config: config,
                    networkLogger: networkLogger,
                    conversationMessages: &conversationMessages
                )
                continue
            }
            switch result.signal {
            case .visionAnalysis:
                let toolCallID = resolvedToolCalls[idx].id
                effectiveResults[idx].isError = await appendVisionResult(
                    result: result,
                    toolCallID: toolCallID,
                    stepID: stepID,
                    taskID: task.id,
                    allowedToolNames: allowedToolNames,
                    client: client,
                    config: config,
                    networkLogger: networkLogger,
                    conversationMessages: &conversationMessages,
                    tracker: tracker
                )
            case .exploratorySearch:
                let toolCallID = resolvedToolCalls[idx].id
                effectiveResults[idx].isError = await appendExploratorySearchResult(
                    result: result,
                    toolCallID: toolCallID,
                    stepID: stepID,
                    taskID: task.id,
                    conversationMessages: &conversationMessages,
                    tracker: tracker
                )
            case .computerUse:
                let toolCallID = resolvedToolCalls[idx].id
                effectiveResults[idx].isError = await appendComputerUseResult(
                    result: result,
                    toolCallID: toolCallID,
                    stepID: stepID,
                    taskID: task.id,
                    allowedToolNames: allowedToolNames,
                    client: client,
                    config: config,
                    networkLogger: networkLogger,
                    conversationMessages: &conversationMessages,
                    tracker: tracker
                )
            case .teamCreation:
                // create_team is invoked exclusively by TeamGenerationService, not via
                // the runtime. Filtered out of role schemas via `availableToRoles=false`,
                // so reaching this branch means a misconfigured role attempted to call
                // it — process as a regular result and let the model see the success
                // envelope, but do NOT install the team (that path belongs to
                // `runTeamGeneration`).
                await processRegularToolResult(
                    result: result,
                    argumentRepairNote: resolvedToolCalls[idx].argumentRepairNote,
                    stepID: stepID,
                    taskID: task.id,
                    memoryStore: memoryStore,
                    wireIsMidPlanning: wireIsMidPlanning,
                    allowedToolNames: allowedToolNames,
                    dynamicSchemas: dynamicSchemas,
                    conversationMessages: &conversationMessages,
                    outcome: &outcome
                )
            default:
                await processRegularToolResult(
                    result: result,
                    argumentRepairNote: resolvedToolCalls[idx].argumentRepairNote,
                    stepID: stepID,
                    taskID: task.id,
                    memoryStore: memoryStore,
                    wireIsMidPlanning: wireIsMidPlanning,
                    allowedToolNames: allowedToolNames,
                    dynamicSchemas: dynamicSchemas,
                    conversationMessages: &conversationMessages,
                    outcome: &outcome
                )
            }
        }

        outcome.effectiveResults = effectiveResults
        return outcome
    }

    /// Concludes calls a terminal stopped before they ran: each gets the unified `CANCELLED`
    /// envelope with `DeferredCallReplies.notRun` on its step record and a `tool` turn answering
    /// its id on the wire. Not logged to `tool_calls.jsonl` — a cancellation never is
    /// (`ToolRuntime.executeAll`, the gate seam) — so the row count and the calls that ran agree.
    ///
    /// The one caller is the `ask_supervisor`-only turn that reaches `maxNonProductiveTurns`
    /// (`runOneLLMToolIteration`, step 5): its terminal — the chat role's auto-finish, the
    /// manager's park, or the escalation — is taken ABOVE execution, so the turn's asks never
    /// run. Left with no result they read as owed: `hasActiveSupervisorInput` walks to the
    /// trailing ask and finds no answer after it, so a `.done` chat step kept a pending question
    /// in `conversation_log.md` and the inbox, and `headless_result.json` counted a call that
    /// never ran (Splash runs native1 and native3, 2026-11-30). With an error result the ask is a
    /// refused one (`StepToolCall.isRefusedAsk`), which asked nobody anything.
    func recordCallsNotRun(
        _ calls: [StepToolCall],
        stepID: String,
        taskID: Int,
        conversationMessages: inout [ChatMessage]
    ) async {
        for call in calls {
            let result = ToolExecutionResult.synthetic(
                for: call,
                outputJSON: makeErrorEnvelope(code: .cancelled, message: DeferredCallReplies.notRun),
                isError: true)
            conversationMessages.append(
                ChatMessage(role: .tool, content: result.outputJSON, toolCallID: result.providerID))
            await updateToolCallResult(stepID: stepID, taskID: taskID, toolCallID: call.id, result: result)
            await appendLLMMessage(
                stepID: stepID, taskID: taskID, role: .tool,
                content: TaskMutationService.toolResultComposite(
                    toolName: result.toolName, argumentsJSON: result.argumentsJSON,
                    resultJSON: result.outputJSON))
        }
    }

}

/// What a step's deferred tool calls are answered when they do not finish: the dispatcher's
/// answer for a call its stopped step never reached, and a deferred action's answer when the
/// work folder changed under it. Model-facing — each reaches the step's conversation as the
/// call's tool result, inside the collaboration error envelope.
nonisolated enum DeferredCallReplies {
    /// runtime-prompt
    ///
    /// A deferred call its stopped step never reached: Pause, or a folder transition, stopped the
    /// step while an earlier call of the same batch ran.
    static let notRun = "Not run: the step was stopped before this call was reached."

    /// runtime-prompt
    ///
    /// A `request_changes` whose step was stopped — Pause, Stop, the run-timeout watchdog — while
    /// the team voted on it: the vote decided nothing and is closed `.failed`, which does not
    /// count against the run's limit (F6 C5, review R1). The requester reads it after a resume.
    static let voteInterrupted =
        "Interrupted: the step was stopped while the team voted on this change request, so nothing was decided or changed, and the request does not count against the run's limit. Ask again if the change is still needed."

    /// runtime-prompt
    ///
    /// A deferred action a folder transition overtook — an Autovisor action, or the delegation
    /// handler's wait for its child: the folder it ran in is no longer the one open, so it did
    /// nothing further — there or in the folder now open.
    static let folderChanged =
        "The work folder changed while this action was running, so it stopped: nothing further was done in either folder."
}
