import XCTest

@testable import NanoTeams

/// Honest behavioral tests closing uncovered branches in `ActivityFeedBuilder`,
/// `ConversationTranscriptRenderer`, and `ThinkingResolverBuildProbe`.
/// RED: remove pending revision dedup, structured attachment merging, or the transcript inquiry note in `ActivityFeedBuilder` / `ConversationTranscriptRenderer` → the corresponding item or transcript assertion fails.
@MainActor
final class ActivityFeedBuilderCoverageTests: XCTestCase {

    private let baseDate = Date(timeIntervalSinceReferenceDate: 1_000)

    override func setUp() async throws {
        try await super.setUp()
        MonotonicClock.shared.reset()
    }

    private func makeStep(
        role: Role = .softwareEngineer,
        status: StepStatus = .done,
        messages: [LLMMessage] = [],
        toolCalls: [StepToolCall] = [],
        supervisorAnswer: String? = nil,
        supervisorAnswerAttachmentPaths: [String] = [],
        revisionComment: String? = nil,
        revisionCommentIsFromAutomatedSupervisor: Bool? = nil
    ) -> StepExecution {
        StepExecution(
            id: role.baseID,
            role: role,
            title: "\(role.displayName) Step",
            status: status,
            updatedAt: baseDate.addingTimeInterval(50),
            toolCalls: toolCalls,
            supervisorAnswer: supervisorAnswer,
            supervisorAnswerAttachmentPaths: supervisorAnswerAttachmentPaths,
            llmConversation: messages,
            revisionComment: revisionComment,
            revisionCommentIsFromAutomatedSupervisor: revisionCommentIsFromAutomatedSupervisor
        )
    }

    private func makeSupervisorInputNotifications(
        in items: [ActivityFeedBuilder.TaggedItem]
    ) -> [(answer: String?, paths: [String], clips: [String])] {
        items.compactMap { tagged in
            guard case let .notification(_, _, type, _, _) = tagged.item,
                  case let .supervisorInput(_, answer, paths, clips, _, _, _, _, _) = type
            else { return nil }
            return (answer, paths, clips)
        }
    }

    private func makeFeedbackMessages(in items: [ActivityFeedBuilder.TaggedItem]) -> [LLMMessage] {
        items.compactMap { tagged in
            guard case let .llmMessage(message, _, _, _) = tagged.item,
                  message.sourceContext == .supervisorFeedback
            else { return nil }
            return message
        }
    }

    // MARK: - Pending revision feedback deduplication

    func testPendingRevisionFeedback_whenAlreadyRecordedInConversation_doesNotDuplicateBubble() {
        let comment = "Tighten error handling for empty inputs."
        let recordedMessage = LLMMessage(
            createdAt: baseDate.addingTimeInterval(10),
            role: .user,
            content: MessageSourceContext.supervisorFeedbackPrefix + comment,
            sourceRole: .supervisor,
            sourceContext: .supervisorFeedback,
            authorLabel: nil,
            isFromAutomatedSupervisor: true
        )
        let step = makeStep(
            messages: [recordedMessage],
            revisionComment: comment,
            revisionCommentIsFromAutomatedSupervisor: true
        )

        let items = ActivityFeedBuilder.buildTimelineItems(
            steps: [step],
            run: nil,
            stepArtifactContentCache: [:],
            debugModeEnabled: false,
            isStreaming: { _ in false }
        )

        XCTAssertEqual(makeFeedbackMessages(in: items).map(\.displayContent), [comment])
    }

    func testPendingRevisionFeedback_whenRecordedMessageDiffers_emitsPendingBubble() {
        let earlierComment = "First revision note."
        let pendingComment = "Second revision note."
        let earlierMessage = LLMMessage(
            createdAt: baseDate.addingTimeInterval(10),
            role: .user,
            content: MessageSourceContext.supervisorFeedbackPrefix + earlierComment,
            sourceRole: .supervisor,
            sourceContext: .supervisorFeedback,
            authorLabel: nil,
            isFromAutomatedSupervisor: true
        )
        let step = makeStep(
            messages: [earlierMessage],
            revisionComment: pendingComment,
            revisionCommentIsFromAutomatedSupervisor: true
        )

        let items = ActivityFeedBuilder.buildTimelineItems(
            steps: [step],
            run: nil,
            stepArtifactContentCache: [:],
            debugModeEnabled: false,
            isStreaming: { _ in false }
        )

        XCTAssertEqual(
            makeFeedbackMessages(in: items).map(\.displayContent),
            [earlierComment, pendingComment]
        )
    }

    // MARK: - Structured attachment merging on supervisor input notification

