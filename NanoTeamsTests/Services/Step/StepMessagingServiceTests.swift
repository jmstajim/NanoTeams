import XCTest

@testable import NanoTeams

final class StepMessagingServiceTests: XCTestCase {

    // MARK: - Test Fixtures

    private func createTaskWithStep() -> (task: NTMSTask, stepID: String) {
        var task = NTMSTask(id: 0, title: "Test Task", supervisorTask: "Test goal")

        // Create a run with a step
        var run = Run(id: 0)
        let step = StepExecution(
            id: "test_step",
            role: .softwareEngineer,
            title: "Software Engineer",
            status: .running
        )
        run.steps.append(step)
        task.runs.append(run)

        return (task, step.id)
    }

    // MARK: - setSupervisorCommentForNext Tests

    func testSetSupervisorCommentForNext_setsComment() {
        var (task, stepID) = createTaskWithStep()
        let comment = "Please focus on error handling"

        StepMessagingService.setSupervisorCommentForNext(stepID: stepID, comment: comment, in: &task)

        let step = task.runs[0].steps[0]
        XCTAssertEqual(step.supervisorCommentForNext, comment)
    }

    func testSetSupervisorCommentForNext_trimsWhitespace() {
        var (task, stepID) = createTaskWithStep()
        let comment = "   Trim this comment   \n\n"

        StepMessagingService.setSupervisorCommentForNext(stepID: stepID, comment: comment, in: &task)

        let step = task.runs[0].steps[0]
        XCTAssertEqual(step.supervisorCommentForNext, "Trim this comment")
    }

    func testSetSupervisorCommentForNext_emptyCommentSetsNil() {
        var (task, stepID) = createTaskWithStep()

        // First set a comment
        StepMessagingService.setSupervisorCommentForNext(stepID: stepID, comment: "Initial comment", in: &task)
        XCTAssertNotNil(task.runs[0].steps[0].supervisorCommentForNext)

        // Then clear it with empty string
        StepMessagingService.setSupervisorCommentForNext(stepID: stepID, comment: "", in: &task)
        XCTAssertNil(task.runs[0].steps[0].supervisorCommentForNext)
    }

    func testSetSupervisorCommentForNext_whitespaceOnlyCommentSetsNil() {
        var (task, stepID) = createTaskWithStep()

        // First set a comment
        StepMessagingService.setSupervisorCommentForNext(stepID: stepID, comment: "Initial", in: &task)

        // Then "clear" it with whitespace
        StepMessagingService.setSupervisorCommentForNext(stepID: stepID, comment: "   \n\t  ", in: &task)
        XCTAssertNil(task.runs[0].steps[0].supervisorCommentForNext)
    }

    func testSetSupervisorCommentForNext_invalidStepID_noEffect() {
        var (task, _) = createTaskWithStep()
        let invalidStepID = "invalid_step_id"

        // Should not crash, just no effect
        StepMessagingService.setSupervisorCommentForNext(stepID: invalidStepID, comment: "Test", in: &task)

        // Original step should be unaffected
        XCTAssertNil(task.runs[0].steps[0].supervisorCommentForNext)
    }

    func testSetSupervisorCommentForNext_updatesExistingComment() {
        var (task, stepID) = createTaskWithStep()

        StepMessagingService.setSupervisorCommentForNext(stepID: stepID, comment: "First comment", in: &task)
        XCTAssertEqual(task.runs[0].steps[0].supervisorCommentForNext, "First comment")

        StepMessagingService.setSupervisorCommentForNext(stepID: stepID, comment: "Updated comment", in: &task)
        XCTAssertEqual(task.runs[0].steps[0].supervisorCommentForNext, "Updated comment")
    }

    // MARK: - answerSupervisorQuestion Tests

    func testAnswerSupervisorQuestion_setsAnswer() {
        var (task, stepID) = createTaskWithStep()
        task.runs[0].steps[0].needsSupervisorInput = true

        StepMessagingService.answerSupervisorQuestion(stepID: stepID, answer: "Yes, proceed", in: &task)

        let step = task.runs[0].steps[0]
        XCTAssertEqual(step.supervisorAnswer, "Yes, proceed")
        XCTAssertFalse(step.needsSupervisorInput)
    }

