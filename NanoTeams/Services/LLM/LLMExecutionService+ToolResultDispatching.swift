import Foundation

/// Extension for dispatching individual tool results: collaboration signal routing
/// (teammate consultations, meetings, change requests) and regular tool result handling
/// (scratchpad, artifacts, supervisor questions, error guidance).
extension LLMExecutionService {

    // MARK: - Collaboration Signal Dispatch

    /// Handles a collaboration tool result (ask_teammate, request_team_meeting, request_changes,
    /// delegate_to_team, cancel/resume/forward delegation, Autovisor management tools).
    ///
    /// Every signal resolves to a single `{"ok":…}` envelope, via one of two
    /// handler shapes: attribution handlers (consultation / meeting / change
    /// request) return a `CollaborationReply` (prose + outcome) that
    /// `reflectAttribution` wraps into the envelope; delegation / Autovisor
    /// handlers already return the envelope `String` directly (`reflectEnvelope`).
    /// We then reflect the real result onto the persisted `StepToolCall` card
    /// (written as a `pending` placeholder by `processToolResults`) so it stops lying:
    ///   • Attribution-bearing tools (consultation / meeting / change request)
    ///     reflect ALWAYS — green with the answer on success, red `{"ok":false}`
    ///     on failure. The answer ALSO renders as a role-attributed feed bubble,
    ///     but that bubble can be missed (or dropped when empty), so the card
    ///     must be a self-contained record.
    ///   • Delegation reflects ALWAYS. It used to reflect only on FAILURE, on the
    ///     grounds that success "renders in the stacked graph delegation layers" —
    ///     false at exactly the moment it matters: every terminal arm calls
    ///     `clearDelegationFields` BEFORE returning its envelope, and
    ///     `GraphPanelView.resolveDelegationLayers()` gates on
    ///     `activeDelegationChildID != nil`, so those layers disappear the instant the
    ///     delegation resolves. The real envelope then survived only as a `.tool`
    ///     message, which `ActivityFeedBuilder` filters out — while that same builder
    ///     deliberately suppresses the child's own supervisor brief BECAUSE this card is
    ///     supposed to stand in for it. Net: a finished delegation left no durable
    ///     human-visible record, and the one card claiming to be that record still read
    ///     `"status":"pending"`, green, forever.
    ///   • Autovisor reflects ALWAYS (the manager's feed is its only surface).
    /// The LLM tool message is the same single envelope (no double-wrapping).
    ///
    /// Returns the RESOLVED `isError`. The synchronous placeholder every deferred handler
    /// emits is green, so a caller that keeps the placeholder's flag believes a turn whose
    /// every call failed was productive — which re-arms `maxNonProductiveTurns`, the only
    /// shape-independent unbounded-loop guard the Autovisor has.
    ///
    /// Durability: the card reflect, the persisted tool message, and the
    /// attribution bubble are committed in ONE atomic `mutateTask`
    /// (`commitCollaborationOutcome`) gated by a single write barrier, so a teardown can't leave
    /// the answer half-written. `toolCallID` is the persisted row id (NOT `result.providerID`,
    /// the OpenAI tool_call_id).
    ///
    /// The barrier is the step's registration AND the folder lifecycle read here, before the
    /// handler runs: this is entered synchronously from `processToolResults`, past its
    /// cancellation gate, so the step is live and the lifecycle is the one it runs in. A handler
    /// that was running when a folder transition began commits nothing — the registration alone
    /// would let the next folder's step of the same task and role id answer for it.
    func appendCollaborationResult(
        result: ToolExecutionResult,
        toolCallID: UUID,
        roleForMessage: Role,
        stepID: String,
        task: NTMSTask,
        runIndex: Int,
        stepIndex: Int,
        client: any LLMClient,
        config: LLMConfig,
        networkLogger: NetworkLogger?,
        conversationMessages: inout [ChatMessage]
    ) async -> Bool {
        let lifecycle = delegate?.currentFolderLifecycle
        let started = ContinuousClock.now
        var outcome = await dispatchCollaborationSignal(
            result: result,
            roleForMessage: roleForMessage,
            stepID: stepID,
            task: task,
            runIndex: runIndex,
            stepIndex: stepIndex,
            client: client,
            config: config,
            networkLogger: networkLogger,
            lifecycle: lifecycle
        )
        outcome.llmEnvelope = Self.appendingRepairNote(
            result.argumentRepairNote,
            to: carryingWarnings(from: result.outputJSON, into: outcome.llmEnvelope))
        let wireEnvelope = WireToolOutputGuard.clampIfNeeded(
            toolName: result.toolName, outputJSON: outcome.llmEnvelope)

        conversationMessages.append(ChatMessage(
            role: .tool, content: wireEnvelope, toolCallID: result.providerID
        ))
        await commitCollaborationOutcome(
            stepID: stepID,
            taskID: task.id,
            lifecycle: lifecycle,
            toolCallID: toolCallID,
            toolName: result.toolName,
            argumentsJSON: result.argumentsJSON,
            llmEnvelope: outcome.llmEnvelope,
            cardJSON: outcome.cardJSON,
            cardIsError: outcome.cardIsError,
            attributionRole: outcome.attributionRole,
            attributionContext: outcome.attributionContext,
            bubbleText: outcome.bubbleText
        )
        if ToolRuntime.isDeferredFinalizedSignal(result.signal) {
            let resolvedRunID = task.runs.indices.contains(runIndex)
                ? task.runs[runIndex].id : (task.runs.last?.id ?? 0)
            logResolvedDeferredToolCall(
                stepID: stepID,
                taskID: task.id,
                runID: resolvedRunID,
                toolName: result.toolName,
                argumentsJSON: result.argumentsJSON,
                resultJSON: outcome.llmEnvelope,
                isError: outcome.cardIsError,
                durationMS: (ContinuousClock.now - started).milliseconds
            )
        }
        return outcome.cardIsError
    }