    func testSupervisorInputNotification_structuredAttachmentPaths_mergeAndDeduplicateInlinePaths() {
        let askCall = StepToolCall(
            createdAt: baseDate,
            name: ToolNames.askSupervisor,
            argumentsJSON: #"{"question":"Which files matter?"}"#
        )
        let answerText = "See these files.\n\n## Attached Files\n- docs/alpha.md\n"
        let answerMessage = LLMMessage(
            createdAt: baseDate.addingTimeInterval(5),
            role: .user,
            content: MessageSourceContext.supervisorAnswerPrefix + answerText,
            sourceRole: .supervisor,
            sourceContext: .supervisorAnswer
        )
        let step = makeStep(
            messages: [answerMessage],
            toolCalls: [askCall],
            supervisorAnswer: answerText,
            supervisorAnswerAttachmentPaths: ["docs/alpha.md", "docs/beta.md"]
        )

        let items = ActivityFeedBuilder.buildTimelineItems(
            steps: [step],
            run: nil,
            stepArtifactContentCache: [:],
            debugModeEnabled: false,
            isStreaming: { _ in false }
        )
        let notifications = makeSupervisorInputNotifications(in: items)

        XCTAssertEqual(notifications.count, 1)
        XCTAssertEqual(notifications.first?.answer, "See these files.")
        XCTAssertEqual(notifications.first?.paths, ["docs/alpha.md", "docs/beta.md"])
    }

    func testSupervisorInputNotification_withoutInlinePaths_includesAllStructuredPaths() {
        let askCall = StepToolCall(
            createdAt: baseDate,
            name: ToolNames.askSupervisor,
            argumentsJSON: #"{"question":"Share logs?"}"#
        )
        let step = makeStep(
            toolCalls: [askCall],
            supervisorAnswer: "Attached below.",
            supervisorAnswerAttachmentPaths: ["logs/run.log", "logs/build.log"]
        )

        let items = ActivityFeedBuilder.buildTimelineItems(
            steps: [step],
            run: nil,
            stepArtifactContentCache: [:],
            debugModeEnabled: false,
            isStreaming: { _ in false }
        )
        let notifications = makeSupervisorInputNotifications(in: items)

        XCTAssertEqual(notifications.count, 1)
        XCTAssertEqual(notifications.first?.paths, ["logs/run.log", "logs/build.log"])
    }

    // MARK: - Probes

    func testImplicitStreamTargetProbe_runningStep_countsAndResetsExaminedMessages() {
        let firstMessage = LLMMessage(
            createdAt: baseDate,
            role: .assistant,
            content: "Working on step one"
        )
        let secondMessage = LLMMessage(
            createdAt: baseDate.addingTimeInterval(2),
            role: .assistant,
            content: "Working on step two"
        )
        let runningStep = makeStep(status: .running, messages: [firstMessage, secondMessage])

        ImplicitStreamTargetProbe._testResetExamined()
        _ = ActivityFeedBuilder.buildTimeline(
            input: ActivityFeedBuilder.TimelineInput(
                steps: [runningStep],
                run: nil,
                stepArtifactContentCache: [:],
                debugModeEnabled: false
            ),
            isStreaming: { _ in false }
        )

        XCTAssertEqual(ImplicitStreamTargetProbe._testExamined(), 2)
        ImplicitStreamTargetProbe._testResetExamined()
        XCTAssertEqual(ImplicitStreamTargetProbe._testExamined(), 0)
    }

    func testThinkingResolverBuildProbe_countsAndResetsBuilds() {
        ThinkingResolverBuildProbe.reset()
        XCTAssertEqual(ThinkingResolverBuildProbe.builds(), 0)

        let message = LLMMessage(
            createdAt: baseDate,
            role: .assistant,
            content: "Answer",
            thinking: "Draft thought"
        )
        let resolver = ThinkingResolver(conversation: [message])

        XCTAssertEqual(resolver.thinking(atOrBefore: baseDate), "Draft thought")
        XCTAssertEqual(ThinkingResolverBuildProbe.builds(), 1)
        ThinkingResolverBuildProbe.reset()
        XCTAssertEqual(ThinkingResolverBuildProbe.builds(), 0)
    }

    // MARK: - Transcript renderer inquiry note

    func testConversationTranscriptRenderer_answeredInquiryWithNote_includesNoteLine() {
        let question = SupervisorInquiryQuestion(
            id: "choice",
            prompt: "Choose rollout pace",
            kind: .singleChoice,
            options: [
                SupervisorInquiryOption(id: "fast", label: "Fast"),
                SupervisorInquiryOption(id: "gradual", label: "Gradual"),
            ]
        )
        let inquiry = SupervisorInquiry(headline: "Rollout", questions: [question])
        let answer = SupervisorInquiryAnswer(
            byQuestionID: ["choice": .init(selectedOptionIDs: ["gradual"])],
            note: "Coordinate with release team first."
        )
        let item = TeamActivityTimelineItem.notification(
            stepID: Role.softwareEngineer.baseID,
            role: .softwareEngineer,
            type: .supervisorInput(
                question: "Rollout",
                answer: "Gradual",
                answerAttachmentPaths: [],
                answerClippedTexts: [],
                toolCallID: UUID(),
                thinking: nil,
                wasAutoAnswered: false,
                inquiry: AnsweredInquiry(inquiry: inquiry, answer: answer)
            ),
            createdAt: baseDate,
            originTaskID: 0
        )

        let rendered = ConversationTranscriptRenderer.render(
            items: [ActivityFeedBuilder.TaggedItem(item: item, showSectionHeader: true, boundary: nil)],
            pending: [],
            teamRoles: [],
            isChatMode: false,
            generatedAt: baseDate
        )

        XCTAssertTrue(rendered.contains("note: Coordinate with release team first."))
        XCTAssertTrue(rendered.contains("Q1. Choose rollout pace"))
    }
}