    /// Human answers (default `origin: .supervisor`) must NOT carry the auto flag —
    /// the feed's "Auto-answered" badge keys on `supervisorAnswerWasAuto`, not the
    /// team's supervisor mode (the pre-flag heuristic mislabeled human replies to
    /// the Autovisor's idle park).
    func testAnswerSupervisorQuestion_humanDefault_clearsWasAutoFlag() {
        var (task, stepID) = createTaskWithStep()
        task.runs[0].steps[0].needsSupervisorInput = true
        task.runs[0].steps[0].supervisorAnswerWasAuto = true  // stale from a prior auto Q&A

        StepMessagingService.answerSupervisorQuestion(stepID: stepID, answer: "Yes", in: &task)

        XCTAssertFalse(task.runs[0].steps[0].supervisorAnswerWasAuto,
                       "A human answer must reset the auto-answered attribution")
    }

    /// Automated answer paths (delegating parent role, Autovisor) pass
    /// `origin: .automated` — the flag rides to the step for the feed badge.
    func testAnswerSupervisorQuestion_automatedOrigin_setsWasAutoFlag() {
        var (task, stepID) = createTaskWithStep()
        task.runs[0].steps[0].needsSupervisorInput = true

        StepMessagingService.answerSupervisorQuestion(
            stepID: stepID, answer: "Auto reply", origin: .automated, in: &task)

        XCTAssertTrue(task.runs[0].steps[0].supervisorAnswerWasAuto)
    }

    func testAnswerSupervisorQuestion_trimsAnswer() {
        var (task, stepID) = createTaskWithStep()
        task.runs[0].steps[0].needsSupervisorInput = true

        StepMessagingService.answerSupervisorQuestion(stepID: stepID, answer: "  Trimmed answer  \n", in: &task)

        XCTAssertEqual(task.runs[0].steps[0].supervisorAnswer, "Trimmed answer")
    }

    func testAnswerSupervisorQuestion_emptyAnswerSetsNil() {
        var (task, stepID) = createTaskWithStep()
        task.runs[0].steps[0].needsSupervisorInput = true
        task.runs[0].steps[0].supervisorAnswer = "Previous answer"

        StepMessagingService.answerSupervisorQuestion(stepID: stepID, answer: "", in: &task)

        XCTAssertNil(task.runs[0].steps[0].supervisorAnswer)
    }

    func testAnswerSupervisorQuestion_clearsNeedsSupervisorInput() {
        var (task, stepID) = createTaskWithStep()
        task.runs[0].steps[0].needsSupervisorInput = true

        StepMessagingService.answerSupervisorQuestion(stepID: stepID, answer: "Answer", in: &task)

        XCTAssertFalse(task.runs[0].steps[0].needsSupervisorInput)
    }

    func testAnswerSupervisorQuestion_setsStatusToPending() {
        var (task, stepID) = createTaskWithStep()
        task.runs[0].steps[0].status = .needsSupervisorInput
        task.runs[0].steps[0].needsSupervisorInput = true

        StepMessagingService.answerSupervisorQuestion(stepID: stepID, answer: "Answer", in: &task)

        XCTAssertEqual(task.runs[0].steps[0].status, .pending)
    }

    func testAnswerSupervisorQuestion_nonNeedsSupervisorInputStatus_statusUnchanged() {
        var (task, stepID) = createTaskWithStep()
        task.runs[0].steps[0].status = .running
        task.runs[0].steps[0].needsSupervisorInput = true

        StepMessagingService.answerSupervisorQuestion(stepID: stepID, answer: "Answer", in: &task)

        // Status should remain running since it wasn't needsSupervisorInput
        XCTAssertEqual(task.runs[0].steps[0].status, .running)
    }