    private struct CollaborationDispatchOutcome {
        var llmEnvelope = ""
        var cardJSON: String?
        var cardIsError = false
        var attributionRole: Role?
        var attributionContext: MessageSourceContext?
        var bubbleText: String?

        static func attribution(
            _ reply: CollaborationReply,
            toolName: String,
            role: Role,
            context: MessageSourceContext,
            buildSuccess: (String, String) -> String,
            buildFailure: (String, String) -> String
        ) -> CollaborationDispatchOutcome {
            let envelope = reply.succeeded
                ? buildSuccess(toolName, reply.text)
                : buildFailure(toolName, reply.text)
            return CollaborationDispatchOutcome(
                llmEnvelope: envelope,
                cardJSON: envelope,
                cardIsError: !reply.succeeded,
                attributionRole: role,
                attributionContext: context,
                bubbleText: reply.text
            )
        }

        static func envelope(_ text: String, isError: Bool) -> CollaborationDispatchOutcome {
            CollaborationDispatchOutcome(llmEnvelope: text, cardJSON: text, cardIsError: isError)
        }
    }

    private func dispatchCollaborationSignal(
        result: ToolExecutionResult,
        roleForMessage: Role,
        stepID: String,
        task: NTMSTask,
        runIndex: Int,
        stepIndex: Int,
        client: any LLMClient,
        config: LLMConfig,
        networkLogger: NetworkLogger?,
        lifecycle: WorkFolderLifecycle?
    ) async -> CollaborationDispatchOutcome {
        if let attributed = await dispatchAttributedCollaborationSignal(
            result: result, roleForMessage: roleForMessage, stepID: stepID,
            task: task, runIndex: runIndex, stepIndex: stepIndex,
            client: client, config: config, networkLogger: networkLogger) {
            return attributed
        }
        let envelope = await dispatchEnvelopeCollaborationSignal(
            result: result, roleForMessage: roleForMessage, stepID: stepID,
            task: task, runIndex: runIndex, stepIndex: stepIndex,
            client: client, config: config, networkLogger: networkLogger,
            lifecycle: lifecycle)
        return .envelope(envelope, isError: envelopeStatus(envelope) == .failure)
    }

    private func dispatchAttributedCollaborationSignal(
        result: ToolExecutionResult,
        roleForMessage: Role,
        stepID: String,
        task: NTMSTask,
        runIndex: Int,
        stepIndex: Int,
        client: any LLMClient,
        config: LLMConfig,
        networkLogger: NetworkLogger?
    ) async -> CollaborationDispatchOutcome? {
        switch result.signal {
        case .teammateConsultation(let id, let question, let context):
            let reply = await handleTeammateConsultation(
                stepID: stepID, consultedRoleID: id, question: question, context: context,
                requestingRole: roleForMessage, task: task, runIndex: runIndex, stepIndex: stepIndex,
                client: client, config: config, networkLogger: networkLogger)
            return .attribution(
                reply, toolName: result.toolName,
                role: Role.builtInRole(for: id) ?? .custom(id: id), context: .consultation,
                buildSuccess: buildCollaborationToolResult, buildFailure: buildCollaborationErrorResult)
        case .teamMeeting(let topic, let participants, let context):
            let reply = await handleTeamMeeting(
                stepID: stepID, topic: topic, participantIDs: participants, context: context,
                initiatingRole: roleForMessage, initiatorSeat: .speaks, task: task,
                runIndex: runIndex, stepIndex: stepIndex,
                client: client, config: config, networkLogger: networkLogger)
            let chair = effectiveCoordinator(
                team: resolveTeam(task: task), initiator: roleForMessage,
                requesterRoleID: stepID, seat: .speaks, targetRoleID: nil)
            guard case .chair(let chairRole) = chair else {
                return CollaborationDispatchOutcome()
            }
            return .attribution(
                reply, toolName: result.toolName, role: chairRole, context: .meeting,
                buildSuccess: buildCollaborationToolResult, buildFailure: buildCollaborationErrorResult)
        case .changeRequest(let targetRoleID, let changes, let reasoning):
            let reply = await handleChangeRequest(
                stepID: stepID, targetRoleID: targetRoleID, changes: changes, reasoning: reasoning,
                requestingRole: roleForMessage, task: task, runIndex: runIndex, stepIndex: stepIndex,
                client: client, config: config, networkLogger: networkLogger)
            return .attribution(
                reply, toolName: result.toolName, role: roleForMessage, context: .changeRequest,
                buildSuccess: buildCollaborationToolResult, buildFailure: buildCollaborationErrorResult)
        default:
            return nil
        }
    }

