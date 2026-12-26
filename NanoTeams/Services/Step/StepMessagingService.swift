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
        let trimmedAuthor = nonEmptyTrimmedAuthor(author)
        task.runs[location.runIndex].steps[location.stepIndex].supervisorAnswerAuthor = trimmedAuthor
        task.runs[location.runIndex].steps[location.stepIndex].needsSupervisorInput = false
        // Written after the delivery flag, not between it and the answer:
        // `SupervisorAnswerDeliveryPinTests` reads their adjacency as evidence.
        if let structured = composed.answer {
            task.runs[location.runIndex].steps[location.stepIndex].supervisorInquiryAnswer = structured
        }

        if task.runs[location.runIndex].steps[location.stepIndex].supervisorAnswerPendingDelivery {
            let currentStep = task.runs[location.runIndex].steps[location.stepIndex]
            let answerMessage = makeAnswerConversationMessage(
                for: currentStep,
                clean: clean,
                attachmentPaths: attachmentPaths,
                origin: origin,
                authorLabel: trimmedAuthor,
                isFeedback: isFeedback
            )
            task.runs[location.runIndex].steps[location.stepIndex].llmConversation.append(answerMessage)
        }

        let stepStatus = task.runs[location.runIndex].steps[location.stepIndex].status
        if shouldResetStepToPending(stepStatus: stepStatus, keepingPause: keepingPause) {
            task.runs[location.runIndex].steps[location.stepIndex].status = .pending
        }
        return true
    }

    private static func nonEmptyTrimmedAuthor(_ author: String?) -> String? {
        guard let trimmed = author?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else { return nil }
        return trimmed
    }

    private static func shouldResetStepToPending(
        stepStatus: StepStatus,
        keepingPause: Bool
    ) -> Bool {
        stepStatus.acceptsSupervisorAnswer && !(keepingPause && stepStatus == .paused)
    }

    private static func isIdleParkAnswer(
        for step: StepExecution,
        origin: SupervisorAnswerOrigin
    ) -> Bool {
        guard origin != .questionnaireRequest else { return false }
        let isIdleQuestion = step.supervisorQuestion?
            .trimmingCharacters(in: .whitespacesAndNewlines) == AutovisorConstants.idleParkQuestion
        return isIdleQuestion
            && step.supervisorInquiry == nil
            && step.activeSupervisorQuestionID == nil
    }

    private static func makeAnswerConversationMessage(
        for currentStep: StepExecution,
        clean: String,
        attachmentPaths: [String],
        origin: SupervisorAnswerOrigin,
        authorLabel: String?,
        isFeedback: Bool
    ) -> LLMMessage {
        let isIdlePark = isIdleParkAnswer(for: currentStep, origin: origin)
        // For idle parks, record `effectiveSupervisorAnswer` even when text is non-empty so
        // any structured `attachmentPaths` are preserved inside the bubble.
        let recorded = (clean.isEmpty || isIdlePark)
            ? (currentStep.effectiveSupervisorAnswer ?? "")
            : clean
        let (messageContext, messageContent) = resolveAnswerMessagePayload(
            recorded: recorded,
            isIdlePark: isIdlePark,
            isFeedback: isFeedback,
            hasAttachments: !attachmentPaths.isEmpty,
            origin: origin
        )
        return LLMMessage(
            role: .user,
            content: messageContent,
            sourceRole: origin.messageSourceRole,
            sourceContext: messageContext,
            authorLabel: authorLabel,
            isFromAutomatedSupervisor: origin.turnIsFromAutomatedSupervisor
        )
    }

    private static func resolveAnswerMessagePayload(
        recorded: String,
        isIdlePark: Bool,
        isFeedback: Bool,
        hasAttachments: Bool,
        origin: SupervisorAnswerOrigin
    ) -> (context: MessageSourceContext, content: String) {
        if isIdlePark && isFeedback && !hasAttachments {
            return (
                .supervisorFeedback,
                "\(MessageSourceContext.supervisorFeedbackPrefix)\(MessageSourceContext.rawFeedback(recorded))"
            )
        }
        if isIdlePark {
            let body = isFeedback ? MessageSourceContext.rawFeedback(recorded) : recorded
            return (.supervisorMessage, "\(MessageSourceContext.supervisorMessagePrefix)\(body)")
        }
        return (origin.messageContext, "\(origin.messageContentPrefix)\(recorded)")
    }
}