    /// Regression: after app restart, `StatusRecoveryService` flips `.needsSupervisorInput → .paused`
    /// but the `needsSupervisorInput` flag stays true, so the user can still answer via the chip.
    /// `answerSupervisorQuestion` must transition `.paused → .pending` so the resume path picks it up.
    func testAnswerSupervisorQuestion_pausedAfterRecovery_setsStatusToPending() {
        var (task, stepID) = createTaskWithStep()
        task.runs[0].steps[0].status = .paused
        task.runs[0].steps[0].needsSupervisorInput = true

        StepMessagingService.answerSupervisorQuestion(stepID: stepID, answer: "продолжай", in: &task)

        XCTAssertEqual(task.runs[0].steps[0].status, .pending)
        XCTAssertFalse(task.runs[0].steps[0].needsSupervisorInput)
        XCTAssertEqual(task.runs[0].steps[0].supervisorAnswer, "продолжай")
    }

    /// Other terminal/transitional statuses must NOT be promoted to `.pending` — the `.paused`
    /// allowlist is intentionally narrow (only post-recovery resume). E.g. `.done` or `.failed`
    /// steps shouldn't reactivate just because someone wrote into `supervisorAnswer`.
    func testAnswerSupervisorQuestion_doneStatus_statusUnchanged() {
        var (task, stepID) = createTaskWithStep()
        task.runs[0].steps[0].status = .done
        task.runs[0].steps[0].needsSupervisorInput = true

        StepMessagingService.answerSupervisorQuestion(stepID: stepID, answer: "Answer", in: &task)

        XCTAssertEqual(task.runs[0].steps[0].status, .done)
    }

    func testAnswerSupervisorQuestion_invalidStepID_noEffect() {
        var (task, _) = createTaskWithStep()
        let invalidStepID = "invalid_step_id"
        task.runs[0].steps[0].needsSupervisorInput = true

        StepMessagingService.answerSupervisorQuestion(stepID: invalidStepID, answer: "Answer", in: &task)

        // Original step should be unaffected
        XCTAssertTrue(task.runs[0].steps[0].needsSupervisorInput)
        XCTAssertNil(task.runs[0].steps[0].supervisorAnswer)
    }

    // MARK: - Multi-Run Tests

    func testSetSupervisorCommentForNext_findsStepInLatestRun() {
        var task = NTMSTask(id: 0, title: "Test", supervisorTask: "Goal")

        // First run with a step
        var run1 = Run(id: 0)
        let step1 = StepExecution(id: "test_step", role: .softwareEngineer, title: "Software Engineer", status: .done)
        run1.steps.append(step1)
        task.runs.append(run1)

        // Second run (latest) with a step
        var run2 = Run(id: 0)
        let step2 = StepExecution(id: "test_step", role: .softwareEngineer, title: "Software Engineer", status: .running)
        run2.steps.append(step2)
        task.runs.append(run2)

        // Set comment for step in latest run
        StepMessagingService.setSupervisorCommentForNext(stepID: step2.id, comment: "Latest run comment", in: &task)

        // Step in run 2 should have the comment
        XCTAssertEqual(task.runs[1].steps[0].supervisorCommentForNext, "Latest run comment")
        // Step in run 1 should not have the comment
        XCTAssertNil(task.runs[0].steps[0].supervisorCommentForNext)
    }

    // MARK: - Edge Cases

    func testAnswerSupervisorQuestion_multilineAnswer() {
        var (task, stepID) = createTaskWithStep()
        task.runs[0].steps[0].needsSupervisorInput = true

        let multilineAnswer = "Line 1\nLine 2\nLine 3"
        StepMessagingService.answerSupervisorQuestion(stepID: stepID, answer: multilineAnswer, in: &task)

        XCTAssertEqual(task.runs[0].steps[0].supervisorAnswer, multilineAnswer)
    }

    func testSetSupervisorCommentForNext_multilineComment() {
        var (task, stepID) = createTaskWithStep()

        let multilineComment = "Point 1\nPoint 2\nPoint 3"
        StepMessagingService.setSupervisorCommentForNext(stepID: stepID, comment: multilineComment, in: &task)

        XCTAssertEqual(task.runs[0].steps[0].supervisorCommentForNext, multilineComment)
    }

    func testSetSupervisorCommentForNext_unicodeComment() {
        var (task, stepID) = createTaskWithStep()

        let unicodeComment = "Add emoji support 🎉 and i18n 日本語"
        StepMessagingService.setSupervisorCommentForNext(stepID: stepID, comment: unicodeComment, in: &task)

        XCTAssertEqual(task.runs[0].steps[0].supervisorCommentForNext, unicodeComment)
    }