    private func dispatchEnvelopeCollaborationSignal(
        result: ToolExecutionResult,
        roleForMessage: Role,
        stepID: String,
        task: NTMSTask,
        runIndex: Int,
        stepIndex: Int,
        client: any LLMClient,
        config: LLMConfig,
        networkLogger: NetworkLogger?,
        lifecycle: WorkFolderLifecycle?
    ) async -> String {
        switch result.signal {
        case .delegateToTeam(let teamID, let taskBrief):
            return await handleDelegateToTeam(
                stepID: stepID, teamIDRaw: teamID, taskBrief: taskBrief,
                initiatingRole: roleForMessage, task: task, runIndex: runIndex, stepIndex: stepIndex,
                client: client, config: config, networkLogger: networkLogger)
        case .cancelDelegation(let childTaskID, let reason):
            return await handleCancelDelegation(
                stepID: stepID, taskID: task.id, childTaskID: childTaskID, reason: reason)
        case .resumeDelegation(let childTaskID):
            return await handleResumeDelegation(
                stepID: stepID, childTaskID: childTaskID, initiatingRole: roleForMessage,
                task: task, client: client, config: config)
        case .forwardToTeam(let childTaskID, let message):
            return await handleForwardToTeam(
                stepID: stepID, childTaskID: childTaskID, message: message,
                initiatingRole: roleForMessage, task: task, client: client, config: config)
        case .listTasks, .taskStatus, .createManagedTask, .controlTask, .manageRole,
             .answerTaskQuestion, .messageTask, .scheduleTask, .setWorkFolderContext, .waitForEvents:
            return await executeAutovisorSignal(
                result: result, stepID: stepID, taskID: task.id, lifecycle: lifecycle)
        default:
            assertionFailure("appendCollaborationResult missing case for \(String(describing: result.signal))")
            return buildCollaborationErrorResult(
                toolName: result.toolName, message: "Unhandled collaboration signal.")
        }
    }

    private func executeAutovisorSignal(
        result: ToolExecutionResult,
        stepID: String,
        taskID: Int,
        lifecycle: WorkFolderLifecycle?
    ) async -> String {
        guard let command = AutovisorCommand(signal: result.signal) else {
            assertionFailure("AutovisorCommand(signal:) has no command for \(String(describing: result.signal))")
            return buildCollaborationErrorResult(
                toolName: result.toolName, message: "Unhandled collaboration signal.")
        }
        let executor = AutovisorCommandExecutor(executionService: self, delegate: delegate)
        return await executor.execute(
            command, as: .builtInManager, stepID: stepID, taskID: taskID, within: lifecycle)
    }

    /// Commits a collaboration outcome's three feed surfaces — the reflected card
    /// (`StepToolCall.resultJSON`/`isError`), the persisted `[CALL]…[RESULT]` tool
    /// message, and the optional role-attributed bubble — in ONE atomic
    /// `mutateTask`, gated by a single barrier. Coalescing avoids a
    /// partial-persist window where a teardown lands between separate writes (the
    /// answer half-shown).
    ///
    /// The barrier is `isExecutionLive` — the step still registered — AND `lifecycle`, the
    /// folder lifecycle the handler was dispatched in, still current. Pause unregisters the step
    /// (`cancelStepExecution`), so an outcome that arrives after it lands nowhere, as before; a
    /// folder transition also ends the lifecycle, so the next folder's step registered under the
    /// same key cannot take the outcome either.
    private func commitCollaborationOutcome(
        stepID: String,
        taskID: Int,
        lifecycle: WorkFolderLifecycle?,
        toolCallID: UUID,
        toolName: String,
        argumentsJSON: String,
        llmEnvelope: String,
        cardJSON: String?,
        cardIsError: Bool,
        attributionRole: Role?,
        attributionContext: MessageSourceContext?,
        bubbleText: String?
    ) async {
        guard let delegate, let lifecycle, delegate.isCurrentFolderLifecycle(lifecycle),
              isExecutionLive(stepID: stepID, taskID: taskID)
        else { return }

        // Build cleaned/guarded messages outside the closure (same Harmony-token
        // cleaning + non-empty guard as `appendLLMMessage`).
        let toolCallContent = ConversationRepairService.cleanHarmonyTokens(
            TaskMutationService.toolResultComposite(
                toolName: toolName, argumentsJSON: argumentsJSON, resultJSON: llmEnvelope))
        let toolMessage = toolCallContent.isEmpty
            ? nil
            : LLMMessage(role: .tool, content: toolCallContent)

        var bubbleMessage: LLMMessage?
        if let attributionRole, let attributionContext, let bubbleText {
            let cleaned = ConversationRepairService.cleanHarmonyTokens(bubbleText)
            if !cleaned.isEmpty {
                bubbleMessage = LLMMessage(
                    role: .user, content: cleaned,
                    sourceRole: attributionRole, sourceContext: attributionContext
                )
            }
        }

        await delegate.mutateTask(taskID: taskID) { task in
            if let cardJSON {
                TaskMutationService.updateToolCallResult(
                    toolCallID: toolCallID,
                    resultJSON: cardJSON,
                    isError: cardIsError,
                    stepID: stepID,
                    argumentsJSON: argumentsJSON,
                    in: &task
                )
            }
            if let toolMessage { TaskMutationService.appendLLMMessage(toolMessage, to: stepID, in: &task) }
            if let bubbleMessage { TaskMutationService.appendLLMMessage(bubbleMessage, to: stepID, in: &task) }
        }
    }

