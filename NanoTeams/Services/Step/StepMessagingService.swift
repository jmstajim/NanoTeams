import Foundation

/// Service for managing step messaging operations (Supervisor comments, answers).
nonisolated enum StepMessagingService {
    static func setSupervisorCommentForNext(stepID: String, comment: String, in task: inout NTMSTask) {
        guard let location = task.locateStepInLatestRun(stepID: stepID) else { return }
        let clean = comment.trimmingCharacters(in: .whitespacesAndNewlines)
        task.runs[location.runIndex].steps[location.stepIndex].supervisorCommentForNext = clean.isEmpty ? nil : clean
    }

    /// Returns `true` when the answer was applied to a real pending step. Returns
    /// `false` when no step matches `stepID` — caller must surface this to the
    /// Supervisor instead of silently writing a no-op (CLAUDE.md §7: `mutateTask`
    /// returning `true` means "persisted", not "the mutation did something"; without
    /// this signal, an answer typed against a step that was restarted between chip
    /// render and submit would evaporate without any banner).
    /// - Parameter submission: the card's own state when the step parked on a questionnaire and
    ///   a HUMAN answered it — the decisions plus the prose they typed beside the form. The
    ///   automated answerers pass `nil` and reply in prose, which is read back against the
    ///   questionnaire here. One seam, because all four origins (human card, `.autonomous`
    ///   re-entry, the Autovisor's `answer_task_question`, a delegating parent role) funnel
    ///   through this function, and a second place that composed a form answer would be a
    ///   second default semantics. It is the PRESENCE of a submission that names the origin,
    ///   never the emptiness of the answer inside it: a Supervisor who decides nothing and
    ///   writes a sentence has still answered as a person.
    /// - Parameter origin: who is resolving the park — see ``SupervisorAnswerOrigin``. It names
    ///   the badge, the appended turn's attribution and its marker in one value, so the three
    ///   cannot be set to a combination that has no meaning.
    /// - Parameter isFeedback: `true` when routed from `correctRole` Branch A (revision/correction
    ///   feedback applied to a parked step). Explicit rather than prefix-sniffed so a user's
    ///   ordinary chat message beginning with `"Supervisor Feedback: "` keeps `.supervisorMessage`
    ///   semantics (clip/attachment extraction + unsolicited information boundary).
    @discardableResult
    static func answerSupervisorQuestion(
        stepID: String,
        answer: String,
        attachmentPaths: [String] = [],
        origin: SupervisorAnswerOrigin = .supervisor,
        submission: SupervisorInquirySubmission? = nil,
        author: String? = nil,
        keepingPause: Bool = false,
        isFeedback: Bool = false,
        in task: inout NTMSTask
    ) -> Bool {
        guard let location = task.locateStepInLatestRun(stepID: stepID) else { return false }

        // Composed BEFORE anything is written, from the questionnaire the step is parked on.
        // Returns the reply untouched when there is none, so the plain `ask_supervisor` path
        // is byte-for-byte what it was — which is the common path, and the one chat-mode
        // teams take on every single turn.
        let composed = SupervisorInquiryReply.compose(
            inquiry: task.runs[location.runIndex].steps[location.stepIndex].supervisorInquiry,
            reply: answer,
            submission: submission)
        let clean = composed.text
        task.runs[location.runIndex].steps[location.stepIndex].supervisorAnswer = clean.isEmpty ? nil : clean
        task.runs[location.runIndex].steps[location.stepIndex].supervisorAnswerAttachmentPaths = attachmentPaths
        // `.automated` marks answers produced by an automated path (delegating
        // parent role, Autovisor) — drives the feed's "Auto-answered" badge.
        task.runs[location.runIndex].steps[location.stepIndex].supervisorAnswerWasAuto =
            origin.isAutomated
        // This answer has NOT reached the model yet — the step's re-entry
        // (`LLMExecutionService+StepLifecycle`) appends it to the replayed transcript and
        // `persistWireTranscript` consumes the flag. Keyed on real content so an empty
        // answer with no attachments (which also leaves `supervisorAnswer` nil) can't
        // arm a delivery that has nothing to deliver.
        task.runs[location.runIndex].steps[location.stepIndex].supervisorAnswerPendingDelivery =
            StepExecution.inferPendingDelivery(answer: clean, attachmentPaths: attachmentPaths)
        let trimmedAuthor = author?.trimmingCharacters(in: .whitespacesAndNewlines)
        task.runs[location.runIndex].steps[location.stepIndex].supervisorAnswerAuthor =
            (trimmedAuthor?.isEmpty == false) ? trimmedAuthor : nil
        task.runs[location.runIndex].steps[location.stepIndex].needsSupervisorInput = false
        // The structure the prose above was rendered from — what the feed re-renders the
        // answered card from, and the record of which answers were decisions and which were
        // assumptions. Written after the delivery flag, not between it and the answer: the
        // two of those are one decision and `SupervisorAnswerDeliveryPinTests` reads their
        // adjacency as the evidence. Left untouched (rather than nil'd) when there was no
        // questionnaire — a plain answer says nothing about a form.
        if let structured = composed.answer {
            task.runs[location.runIndex].steps[location.stepIndex].supervisorInquiryAnswer = structured
        }

        // Append the resolving turn to llmConversation in the SAME mutation
        // that clears `needsSupervisorInput`. `StepExecution.hasActiveSupervisorInput`
        // reads "answered" as "a turn whose context `resolvesSupervisorAsk` landed AFTER the
        // trailing ask call", so this append IS the durable record that the question was
        // resolved — skipping it for any DELIVERED answer would leave the step
        // reading as waiting forever (the chat-shows-as-unanswered class). An
        // attachments-only answer is delivered (`supervisorAnswerPendingDelivery`
        // arms on it), so it must leave the same record; its recorded text is the
        // attachment section `effectiveSupervisorAnswer` composes — the same framing
        // the wire replay sends. Only a truly empty answer (no text, no attachments,
        // nothing delivered) skips the append.
        if task.runs[location.runIndex].steps[location.stepIndex].supervisorAnswerPendingDelivery {
            let currentStep = task.runs[location.runIndex].steps[location.stepIndex]
            // An Autovisor `wait_for_events` idle park is NOT a question the model asked:
            // continuing from it is a direct Supervisor utterance (`.supervisorMessage`, or
            // `.supervisorFeedback` when routed from `correctRole` Branch A). Recording it as
            // `.supervisorMessage` keeps its feed rendering, transcript label, information
            // boundary, and pairing with later `ask_supervisor_form` calls identical to a
            // mid-run queued message. The `activeSupervisorQuestionID == nil` guard ensures a
            // genuine unanswered ask always receives a `resolvesSupervisorAsk` turn.
            let isIdlePark = origin != .questionnaireRequest
                && currentStep.supervisorQuestion?
                .trimmingCharacters(in: .whitespacesAndNewlines) == AutovisorConstants.idleParkQuestion
                && currentStep.supervisorInquiry == nil
                && currentStep.activeSupervisorQuestionID == nil
            // For idle parks, record `effectiveSupervisorAnswer` even when text is non-empty so
            // any structured `attachmentPaths` are preserved inside the bubble (no escalation
            // card merges `supervisorAnswerAttachmentPaths` for idle parks).
            let recorded = (clean.isEmpty || isIdlePark)
                ? (currentStep.effectiveSupervisorAnswer ?? "")
                : clean
            let messageContext: MessageSourceContext
            let messageContent: String
            if isIdlePark && isFeedback && attachmentPaths.isEmpty {
                messageContext = .supervisorFeedback
                messageContent = "\(MessageSourceContext.supervisorFeedbackPrefix)\(MessageSourceContext.rawFeedback(recorded))"
            } else if isIdlePark {
                messageContext = .supervisorMessage
                let body = isFeedback ? MessageSourceContext.rawFeedback(recorded) : recorded
                messageContent = "\(MessageSourceContext.supervisorMessagePrefix)\(body)"
            } else {
                messageContext = origin.messageContext
                messageContent = "\(origin.messageContentPrefix)\(recorded)"
            }
            // `role` stays `.user` for every origin, the app's own directive included: the
            // feed drops `.system` turns unconditionally (`ActivityFeedBuilder`, debug mode
            // too), so "system" is carried by the CONTEXT here, never by the wire role — a
            // `.system` turn would render nowhere at all.
            let answerMessage = LLMMessage(
                role: .user,
                content: messageContent,
                sourceRole: origin.messageSourceRole,
                sourceContext: messageContext,
                authorLabel: (trimmedAuthor?.isEmpty == false) ? trimmedAuthor : nil,
                // On the turn, not only on the step: the step's flag is overwritten by the
                // next answer, and a step's cards and `task_log` read each answer by its own.
                isFromAutomatedSupervisor: origin.turnIsFromAutomatedSupervisor
            )
            task.runs[location.runIndex].steps[location.stepIndex].llmConversation.append(answerMessage)
        }

        // Normal flow: status was .needsSupervisorInput → .pending so the engine's
        // reconcileAfterPause picks it up. After app restart, StatusRecoveryService has
        // already flipped .needsSupervisorInput → .paused, but the user can still answer
        // (the Answer chip surfaces while `needsSupervisorInput` flag is true). Treat
        // .paused identically here so resumeRun's continuation path is invariant.
        //
        // Except under a pause that stands (`keepingPause` — the task is paused, for any reason):
        // the step stays `.paused` with the answer in its conversation, the shape `resumeRun`
        // restarts — at once when the answer resumes the task, or when the person resumes it if
        // an automated answer leaves their Pause standing. `.pending` beside a paused engine
        // would read as live work while nothing runs, and would lift the pause before the
        // Resume that records it could see it.
        let s = task.runs[location.runIndex].steps[location.stepIndex].status
        if s.acceptsSupervisorAnswer, !(keepingPause && s == .paused) {
            task.runs[location.runIndex].steps[location.stepIndex].status = .pending
        }
        return true
    }
}