    // MARK: - Autovisor Idle Park (wait_for_events)

    private func createIdleParkedAutovisorTask(
        question: String = AutovisorConstants.idleParkQuestion
    ) -> (task: NTMSTask, stepID: String) {
        var task = NTMSTask(id: 1, title: "Autovisor", supervisorTask: "Assist")
        let step = StepExecution(
            id: Role.autovisor.baseID,
            role: .autovisor,
            title: "Autovisor",
            status: .needsSupervisorInput,
            needsSupervisorInput: true,
            supervisorQuestion: question
        )
        task.runs = [Run(id: 0, steps: [step])]
        return (task, step.id)
    }

    /// Continuing from `wait_for_events` (`idleParkQuestion`) is a direct Supervisor message,
    /// not an answer to a question the model asked.
    ///
    /// RED: drop the `isIdlePark` branch in `StepMessagingService.answerSupervisorQuestion`
    /// → `sourceContext` reverts to `.supervisorAnswer` with `Supervisor answer: ` prefix.
    func testAnswerSupervisorQuestion_idlePark_recordsSupervisorMessage() {
        var (task, stepID) = createIdleParkedAutovisorTask(
            question: " \(AutovisorConstants.idleParkQuestion)\n"
        )

        let applied = StepMessagingService.answerSupervisorQuestion(
            stepID: stepID, answer: "что у меня дальше?", in: &task
        )

        XCTAssertTrue(applied)
        let step = task.runs[0].steps[0]
        XCTAssertEqual(step.supervisorAnswer, "что у меня дальше?")
        XCTAssertTrue(step.supervisorAnswerPendingDelivery)
        XCTAssertFalse(step.needsSupervisorInput)
        XCTAssertEqual(step.status, .pending)
        XCTAssertEqual(step.llmConversation.count, 1)
        let message = step.llmConversation[0]
        XCTAssertEqual(message.sourceRole, .supervisor)
        XCTAssertEqual(message.sourceContext, .supervisorMessage)
        XCTAssertEqual(message.content, MessageSourceContext.supervisorMessagePrefix + "что у меня дальше?")
        XCTAssertEqual(message.displayContent, "что у меня дальше?")
        XCTAssertEqual(message.isFromAutomatedSupervisor, false)
        XCTAssertNil(message.sourceContextDisplayLabel)
    }

    func testAnswerSupervisorQuestion_idleParkWithTextAndAttachments_embedsAttachmentSection() {
        var (task, stepID) = createIdleParkedAutovisorTask()
        let paths = [".nanoteams/tasks/1/attachments/shot.png"]

        let applied = StepMessagingService.answerSupervisorQuestion(
            stepID: stepID, answer: "check this", attachmentPaths: paths, in: &task
        )

        XCTAssertTrue(applied)
        let message = task.runs[0].steps[0].llmConversation[0]
        XCTAssertEqual(message.sourceContext, .supervisorMessage)
        let parsed = ActivityFeedBuilder.stripAttachedFiles(from: message.displayContent)
        XCTAssertEqual(parsed.text, "check this")
        XCTAssertEqual(parsed.paths, paths)
    }

    func testAnswerSupervisorQuestion_idleParkAttachmentsOnly_survivesEmptyMessageFilter() {
        var (task, stepID) = createIdleParkedAutovisorTask()
        let paths = [".nanoteams/tasks/1/attachments/shot.png"]

        let applied = StepMessagingService.answerSupervisorQuestion(
            stepID: stepID, answer: "   ", attachmentPaths: paths, in: &task
        )

        XCTAssertTrue(applied)
        let message = task.runs[0].steps[0].llmConversation[0]
        XCTAssertEqual(message.sourceContext, .supervisorMessage)
        XCTAssertFalse(ActivityFeedBuilder.shouldSuppressEmptySupervisorMessage(message))
        let parsed = ActivityFeedBuilder.stripAttachedFiles(from: message.displayContent)
        XCTAssertNil(parsed.text)
        XCTAssertEqual(parsed.paths, paths)
    }