    // MARK: - Regular Tool Result Dispatch

    /// Handles a regular (non-collaboration) tool result.
    /// Splices the parser's argument-repair note onto the tool result the model reads.
    ///
    /// Rides the RESULT rather than a separate `.user` turn on purpose: a turn would grow
    /// the prompt prefix every time the defect recurs, and the result is already on its
    /// way to the model. Placed AFTER the tagging switch so it survives both the tagged
    /// and passthrough paths — `MemoryTagStore` rebuilds some envelopes from scratch, so
    /// anything spliced before it would be discarded.
    ///
    /// Emitted as a JSON member when the result is a JSON object (the normal case) so it
    /// reads as part of the envelope rather than as loose prose the model might echo back.
    nonisolated static func appendingRepairNote(_ note: String?, to content: String) -> String {
        guard let note, !note.isEmpty else { return content }
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{"), trimmed.hasSuffix("}"),
              let escaped = ToolCallParsingHelpers.stableJSONString(from: ["format_note": note]),
              let openingBrace = escaped.firstIndex(of: "{")
        else {
            return content + "\nformat_note: " + note
        }
        // `{"format_note":"…"}` → `,"format_note":"…"` spliced before the closing brace,
        // so Foundation owns the escaping of a note that will contain backticks and
        // whatever key names the model invented.
        let member = escaped[
            escaped.index(after: openingBrace)..<escaped.index(before: escaped.endIndex)]
        let body = trimmed.dropFirst().dropLast()
        // An empty envelope takes no separator, or the result is `{,"format_note":…}`.
        let separator = body.allSatisfy(\.isWhitespace) ? "" : ","
        return "{" + body + separator + member + "}"
    }

    /// The failed call's direction (`ToolErrorNotePolicy`) as the tail of the tool turn's
    /// content: envelope, blank line, direction. `nil` or empty → the content as it was.
    /// Text after the envelope rather than a member inside it — `appendingRepairNote` splices
    /// INTO the JSON because a format note is a fact about the arguments the envelope
    /// describes; a direction is a sentence to the model, and the bytes after the blank line
    /// are exactly what the prompt-taught wires rendered when it was a turn of its own.
    nonisolated static func appendingDirection(_ direction: String?, to content: String) -> String {
        guard let direction, !direction.isEmpty else { return content }
        return content + "\n\n" + direction
    }

    /// Supervisor questions are recorded in `outcome` but do not interrupt processing.
    @discardableResult
    func processRegularToolResult(
        result: ToolExecutionResult,
        argumentRepairNote: String? = nil,
        stepID: String,
        taskID: Int,
        memoryStore: MemoryTagStore,
        wireIsMidPlanning: Bool,
        allowedToolNames: Set<String>,
        dynamicSchemas: [ToolSchema] = [],
        conversationMessages: inout [ChatMessage],
        outcome: inout ToolResultsOutcome
    ) async -> Bool {
        let tagResult = memoryStore.processToolResult(result)
        let rawWireContent: String
        switch tagResult {
        case .passthrough:
            rawWireContent = result.outputJSON
        case .tagged(let content, _):
            rawWireContent = content
        }
        let contentForConversation = WireToolOutputGuard.clampIfNeeded(
            toolName: result.toolName, outputJSON: rawWireContent)

        // Conditional, and `nil` is the common case for `edit_file`: the envelope is the
        // same turn, so a direction that only restates it costs context and teaches
        // nothing (`ToolErrorNotePolicy`).
        let direction: String? = result.isError
            ? ToolErrorNotePolicy.direction(
                for: result, allowedToolNames: allowedToolNames, dynamicSchemas: dynamicSchemas)
            : nil

        // Through the shared producer, not a second literal: `TaskMutationService`'s own doc
        // says two producers of one wire shape is the drift class, and this was the second.
        let toolCallContent = TaskMutationService.toolResultComposite(
            toolName: result.toolName,
            argumentsJSON: result.argumentsJSON,
            resultJSON: result.outputJSON)
        await appendLLMMessage(stepID: stepID, taskID: taskID, role: .tool, content: toolCallContent)

        // Process side effects (scratchpad, artifacts, error guidance) for ALL results,
        // including those in the same batch as a supervisor question. Running scratchpad
        // before appending the `.tool` message lets any disk-write warning or blank-memory
        // note ride `update_scratchpad`'s own `.tool` turn (Playbook R3.8.3 / P1.1) with
        // zero index mutation on `conversationMessages` and zero standalone `.user` turn.
        let scratchpadWireNote = await processScratchpadResult(
            result: result,
            stepID: stepID,
            taskID: taskID,
            wireIsMidPlanning: wireIsMidPlanning
        )

        // The direction rides the FAILED CALL'S OWN TURN — envelope, blank line, direction —
        // not a `.user` turn of its own (until 2026-09-14 it did). On the two prompt-taught
        // wires the bytes are identical either way: both join consecutive user-side parts with
        // `\n\n`, so `[Tool Result]\n{envelope}\n\n{direction}` is what they always rendered.
        // On the two native wires it removes a user turn — and a user turn is where the
        // Qwen3.5 template drops every earlier assistant turn's reasoning
        // (`loop.index0 > ns.last_query_index`): the rendered prompt shrinks, the prefix
        // diverges, and a cache that cannot be trimmed restarts. Measured on MeditationApp
        // task 113 (2026-09-14): one `read_file` error → 34 s to re-prefill 42k tokens, on a
        // wire whose every other append was warm. A `tool` turn does not move that gate.
        // `carriesErrorDirection` is in-process routing, never a wire byte (no builder reads it,
        // the fingerprint skips it): with the direction inside the tool turn it is the ONE sign
        // `ConversationRepairService.repairConversationIfNeeded` has left of the `.user` turn it
        // replaced — so it is set under THAT turn's condition, a direction, not on every error.
        // Flagging `result.isError` (the first cut, 2026-09-14) widened the repair to
        // nil-direction errors such as a typed `ANCHOR_NOT_FOUND`: a retryable 503 then deleted
        // the whole batch, successful results included, and blamed the calls' arguments.
        let wireContentWithNotes = Self.appendingDirection(
            scratchpadWireNote,
            to: Self.appendingDirection(
                direction,
                to: Self.appendingRepairNote(argumentRepairNote, to: contentForConversation)))
        conversationMessages.append(
            ChatMessage(
                role: .tool,
                content: wireContentWithNotes,
                toolCallID: result.providerID,
                carriesErrorDirection: direction != nil ? true : nil)
        )
        await processCreateArtifactResult(result: result, stepID: stepID, taskID: taskID)

        if let guidance = direction {
            // The wire carried it inside the tool turn above; the DISPLAY RECORD keeps its own
            // `.user` entry, and that is not belt-and-braces — two consumers read the display
            // record rather than the wire:
            // `ConversationReplay.rebuildFromDisplayRecord` (the `wireTranscript`-less
            // fallback, which would otherwise re-show the model its failed call with the
            // steering stripped) and `DelegatedSupervisorAnswerService.buildSeed`, which drops
            // `.tool` turns outright — making this the only surviving evidence in that seed
            // that a call failed at all.
            //
            // Deliberately NOT the `.retryNudge` every `handleNoToolCalls` site carries.
            // Those follow a bare assistant turn, and the loop warning spans SEVERAL cards;
            // nothing else on screen records either, so their rows are the whole point. The
            // discriminator is origin, not position: does this comment on one event the feed
            // already draws? Same question, same answer, same wording as the screenshot turn
            // in `+ComputerUse` — a second, less informative entry for one event.
            //
            // feed-invisible-by-design: this comments on ONE event the feed already draws —
            // the failed call's own card. Every arm that still emits is a constant keyed on
            // the error CODE, so the row restated the red line directly above it.
            await appendLLMMessage(stepID: stepID, taskID: taskID, role: .user, content: guidance)
        }

        switch result.signal {
        case .supervisorQuestion(let q):
            Self.accumulateSupervisorQuestion(q, providerID: result.providerID, into: &outcome)
        case .supervisorForm(let headline, let inquiry):
            Self.accumulateSupervisorForm(
                headline: headline, inquiry: inquiry,
                providerID: result.providerID, into: &outcome)
        default:
            break
        }
        return false
    }

    /// Folds one `ask_supervisor` call into the batch's pending question.
    ///
    /// Extracted because it was previously inline here and RE-IMPLEMENTED in
    /// `SupervisorQuestionMergeTests` — so the suite that guards the merge was exercising a copy,
    /// and could not have caught the provider-id defect this fix closes.
    ///
    /// Empty and whitespace-only questions are dropped rather than merged: the dispatcher would
    /// otherwise park the step on a blank question that `SupervisorQuestionInbox.pending` then has to
    /// invent a placeholder for.
    nonisolated static func accumulateSupervisorQuestion(
        _ question: String, providerID: String?, into outcome: inout ToolResultsOutcome
    ) {
        let trimmed = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        accumulateSupervisorQuestionText(trimmed, providerID: providerID, into: &outcome)

        // A plain ask joins the questionnaire ONLY when one is being built. Otherwise the
        // common path — every chat-mode turn — would allocate structure nothing reads.
        if outcome.hasSupervisorForm {
            outcome.supervisorInquiryQuestions.append(
                Self.freeTextQuestion(trimmed, index: outcome.supervisorInquiryQuestions.count))
        }
    }