    func testAnswerSupervisorQuestion_idleParkAutomated_recordsAuthorAndFlag() {
        var (task, stepID) = createIdleParkedAutovisorTask()

        let applied = StepMessagingService.answerSupervisorQuestion(
            stepID: stepID,
            answer: "Check inbox.",
            origin: .automated,
            author: "Claude Code",
            in: &task
        )

        XCTAssertTrue(applied)
        let message = task.runs[0].steps[0].llmConversation[0]
        XCTAssertEqual(message.sourceContext, .supervisorMessage)
        XCTAssertEqual(message.authorLabel, "Claude Code")
        XCTAssertEqual(message.isFromAutomatedSupervisor, true)
        XCTAssertEqual(message.sourceContextDisplayLabel, "Claude Code")
    }

    func testAnswerSupervisorQuestion_idleParkCorrectRoleFeedback_recordsSupervisorFeedbackWithoutDoublePrefix() {
        var (task, stepID) = createIdleParkedAutovisorTask()
        let quoted = "focus on calendar\n\n## Attached Files\n- TAIL_MUST_SURVIVE.md"

        let applied = StepMessagingService.answerSupervisorQuestion(
            stepID: stepID,
            answer: MessageSourceContext.supervisorFeedbackPrefix + quoted,
            isFeedback: true,
            in: &task
        )

        XCTAssertTrue(applied)
        let message = task.runs[0].steps[0].llmConversation[0]
        XCTAssertEqual(message.sourceContext, .supervisorFeedback)
        XCTAssertEqual(message.sourceContext?.carriesUnsolicitedInformation, false)
        XCTAssertEqual(message.sourceContext?.mayEmbedAttachmentMarkers, false)
        XCTAssertEqual(message.content, MessageSourceContext.supervisorFeedbackPrefix + quoted)
        XCTAssertEqual(message.displayContent, quoted)
    }

    func testAnswerSupervisorQuestion_idleParkFeedbackWithAttachments_stripsFeedbackMarkerAndKeepsPaths() {
        var (task, stepID) = createIdleParkedAutovisorTask()
        let paths = [".nanoteams/tasks/1/attachments/doc.pdf"]

        let applied = StepMessagingService.answerSupervisorQuestion(
            stepID: stepID,
            answer: MessageSourceContext.supervisorFeedbackPrefix + "see file",
            attachmentPaths: paths,
            isFeedback: true,
            in: &task
        )

        XCTAssertTrue(applied)
        let message = task.runs[0].steps[0].llmConversation[0]
        XCTAssertEqual(message.sourceContext, .supervisorMessage)
        let parsed = ActivityFeedBuilder.stripAttachedFiles(from: message.displayContent)
        XCTAssertEqual(parsed.text, "see file",
                       "wire feedback marker must not leak into display text when routed as .supervisorMessage")
        XCTAssertEqual(parsed.paths, paths)
    }

    @MainActor
    func testAnswerSupervisorQuestion_idleParkChatStartingWithFeedbackPrefixAndClip_staysSupervisorMessage() {
        var (task, stepID) = createIdleParkedAutovisorTask()
        let built = AnswerTextBuilder.build(
            text: MessageSourceContext.supervisorFeedbackPrefix + "check this snippet",
            clips: ["let x = 1"]
        )

        let applied = StepMessagingService.answerSupervisorQuestion(
            stepID: stepID,
            answer: built.answer,
            attachmentPaths: [],
            in: &task
        )

        XCTAssertTrue(applied)
        let message = task.runs[0].steps[0].llmConversation[0]
        XCTAssertEqual(message.sourceContext, .supervisorMessage,
                       "ordinary chat message must not be re-tagged .supervisorFeedback by prefix sniffing")
        XCTAssertEqual(message.sourceContext?.carriesUnsolicitedInformation, true)
        let inputs = ActivityFeedBuilder.bubbleDisplayInputs(
            raw: message.displayContent,
            isSupervisorMessage: message.sourceContext?.mayEmbedAttachmentMarkers == true
        )
        XCTAssertEqual(inputs.text, MessageSourceContext.supervisorFeedbackPrefix + "check this snippet")
        XCTAssertEqual(inputs.clippedTexts, ["let x = 1"])
    }