    /// Folds one `ask_supervisor_form` call into the batch.
    ///
    /// The headline goes through the SAME merge as a plain question, so `supervisorQuestion`
    /// stays the one string every existing surface renders and none of them learns about
    /// forms. The structure accumulates beside it.
    nonisolated static func accumulateSupervisorForm(
        headline: String, inquiry: SupervisorInquiry,
        providerID: String?, into outcome: inout ToolResultsOutcome
    ) {
        // Plain questions merged BEFORE this form arrived are stranded in the headline text
        // with no entry of their own — promote them now, in the order they were asked.
        if !outcome.hasSupervisorForm, let earlier = outcome.supervisorQuestion {
            outcome.supervisorInquiryQuestions = earlier
                .components(separatedBy: "\n\n")
                .enumerated()
                .map { freeTextQuestion($1, index: $0) }
        }
        outcome.hasSupervisorForm = true
        accumulateSupervisorQuestionText(headline, providerID: providerID, into: &outcome)
        outcome.supervisorInquiryQuestions.append(
            contentsOf: Self.uniquing(inquiry.questions, against: &outcome))
    }

    /// The headline/question text merge alone — shared so a form and a plain ask cannot
    /// diverge on how the string every surface reads is built.
    private nonisolated static func accumulateSupervisorQuestionText(
        _ text: String, providerID: String?, into outcome: inout ToolResultsOutcome
    ) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if let existing = outcome.supervisorQuestion {
            outcome.supervisorQuestion = existing + "\n\n" + trimmed
        } else {
            outcome.supervisorQuestion = trimmed
        }
        if let providerID { outcome.supervisorToolCallProviderIDs.append(providerID) }
        outcome.shouldStopForSupervisor = true
    }

    /// A plain `ask_supervisor` rendered as a questionnaire entry.
    ///
    /// The id is POSITIONAL rather than derived from the text: two identical plain asks in one
    /// batch are two questions, and a text-derived id would collide and silently merge their
    /// answers.
    private nonisolated static func freeTextQuestion(
        _ prompt: String, index: Int
    ) -> SupervisorInquiryQuestion {
        SupervisorInquiryQuestion(
            id: "ask_\(index + 1)",
            prompt: prompt.trimmingCharacters(in: .whitespacesAndNewlines),
            kind: .freeText)
    }

    /// Renames a form question whose id already exists in the batch.
    ///
    /// Two forms in one batch are each internally unique but can collide with each other, and
    /// the answer map is keyed by id — a collision would record one decision against two
    /// questions. Suffixing is silent on purpose: the human still sees both prompts, which is
    /// the part that matters, and nothing the model can act on has changed.
    private nonisolated static func uniquing(
        _ questions: [SupervisorInquiryQuestion], against outcome: inout ToolResultsOutcome
    ) -> [SupervisorInquiryQuestion] {
        var taken = Set(outcome.supervisorInquiryQuestions.map(\.id))
        return questions.map { question in
            guard taken.contains(question.id) else {
                taken.insert(question.id)
                return question
            }
            var suffix = 2
            while taken.contains("\(question.id)_\(suffix)") { suffix += 1 }
            let id = "\(question.id)_\(suffix)"
            taken.insert(id)
            // `recommendedOptionID` threaded explicitly: the initializer defaults it to nil,
            // so a rebuild that forgets it drops the recommendation silently and the card
            // shows a form the model marked as one it marked nothing on.
            return SupervisorInquiryQuestion(
                id: id, prompt: question.prompt, detail: question.detail,
                kind: question.kind, options: question.options,
                recommendedOptionID: question.recommendedOptionID)
        }
    }

    // MARK: - Deferred Tool-Call Logging (T27)

    /// Logs ONE resolved `ToolCallLogRecord` to `tool_calls.jsonl` for a non-parking deferred
    /// signal whose interim `"pending"`/`"exploring"` stub was skipped in `ToolRuntime.executeOne`.
    /// Writes the raw untagged resolved `resultJSON`, `errorMessage`, and true end-to-end
    /// `durationMS` (`durationMS != nil ⟺ handler executed`). `JSONLFileLog` serializes per file
    /// path across instances, so creating a `ToolCallLogger` here is race-free.
    func logResolvedDeferredToolCall(
        stepID: String,
        taskID: Int,
        runID: Int? = nil,
        toolName: String,
        argumentsJSON: String,
        resultJSON: String,
        isError: Bool,
        durationMS: Double
    ) {
        guard let delegate,
              delegate.loggingEnabled,
              let workFolderRoot = delegate.workFolderURL
        else { return }
        let resolvedRunID: Int
        if let runID {
            resolvedRunID = runID
        } else if let task = delegate.loadedTask(taskID), let latest = task.runs.last {
            resolvedRunID = latest.id
        } else {
            resolvedRunID = 0
        }
        let paths = NTMSPaths(workFolderRoot: workFolderRoot)
        let ancestors = delegate.snapshot?.tasksIndex.ancestorIDs(of: taskID) ?? []
        let logURL = paths.toolCallsJSONL(taskID: taskID, runID: resolvedRunID, ancestors: ancestors)
        let logger = ToolCallLogger(logURL: logURL)
        let errorMessage: String? = isError ? envelopeErrorText(in: resultJSON) : nil
        logger.append(ToolCallLogRecord(
            createdAt: MonotonicClock.shared.now(),
            taskID: taskID,
            runID: resolvedRunID,
            roleID: stepID,
            toolName: toolName,
            argumentsJSON: argumentsJSON,
            resultJSON: resultJSON,
            errorMessage: errorMessage,
            durationMS: durationMS
        ))
    }
}

// MARK: - Anti-DoS Wire Tool Output Ceiling (P0.9 / T14 / P2.2)

/// Wire-layer anti-DoS ceiling for oversized tool results (Playbook R3.5.5 / R2.5.6).
///
/// Unbounded non-pageable streams (`bash`, `bash_output`, MCP tools) are clamped at `maxBytes`
/// (default `100_000` bytes ≈ 25k tokens). Pageable file readers (`read_file`, `read_lines`)
/// and other bounded tools are NEVER silently truncated below `Self.maxBytes` (100 KB per
/// R2.5.6), and are clamped only on extreme single-message bombs exceeding `max(maxBytes,
/// Self.maxBytes)`.
///
/// Always returns valid JSON carrying `meta.truncated = true`, a UTF-8-safe head+tail excerpt,
/// and an R1.8.1 actionable narrowing warning. Shared with `MeetingToolExecutor`.
nonisolated enum WireToolOutputGuard {
    static let maxBytes = 100_000

    private static let unboundedTools: Set<String> = [
        ToolNames.bash,
        ToolNames.bashOutput,
    ]

    static func clampIfNeeded(
        toolName: String,
        outputJSON: String,
        maxBytes: Int = Self.maxBytes
    ) -> String {
        guard maxBytes > 0 else { return outputJSON }
        let isUnbounded = unboundedTools.contains(toolName) || toolName.hasPrefix("mcp__")
        let effectiveLimit = isUnbounded ? maxBytes : max(maxBytes, Self.maxBytes)
        let originalBytes = outputJSON.utf8.count
        guard originalBytes > effectiveLimit else { return outputJSON }

        let warning = narrowingWarning(
            toolName: toolName, originalBytes: originalBytes, limitBytes: effectiveLimit)

        if var dict = JSONUtilities.parseJSONDictionary(outputJSON) {
            let clamped = clampEnvelopeDictionary(
                &dict, originalOutput: outputJSON, warning: warning, limitBytes: effectiveLimit)
            if clamped.utf8.count <= effectiveLimit {
                return clamped
            }
        }
        return makeFallbackEnvelope(
            ok: (JSONUtilities.parseJSONDictionary(outputJSON)?["ok"] as? Bool) ?? true,
            rawText: outputJSON,
            warning: warning,
            limitBytes: effectiveLimit)
    }

    private static func narrowingWarning(
        toolName: String, originalBytes: Int, limitBytes: Int
    ) -> String {
        if unboundedTools.contains(toolName) {
            return "Output exceeded \(limitBytes) bytes (\(originalBytes) bytes) and was excerpted "
                + "(head + tail). Narrow the command output (e.g. pipe through head, tail, grep, "
                + "or redirect to a file)."
        }
        if toolName.hasPrefix("mcp__") {
            return "Output exceeded \(limitBytes) bytes (\(originalBytes) bytes) and was excerpted "
                + "(head + tail). Narrow the tool arguments or request a smaller slice."
        }
        return "Output exceeded \(limitBytes) bytes (\(originalBytes) bytes) and was excerpted "
            + "(head + tail). Narrow the query or range to inspect a smaller slice."
    }

    private static func clampEnvelopeDictionary(
        _ dict: inout [String: Any],
        originalOutput: String,
        warning: String,
        limitBytes: Int
    ) -> String {
        var meta = (dict["meta"] as? [String: Any]) ?? [:]
        meta["truncated"] = true
        var warnings = (meta["warnings"] as? [String]) ?? []
        if !warnings.contains(warning) { warnings.append(warning) }
        meta["warnings"] = warnings
        dict["meta"] = meta

        // Reserve room for JSON keys, meta, warning, and JSON string escaping overhead.
        let metaBytes = encodeJSON(meta)?.utf8.count ?? 512
        let payloadBudget = max(256, (limitBytes - metaBytes - 512) * 3 / 4)

        if let encoded = tryClampEnvelopePayload(
            &dict, payloadBudget: payloadBudget, limitBytes: limitBytes)
        {
            return encoded
        }

        return makeFallbackEnvelope(
            ok: (dict["ok"] as? Bool) ?? true,
            rawText: originalOutput,
            warning: warning,
            limitBytes: limitBytes)
    }

    private static func tryClampEnvelopePayload(
        _ dict: inout [String: Any], payloadBudget: Int, limitBytes: Int
    ) -> String? {
        if let dataDict = dict["data"] as? [String: Any] {
            return tryClampDataDictionary(
                dataDict, in: &dict, payloadBudget: payloadBudget, limitBytes: limitBytes)
        }
        for key in ["data", "content", "response"] {
            if let text = dict[key] as? String {
                dict[key] = excerptHeadAndTail(text, maxUTF8Bytes: payloadBudget)
                return encodedIfWithinLimit(dict, limitBytes: limitBytes)
            }
        }
        return nil
    }

    private static func tryClampDataDictionary(
        _ initialData: [String: Any],
        in dict: inout [String: Any],
        payloadBudget: Int,
        limitBytes: Int
    ) -> String? {
        let clampedData = clampStringFields(in: initialData, payloadBudget: payloadBudget)
        dict["data"] = clampedData
        if let encoded = encodedIfWithinLimit(dict, limitBytes: limitBytes) {
            return encoded
        }
        // Non-string massive payload inside `data` (e.g. large array/object): excerpt serialized `data`.
        guard let rawDataJSON = encodeJSON(clampedData) else { return nil }
        dict["data"] = ["excerpt": excerptHeadAndTail(rawDataJSON, maxUTF8Bytes: payloadBudget)]
        return encodedIfWithinLimit(dict, limitBytes: limitBytes)
    }

    private static func clampStringFields(
        in dataDict: [String: Any], payloadBudget: Int
    ) -> [String: Any] {
        var clamped = dataDict
        let stringKeys = clamped.keys.sorted().filter { clamped[$0] is String }
        let totalStringBytes = stringKeys.reduce(0) {
            $0 + ((clamped[$1] as? String)?.utf8.count ?? 0)
        }
        guard totalStringBytes > payloadBudget, totalStringBytes > 0 else { return clamped }
        for key in stringKeys {
            guard let value = clamped[key] as? String else { continue }
            let bytes = value.utf8.count
            let share = max(128, payloadBudget * bytes / totalStringBytes)
            if bytes > share {
                clamped[key] = excerptHeadAndTail(value, maxUTF8Bytes: share)
            }
        }
        return clamped
    }

    private static func encodedIfWithinLimit(_ dict: [String: Any], limitBytes: Int) -> String? {
        guard let encoded = encodeJSON(dict), encoded.utf8.count <= limitBytes else { return nil }
        return encoded
    }

    private static func makeFallbackEnvelope(
        ok: Bool, rawText: String, warning: String, limitBytes: Int
    ) -> String {
        let baseMeta: [String: Any] = ["truncated": true, "warnings": [warning]]
        let overhead = (encodeJSON(["ok": ok, "data": ["excerpt": ""], "meta": baseMeta])?.utf8.count ?? 512) + 64
        var excerptBudget = max(64, (limitBytes - overhead) * 3 / 4)
        for _ in 0..<4 {
            let excerpt = excerptHeadAndTail(rawText, maxUTF8Bytes: excerptBudget)
            let envelope: [String: Any] = [
                "ok": ok,
                "data": ["excerpt": excerpt],
                "meta": baseMeta,
            ]
            if let encoded = encodeJSON(envelope) {
                if encoded.utf8.count <= limitBytes || excerptBudget <= 64 {
                    return encoded
                }
                // JSON escaping expanded the excerpt; shrink proportionally.
                let available = max(64, limitBytes - overhead)
                let excess = max(1, encoded.utf8.count - overhead)
                excerptBudget = max(64, excerptBudget * available / excess - 32)
            } else {
                break
            }
        }
        return encodeJSON(["ok": ok, "data": ["excerpt": ""], "meta": baseMeta])
            ?? #"{"ok":true,"meta":{"truncated":true}}"#
    }

    private static func encodeJSON(_ object: Any) -> String? {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(
                  withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
        else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Slices `text` into head (60%) + marker + tail (40%) strictly on valid UTF-8 scalar
    /// boundaries, fitting within `maxUTF8Bytes`.
    static func excerptHeadAndTail(_ text: String, maxUTF8Bytes: Int) -> String {
        let totalBytes = text.utf8.count
        guard totalBytes > maxUTF8Bytes else { return text }
        let reserveMarkerBytes = 64
        guard maxUTF8Bytes > reserveMarkerBytes + 16 else {
            return utf8Prefix(of: text, maxBytes: max(0, maxUTF8Bytes))
        }
        let contentBudget = maxUTF8Bytes - reserveMarkerBytes
        let headBudget = contentBudget * 3 / 5
        let tailBudget = contentBudget - headBudget

        let head = utf8Prefix(of: text, maxBytes: headBudget)
        let tail = utf8Suffix(of: text, maxBytes: tailBudget)
        let omitted = max(0, totalBytes - head.utf8.count - tail.utf8.count)
        return "\(head)\n\n... [\(omitted) bytes omitted] ...\n\n\(tail)"
    }

    private static func utf8Prefix(of text: String, maxBytes: Int) -> String {
        var bytes = 0
        var end = text.startIndex
        while end < text.endIndex {
            let next = text.index(after: end)
            let charBytes = text[end..<next].utf8.count
            if bytes + charBytes > maxBytes { break }
            bytes += charBytes
            end = next
        }
        return String(text[..<end])
    }

    private static func utf8Suffix(of text: String, maxBytes: Int) -> String {
        var bytes = 0
        var start = text.endIndex
        while start > text.startIndex {
            let previous = text.index(before: start)
            let charBytes = text[previous..<start].utf8.count
            if bytes + charBytes > maxBytes { break }
            bytes += charBytes
            start = previous
        }
        return String(text[start...])
    }
}