    @MainActor
    func testAnswerSupervisorQuestion_idleParkEmbeddedFileBinaryAndClip_roundTripsThroughFeedAndTranscript() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ntms-idle-embed-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let noteURL = tmpDir.appendingPathComponent("notes.txt")
        try "meeting notes body".write(to: noteURL, atomically: true, encoding: .utf8)
        let imageURL = tmpDir.appendingPathComponent("shot.png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: imageURL)

        let staged = [
            try StagedAttachment(url: noteURL, stagedRelativePath: "tasks/1/attachments/notes.txt"),
            try StagedAttachment(url: imageURL, stagedRelativePath: "tasks/1/attachments/shot.png"),
        ]
        let built = AnswerTextBuilder.build(
            text: "Review these",
            clips: ["clipped fragment"],
            attachments: staged,
            embedFiles: true
        )
        XCTAssertTrue(built.failedFiles.isEmpty)

        var (task, stepID) = createIdleParkedAutovisorTask()
        let finalPaths = staged.map(\.stagedRelativePath)
        XCTAssertTrue(StepMessagingService.answerSupervisorQuestion(
            stepID: stepID,
            answer: built.answer,
            attachmentPaths: finalPaths,
            in: &task
        ))

        let step = task.runs[0].steps[0]
        let message = try XCTUnwrap(step.llmConversation.first)
        XCTAssertEqual(message.sourceContext, .supervisorMessage)

        let snapshot = TeamActivityFeedView.StreamingSnapshot(
            isStreaming: false, content: nil, thinking: nil, processingStatus: nil,
            hasStreamActivity: false, isStreamingToolCall: false, isCompacting: false
        )
        let resolved = TeamActivityFeedView.resolveBubbleInputs(message: message, streaming: snapshot)
        XCTAssertEqual(resolved.contentForBubble, "Review these")
        XCTAssertEqual(resolved.attachmentPaths, finalPaths)
        XCTAssertEqual(resolved.clippedTexts, ["clipped fragment"])

        let items = ActivityFeedBuilder.buildTimelineItems(
            steps: [step], run: nil, stepArtifactContentCache: [:],
            debugModeEnabled: false, isStreaming: { _ in false }
        )
        let transcript = ConversationTranscriptRenderer.render(
            items: items, pending: [], teamRoles: [], isChatMode: true,
            generatedAt: Date(timeIntervalSince1970: 1_700_000_100)
        )
        XCTAssertTrue(transcript.contains("Review these"))
        XCTAssertTrue(transcript.contains("tasks/1/attachments/notes.txt"))
        XCTAssertTrue(transcript.contains("tasks/1/attachments/shot.png"))
        XCTAssertTrue(transcript.contains("clipped fragment"))
        XCTAssertFalse(transcript.contains("## Attached File:"))
        XCTAssertFalse(transcript.contains("## Attached Files"))
    }

    func testLastSupervisorAskResolution_idleParkContinuation_doesNotReturnStaleQuestionnaireRequest() {
        var task = NTMSTask(id: 1, title: "Autovisor", supervisorTask: "Assist")
        let ask = StepToolCall(
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            name: ToolNames.askSupervisor,
            argumentsJSON: #"{"question":"Pick one?"}"#
        )
        let step = StepExecution(
            id: Role.autovisor.baseID,
            role: .autovisor,
            title: "Autovisor",
            status: .needsSupervisorInput,
            toolCalls: [ask],
            needsSupervisorInput: true,
            supervisorQuestion: "Pick one?"
        )
        task.runs = [Run(id: 0, steps: [step])]

        XCTAssertTrue(StepMessagingService.answerSupervisorQuestion(
            stepID: step.id,
            answer: SupervisorQuestionnaireRequest.directive,
            origin: .questionnaireRequest,
            in: &task
        ))
        XCTAssertEqual(task.runs[0].steps[0].lastSupervisorAskResolution, .questionnaireRequest)

        // A queued mid-run `.supervisorMessage` while `supervisorQuestion` is still the ask
        // must keep `.questionnaireRequest` describing `step.supervisorAnswer`.
        task.runs[0].steps[0].llmConversation.append(LLMMessage(
            role: .user,
            content: MessageSourceContext.supervisorMessagePrefix + "by the way",
            sourceRole: .supervisor,
            sourceContext: .supervisorMessage
        ))
        XCTAssertEqual(task.runs[0].steps[0].lastSupervisorAskResolution, .questionnaireRequest)

        // Once the step re-parks on `wait_for_events` and receives a human continuation,
        // `lastSupervisorAskResolution` must no longer report the superseded directive.
        task.runs[0].steps[0].supervisorQuestion = AutovisorConstants.idleParkQuestion
        task.runs[0].steps[0].supervisorAnswer = nil
        task.runs[0].steps[0].needsSupervisorInput = true
        task.runs[0].steps[0].status = .needsSupervisorInput

        XCTAssertTrue(StepMessagingService.answerSupervisorQuestion(
            stepID: step.id,
            answer: "что у меня дальше?",
            in: &task
        ))
        XCTAssertNil(task.runs[0].steps[0].lastSupervisorAskResolution)
    }

    func testAnswerSupervisorQuestion_idleParkEmptyWithoutAttachments_skipsAppend() {
        var (task, stepID) = createIdleParkedAutovisorTask()

        let applied = StepMessagingService.answerSupervisorQuestion(
            stepID: stepID, answer: " \n ", attachmentPaths: [], in: &task
        )

        XCTAssertTrue(applied)
        XCTAssertTrue(task.runs[0].steps[0].llmConversation.isEmpty)
        XCTAssertFalse(task.runs[0].steps[0].supervisorAnswerPendingDelivery)
    }

    func testAnswerSupervisorQuestion_idleParkWithActiveAskCall_keepsSupervisorAnswerToResolveAsk() {
        var (task, stepID) = createIdleParkedAutovisorTask()
        let ask = StepToolCall(
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            name: ToolNames.askSupervisor,
            argumentsJSON: #"{"question":"Proceed?"}"#
        )
        task.runs[0].steps[0].toolCalls = [ask]

        let applied = StepMessagingService.answerSupervisorQuestion(
            stepID: stepID, answer: "Yes", in: &task
        )

        XCTAssertTrue(applied)
        let message = task.runs[0].steps[0].llmConversation[0]
        XCTAssertEqual(message.sourceContext, .supervisorAnswer)
        XCTAssertNil(task.runs[0].steps[0].activeSupervisorQuestionID)
    }

    func testAnswerSupervisorQuestion_idleParkWithOpenInquiry_keepsSupervisorAnswer() {
        var (task, stepID) = createIdleParkedAutovisorTask()
        task.runs[0].steps[0].supervisorInquiry = SupervisorInquiry(
            headline: "Pick slot",
            questions: [
                SupervisorInquiryQuestion(
                    id: "q1",
                    prompt: "When?",
                    kind: .singleChoice,
                    options: [SupervisorInquiryOption(id: "a", label: "Today")]
                ),
            ]
        )

        let applied = StepMessagingService.answerSupervisorQuestion(
            stepID: stepID, answer: "Today", in: &task
        )

        XCTAssertTrue(applied)
        XCTAssertEqual(task.runs[0].steps[0].llmConversation[0].sourceContext, .supervisorAnswer)
    }

    func testAnswerSupervisorQuestion_realEscalationAndQuestionnaireRequest_keepOriginContext() {
        var (escalationTask, escID) = createIdleParkedAutovisorTask(
            question: "Role Autovisor emitted 3 consecutive refusal messages. Please advise."
        )
        StepMessagingService.answerSupervisorQuestion(
            stepID: escID, answer: "Retry once.", in: &escalationTask
        )
        XCTAssertEqual(
            escalationTask.runs[0].steps[0].llmConversation[0].sourceContext,
            .supervisorAnswer
        )

        var (directiveTask, dirID) = createIdleParkedAutovisorTask()
        StepMessagingService.answerSupervisorQuestion(
            stepID: dirID, answer: "Re-ask as form.", origin: .questionnaireRequest, in: &directiveTask
        )
        let directiveMessage = directiveTask.runs[0].steps[0].llmConversation[0]
        XCTAssertEqual(directiveMessage.sourceContext, .questionnaireRequest)
        XCTAssertNil(directiveMessage.sourceRole)
    }
}
