import XCTest

@testable import NanoTeams

/// Pins the escalation-answer durability contract in `ActivityFeedBuilder`:
/// a Supervisor answer to an escalation-style park (drift / refusal / parse /
/// thinking-loop caps — no `ask_supervisor` tool call) must stay visible in the
/// feed FOREVER, across re-parks; Autovisor `wait_for_events` idle parks bypass
/// `escalationCard` and render straight as Supervisor utterance bubbles.
///
/// Mechanism under test (`escalationCard(for:hasParkedAsk:ownedElsewhere:)` + the
/// chronological pairing-aware `.supervisorAnswer` suppression in `emitItems`):
/// - For real escalations, while `step.supervisorAnswer` is set (just answered),
///   the synthesized Q&A card owns the latest unpaired answer — its bubble is
///   suppressed so exactly ONE surface renders.
/// - For Autovisor `wait_for_events` idle parks (`idleParkQuestion`),
///   `escalationCard` returns `nil` so the message renders straight as a
///   Supervisor utterance bubble from the moment it is sent.
/// - When a RE-park clears `supervisorAnswer` (single-slot — see
///   `setNeedsSupervisorInput`), the card's gate fails and every unpaired
///   `.supervisorAnswer` message renders as a durable Supervisor bubble.
///   Pre-fix, the suppression was unconditional and the user's message
///   vanished from the UI entirely ("пропало сообщение после отправки
///   сообщения автовизору").
/// - Answers paired with real `ask_supervisor` tool calls (`msg.createdAt > call.createdAt`,
///   matching `StepExecution.activeAskCall`) render inside their ask cards only:
///   earlier pre-ask / interleaved `.supervisorAnswer` turns stay unpaired bubbles.
final class ActivityFeedBuilderEscalationAnswerTests: XCTestCase {

    override func setUp() {
        super.setUp()
        MonotonicClock.shared.reset()
    }

    // MARK: - Fixtures

    private func date(_ offset: TimeInterval) -> Date {
        Date(timeIntervalSince1970: 1_700_000_000 + offset)
    }

    private func makeMessage(
        role: LLMRole = .assistant,
        content: String,
        at timestamp: Date,
        sourceRole: Role? = nil,
        sourceContext: MessageSourceContext? = nil
    ) -> LLMMessage {
        LLMMessage(
            createdAt: timestamp,
            role: role,
            content: content,
            sourceRole: sourceRole,
            sourceContext: sourceContext
        )
    }

    private func makeAnswerMessage(_ text: String, at timestamp: Date) -> LLMMessage {
        // Mirrors StepMessagingService.answerSupervisorQuestion's append.
        makeMessage(
            role: .user,
            content: "\(MessageSourceContext.supervisorAnswerPrefix)\(text)",
            at: timestamp,
            sourceRole: .supervisor,
            sourceContext: .supervisorAnswer
        )
    }

    private func makeAskCall(question: String, at timestamp: Date) -> StepToolCall {
        StepToolCall(
            createdAt: timestamp,
            name: ToolNames.askSupervisor,
            argumentsJSON: #"{"question":"\#(question)"}"#
        )
    }

    private func makeStep(
        messages: [LLMMessage] = [],
        toolCalls: [StepToolCall] = [],
        status: StepStatus = .running,
        needsSupervisorInput: Bool = false,
        supervisorQuestion: String? = nil,
        supervisorAnswer: String? = nil
    ) -> StepExecution {
        StepExecution(
            id: Role.autovisor.baseID,
            role: .autovisor,
            title: "Autovisor Step",
            status: status,
            updatedAt: MonotonicClock.shared.now(),
            toolCalls: toolCalls,
            needsSupervisorInput: needsSupervisorInput,
            supervisorQuestion: supervisorQuestion,
            supervisorAnswer: supervisorAnswer,
            llmConversation: messages
        )
    }

    private func build(_ steps: [StepExecution]) -> [ActivityFeedBuilder.TaggedItem] {
        ActivityFeedBuilder.buildTimelineItems(
            steps: steps,
            run: nil,
            stepArtifactContentCache: [:],
            debugModeEnabled: false,
            isStreaming: { _ in false }
        )
    }

    private func answerBubbles(in items: [ActivityFeedBuilder.TaggedItem]) -> [LLMMessage] {
        items.compactMap {
            if case let .llmMessage(message, _, _, _) = $0.item,
               message.sourceContext == .supervisorAnswer {
                return message
            }
            return nil
        }
    }

    private func supervisorNotifications(
        in items: [ActivityFeedBuilder.TaggedItem]
    ) -> [(question: String, answer: String?)] {
        items.compactMap {
            if case let .notification(_, _, .supervisorInput(question, answer, _, _, _, _, _, _, _), _, _) = $0.item {
                return (question, answer)
            }
            return nil
        }
    }

    // MARK: - The reported bug: answer vanishes on re-park

    func testEscalationAnswer_survivesRePark_asSupervisorBubble() {
        // Park → answer → manager works → RE-parks. `setNeedsSupervisorInput`
        // cleared `supervisorAnswer` (single-slot), so the Q&A card's gate fails.
        // The answer must survive as a durable Supervisor bubble — pre-fix it
        // vanished from the feed entirely.
        let answer = makeAnswerMessage("Проверь задачу №5 и закрой её.", at: date(100))
        let step = makeStep(
            messages: [answer],
            toolCalls: [],                       // idle park = no ask_supervisor call
            status: .needsSupervisorInput,
            needsSupervisorInput: true,          // re-parked
            supervisorQuestion: AutovisorConstants.idleParkQuestion,
            supervisorAnswer: nil                // cleared by the re-park
        )

        let items = build([step])

        let bubbles = answerBubbles(in: items)
        XCTAssertEqual(bubbles.count, 1,
                       "the answered message must render as a durable Supervisor bubble after re-park")
        XCTAssertEqual(bubbles.first?.id, answer.id)
        XCTAssertEqual(bubbles.first?.displayContent, "Проверь задачу №5 и закрой её.",
                       "bubble text comes via displayContent (prefix stripped)")
        XCTAssertTrue(supervisorNotifications(in: items).isEmpty,
                      "no Q&A card while re-parked (supervisorAnswer is nil — gate fails); "
                          + "the ACTIVE question is owned by the composer, not emitItems")
    }

    func testEscalationAnswer_multipleCycles_allBubblesChronological() {
        // Two park → answer cycles, then a third re-park. BOTH answers must
        // remain visible (per-answer durability), in chronological order.
        let first = makeAnswerMessage("Сначала посмотри логи.", at: date(100))
        let second = makeAnswerMessage("Теперь запусти задачу.", at: date(300))
        let step = makeStep(
            messages: [first, second],
            toolCalls: [],
            status: .needsSupervisorInput,
            needsSupervisorInput: true,
            supervisorQuestion: AutovisorConstants.idleParkQuestion,
            supervisorAnswer: nil
        )

        let items = build([step])

        let bubbles = answerBubbles(in: items)
        XCTAssertEqual(bubbles.map(\.id), [first.id, second.id],
                       "every past cycle's answer survives, sorted by createdAt")
    }

    // MARK: - Card/bubble handoff (no double render)

    func testEscalationAnswer_justAnswered_cardOwnsAnswer_noDoubleRender() {
        // The "just answered, not yet re-parked" window on a REAL escalation park:
        // `supervisorAnswer` is still set, so the Q&A card renders — and the SAME answer
        // must not ALSO appear as a bubble (escalationCard is the shared gate).
        let answer = makeAnswerMessage("Займись рефакторингом.", at: date(100))
        let step = makeStep(
            messages: [answer],
            toolCalls: [],
            status: .running,
            needsSupervisorInput: false,
            supervisorQuestion: "Role Autovisor emitted 3 consecutive refusal messages. Please advise.",
            supervisorAnswer: "Займись рефакторингом."
        )

        let items = build([step])

        let notifications = supervisorNotifications(in: items)
        XCTAssertEqual(notifications.count, 1, "the Q&A card renders while its gate holds")
        XCTAssertEqual(notifications.first?.answer, "Займись рефакторингом.")
        XCTAssertTrue(answerBubbles(in: items).isEmpty,
                      "the card-owned answer must NOT double-render as a bubble")
    }

    func testEscalationAnswer_earlierCycleBubble_coexistsWithCardForLatest() {
        // Cycle 1 answered (re-parked over), cycle 2 just answered on a REAL escalation:
        // the card owns ONLY the latest answer; the earlier one stays a bubble.
        let first = makeAnswerMessage("Первый ответ.", at: date(100))
        let second = makeAnswerMessage("Второй ответ.", at: date(300))
        let step = makeStep(
            messages: [first, second],
            toolCalls: [],
            status: .running,
            needsSupervisorInput: false,
            supervisorQuestion: "Role Autovisor emitted 3 consecutive refusal messages. Please advise.",
            supervisorAnswer: "Второй ответ."
        )

        let items = build([step])

        XCTAssertEqual(answerBubbles(in: items).map(\.id), [first.id],
                       "only the card-owned (latest) answer is suppressed")
        XCTAssertEqual(supervisorNotifications(in: items).count, 1)
    }

    // MARK: - Autovisor idle park (wait_for_events): direct Supervisor bubble, never a Q&A card

    /// RED: remove `question != AutovisorConstants.idleParkQuestion` from `escalationCard`
    /// → a synthetic "Autovisor asked: Idle — waiting for events…" notification card renders
    /// alongside the `.supervisorMessage` bubble (double render).
    func testIdleParkMessage_justSent_rendersDirectlyAsSupervisorBubble_noEscalationCard() {
        let message = makeMessage(
            role: .user,
            content: MessageSourceContext.supervisorMessagePrefix + "что у меня дальше?",
            at: date(100),
            sourceRole: .supervisor,
            sourceContext: .supervisorMessage
        )
        let step = makeStep(
            messages: [message],
            toolCalls: [],
            status: .running,
            needsSupervisorInput: false,
            supervisorQuestion: AutovisorConstants.idleParkQuestion,
            supervisorAnswer: "что у меня дальше?"
        )

        let items = build([step])

        XCTAssertTrue(supervisorNotifications(in: items).isEmpty,
                      "idle park is not a question — must not synthesize an escalation Q&A card")
        let supervisorBubbles: [LLMMessage] = items.compactMap {
            if case let .llmMessage(message, _, _, _) = $0.item,
               message.sourceContext?.rendersAsSupervisorUtterance == true {
                return message
            }
            return nil
        }
        XCTAssertEqual(supervisorBubbles.map(\.id), [message.id])
        XCTAssertEqual(supervisorBubbles.first?.displayContent, "что у меня дальше?")
    }

    func testIdleParkLegacyAnswer_justAnswered_rendersDirectlyAsSupervisorBubble_noEscalationCard() {
        let legacyAnswer = makeAnswerMessage("что у меня дальше?", at: date(100))
        let step = makeStep(
            messages: [legacyAnswer],
            toolCalls: [],
            status: .running,
            needsSupervisorInput: false,
            supervisorQuestion: AutovisorConstants.idleParkQuestion,
            supervisorAnswer: "что у меня дальше?"
        )

        let items = build([step])

        XCTAssertTrue(supervisorNotifications(in: items).isEmpty)
        XCTAssertEqual(answerBubbles(in: items).map(\.id), [legacyAnswer.id])
    }

    func testIdleParkMessage_beforeAskSupervisorForm_doesNotStealFormAnswerSlot() {
        var task = NTMSTask(id: 1, title: "Autovisor", supervisorTask: "Assist")
        let initialStep = makeStep(
            messages: [],
            toolCalls: [],
            status: .needsSupervisorInput,
            needsSupervisorInput: true,
            supervisorQuestion: AutovisorConstants.idleParkQuestion,
            supervisorAnswer: nil
        )
        task.runs = [Run(id: 0, steps: [initialStep])]

        XCTAssertTrue(StepMessagingService.answerSupervisorQuestion(
            stepID: initialStep.id, answer: "что у меня дальше?", in: &task
        ))
        let formCall = StepToolCall(
            createdAt: MonotonicClock.shared.now(),
            name: ToolNames.askSupervisorForm,
            argumentsJSON: #"{"headline":"Какой календарь?"}"#
        )
        task.runs[0].steps[0].toolCalls.append(formCall)
        task.runs[0].steps[0].needsSupervisorInput = true
        task.runs[0].steps[0].status = .needsSupervisorInput
        task.runs[0].steps[0].supervisorQuestion = "Какой календарь?"
        task.runs[0].steps[0].supervisorAnswer = nil
        XCTAssertTrue(StepMessagingService.answerSupervisorQuestion(
            stepID: initialStep.id, answer: "Рабочий", in: &task
        ))

        let items = build([task.runs[0].steps[0]])

        let notifications = supervisorNotifications(in: items)
        XCTAssertEqual(notifications.count, 1)
        XCTAssertEqual(notifications.first?.question, "Какой календарь?")
        XCTAssertEqual(notifications.first?.answer, "Рабочий",
                       "idle-park chat message must not steal the later ask_supervisor_form answer slot")
        let chatBubbles: [String] = items.compactMap {
            if case let .llmMessage(message, _, _, _) = $0.item,
               message.sourceContext == .supervisorMessage {
                return message.displayContent
            }
            return nil
        }
        XCTAssertEqual(chatBubbles, ["что у меня дальше?"])
        XCTAssertTrue(answerBubbles(in: items).isEmpty)
    }

    func testLegacyIdleParkAnswer_beforeAskSupervisorForm_doesNotStealFormAnswerSlot() {
        let legacyIdle = makeAnswerMessage("что у меня дальше?", at: date(100))
        let formCall = StepToolCall(
            createdAt: date(200),
            name: ToolNames.askSupervisorForm,
            argumentsJSON: #"{"headline":"Какой календарь?"}"#
        )
        let formAnswer = makeAnswerMessage("Рабочий", at: date(250))
        let step = makeStep(
            messages: [legacyIdle, formAnswer],
            toolCalls: [formCall],
            status: .running,
            needsSupervisorInput: false,
            supervisorQuestion: "Какой календарь?",
            supervisorAnswer: "Рабочий"
        )

        let items = build([step])

        let notifications = supervisorNotifications(in: items)
        XCTAssertEqual(notifications.count, 1)
        XCTAssertEqual(notifications.first?.question, "Какой календарь?")
        XCTAssertEqual(notifications.first?.answer, "Рабочий",
                       "legacy pre-ask .supervisorAnswer must not steal a later ask_supervisor_form slot")
        XCTAssertEqual(answerBubbles(in: items).map(\.id), [legacyIdle.id],
                       "legacy pre-ask .supervisorAnswer must stay visible as its own bubble")
    }

    func testLegacyIdleParkAnswer_beforeUnansweredAskSupervisorForm_doesNotMarkFormAnswered() {
        let legacyIdle = makeAnswerMessage("что у меня дальше?", at: date(100))
        let formCall = StepToolCall(
            createdAt: date(200),
            name: ToolNames.askSupervisorForm,
            argumentsJSON: #"{"headline":"Какой календарь?"}"#
        )
        let step = makeStep(
            messages: [legacyIdle],
            toolCalls: [formCall],
            status: .needsSupervisorInput,
            needsSupervisorInput: true,
            supervisorQuestion: "Какой календарь?",
            supervisorAnswer: nil
        )

        // Read-only / historical board renders unanswered cards inline (`activeQuestionsRenderedElsewhere: false`).
        let items = ActivityFeedBuilder.buildTimelineItems(
            steps: [step],
            run: nil,
            stepArtifactContentCache: [:],
            debugModeEnabled: false,
            activeQuestionsRenderedElsewhere: false,
            isStreaming: { _ in false }
        )

        let notifications = supervisorNotifications(in: items)
        XCTAssertEqual(notifications.count, 1)
        XCTAssertNil(notifications.first?.answer,
                     "an earlier .supervisorAnswer must not mark a later unanswered form as answered")
        XCTAssertEqual(answerBubbles(in: items).map(\.id), [legacyIdle.id])
    }

    func testLegacyEscalationAnswer_betweenTwoAsks_staysUnpairedAndDoesNotShiftSecondAsk() {
        let ask1 = makeAskCall(question: "Q1?", at: date(100))
        let ans1 = makeAnswerMessage("A1", at: date(150))
        let escalation = makeAnswerMessage("Continue carefully", at: date(180))
        let ask2 = makeAskCall(question: "Q2?", at: date(200))
        let ans2 = makeAnswerMessage("A2", at: date(250))
        let step = makeStep(
            messages: [ans1, escalation, ans2],
            toolCalls: [ask1, ask2],
            status: .done,
            needsSupervisorInput: false,
            supervisorQuestion: "Q2?",
            supervisorAnswer: "A2"
        )

        let items = build([step])

        let notifications = supervisorNotifications(in: items)
        XCTAssertEqual(notifications.map(\.question), ["Q1?", "Q2?"])
        XCTAssertEqual(notifications.map(\.answer), ["A1", "A2"])
        XCTAssertEqual(answerBubbles(in: items).map(\.id), [escalation.id])
    }

    func testLegacyIdleParkAnswer_withNilSourceRole_resolvesDisplayRoleToSupervisor() {
        let legacyNilRole = makeMessage(
            role: .user,
            content: MessageSourceContext.supervisorAnswerPrefix + "что у меня дальше?",
            at: date(100),
            sourceRole: nil,
            sourceContext: .supervisorAnswer
        )
        let step = StepExecution(
            id: "eng",
            role: .softwareEngineer,
            title: "Engineer",
            status: .running,
            needsSupervisorInput: false,
            supervisorQuestion: AutovisorConstants.idleParkQuestion,
            supervisorAnswer: "что у меня дальше?",
            llmConversation: [legacyNilRole]
        )

        let items = build([step])

        let roles: [Role] = items.compactMap {
            if case let .llmMessage(message, role, _, _) = $0.item, message.id == legacyNilRole.id {
                return role
            }
            return nil
        }
        XCTAssertEqual(roles, [.supervisor],
                       "Supervisor-authored bubbles with nil legacy sourceRole must resolve to .supervisor, not step.role")

        let teamRole = TeamRoleDefinition(
            id: "eng",
            name: "Backend Engineer",
            prompt: "",
            toolIDs: [],
            usePlanningPhase: false,
            dependencies: RoleDependencies()
        )
        let transcript = ConversationTranscriptRenderer.render(
            items: items, pending: [], teamRoles: [teamRole], isChatMode: false, generatedAt: date(120)
        )
        XCTAssertTrue(transcript.contains("Supervisor (supervisor answer)"), transcript)
        XCTAssertFalse(transcript.contains("Backend Engineer (supervisor answer)"), transcript)
    }

    func testLegacyIdleParkAnswer_withStructuredAttachmentPaths_preservesAttachmentsWithoutLeakingToEarlierRound() {
        let legacyAnswer = makeAnswerMessage("Посмотри скрин", at: date(100))
        var legacyStep = makeStep(
            messages: [legacyAnswer],
            toolCalls: [],
            status: .running,
            needsSupervisorInput: false,
            supervisorQuestion: AutovisorConstants.idleParkQuestion,
            supervisorAnswer: "Посмотри скрин"
        )
        legacyStep.supervisorAnswerAttachmentPaths = [".nanoteams/tasks/1/attachments/shot.png"]

        let legacyItems = build([legacyStep])
        let emittedLegacy = answerBubbles(in: legacyItems)
        XCTAssertEqual(emittedLegacy.count, 1)
        let parsedLegacy = ActivityFeedBuilder.stripAttachedFiles(from: emittedLegacy[0].displayContent)
        XCTAssertEqual(parsedLegacy.text, "Посмотри скрин")
        XCTAssertEqual(parsedLegacy.paths, [".nanoteams/tasks/1/attachments/shot.png"])

        // When the legacy message already embeds one path, only missing structured paths append
        // without duplicating the header or existing entry.
        let partialLegacy = makeAnswerMessage(
            "Два файла\n\n## Attached Files\n- .nanoteams/tasks/1/attachments/a.png",
            at: date(150)
        )
        var partialStep = makeStep(
            messages: [partialLegacy],
            toolCalls: [],
            status: .running,
            needsSupervisorInput: false,
            supervisorQuestion: AutovisorConstants.idleParkQuestion,
            supervisorAnswer: "Два файла"
        )
        partialStep.supervisorAnswerAttachmentPaths = [
            ".nanoteams/tasks/1/attachments/a.png",
            ".nanoteams/tasks/1/attachments/b.png",
        ]
        let parsedPartial = ActivityFeedBuilder.stripAttachedFiles(
            from: answerBubbles(in: build([partialStep]))[0].displayContent
        )
        XCTAssertEqual(parsedPartial.text, "Два файла")
        XCTAssertEqual(parsedPartial.paths, [
            ".nanoteams/tasks/1/attachments/a.png",
            ".nanoteams/tasks/1/attachments/b.png",
        ])

        // When a newer `.supervisorMessage` round already owns the attachment paths,
        // the earlier legacy `.supervisorAnswer` must NOT inherit them.
        let newerMessage = makeMessage(
            role: .user,
            content: MessageSourceContext.supervisorMessagePrefix
                + "Новый скрин\n\n## Attached Files\n- .nanoteams/tasks/1/attachments/new.png",
            at: date(200),
            sourceRole: .supervisor,
            sourceContext: .supervisorMessage
        )
        var mixedStep = makeStep(
            messages: [legacyAnswer, newerMessage],
            toolCalls: [],
            status: .running,
            needsSupervisorInput: false,
            supervisorQuestion: AutovisorConstants.idleParkQuestion,
            supervisorAnswer: "Новый скрин"
        )
        mixedStep.supervisorAnswerAttachmentPaths = [".nanoteams/tasks/1/attachments/new.png"]

        let mixedItems = build([mixedStep])
        let oldBubbles = answerBubbles(in: mixedItems)
        XCTAssertEqual(oldBubbles.count, 1)
        XCTAssertTrue(ActivityFeedBuilder.stripAttachedFiles(from: oldBubbles[0].displayContent).paths.isEmpty)
    }

    // MARK: - Normal ask_supervisor path: zero change

    func testAskPath_pairedAnswers_stillSuppressed() {
        let ask1 = makeAskCall(question: "Q1?", at: date(100))
        let answer1 = makeAnswerMessage("A1", at: date(150))
        let ask2 = makeAskCall(question: "Q2?", at: date(200))
        let answer2 = makeAnswerMessage("A2", at: date(250))
        let step = makeStep(
            messages: [answer1, answer2],
            toolCalls: [ask1, ask2],
            status: .running,
            needsSupervisorInput: false,
            supervisorAnswer: "A2"
        )

        let items = build([step])

        XCTAssertTrue(answerBubbles(in: items).isEmpty,
                      "answers paired with ask_supervisor calls render only inside their Q&A cards")
        XCTAssertEqual(supervisorNotifications(in: items).map(\.answer), ["A1", "A2"])
    }

    func testAskPath_thenEscalationAnswer_excessAnswerRendersAsBubble() {
        // Mixed step: one real ask call, then an escalation park answered later.
        // The first answer pairs with the ask call (card); the excess answer is
        // unpaired — pre-fix it was suppressed with NO rendering surface at all
        // (the escalation card requires askCalls.isEmpty).
        let ask = makeAskCall(question: "Q1?", at: date(100))
        let paired = makeAnswerMessage("A1", at: date(150))
        let escalation = makeAnswerMessage("Ответ на эскалацию", at: date(300))
        let step = makeStep(
            messages: [paired, escalation],
            toolCalls: [ask],
            status: .running,
            needsSupervisorInput: false,
            supervisorQuestion: "Escalated: please advise.",
            supervisorAnswer: nil               // re-park already cleared it
        )

        let items = build([step])

        XCTAssertEqual(answerBubbles(in: items).map(\.id), [escalation.id],
                       "the unpaired (escalation) answer renders as a bubble; the paired one stays in its card")
        XCTAssertEqual(supervisorNotifications(in: items).count, 1,
                       "exactly the ask-call Q&A card — the escalation card requires askCalls.isEmpty")
    }

    // MARK: - Legacy + degenerate corners

    func testLegacyEscalation_noAnswerMessage_cardStillRenders() {
        // task.json persisted before `answerSupervisorQuestion` started appending
        // the `.supervisorAnswer` message: card falls back to `step.supervisorAnswer`.
        let step = makeStep(
            messages: [],
            toolCalls: [],
            status: .running,
            needsSupervisorInput: false,
            supervisorQuestion: "Legacy question?",
            supervisorAnswer: "Legacy answer"
        )

        let items = build([step])

        let notifications = supervisorNotifications(in: items)
        XCTAssertEqual(notifications.count, 1, "legacy data keeps the pre-append card behavior")
        XCTAssertEqual(notifications.first?.answer, "Legacy answer")
        XCTAssertTrue(answerBubbles(in: items).isEmpty)
    }

    func testEmptyAnswer_nothingRendered() {
        // An empty answer skips the message append AND normalizes
        // `supervisorAnswer` to nil — no card, no bubble.
        let step = makeStep(
            messages: [],
            toolCalls: [],
            status: .running,
            needsSupervisorInput: false,
            supervisorQuestion: "Question?",
            supervisorAnswer: nil
        )

        let items = build([step])

        XCTAssertTrue(supervisorNotifications(in: items).isEmpty)
        XCTAssertTrue(answerBubbles(in: items).isEmpty)
    }

    func testDebugMode_rendersEveryAnswerMessage_unchangedContract() {
        // Debug mode bypasses ALL user-message suppression (pre-existing
        // contract) — paired and card-owned answers alike render raw.
        let ask = makeAskCall(question: "Q1?", at: date(100))
        let paired = makeAnswerMessage("A1", at: date(150))
        let step = makeStep(
            messages: [paired],
            toolCalls: [ask],
            status: .running,
            needsSupervisorInput: false,
            supervisorAnswer: "A1"
        )

        let items = ActivityFeedBuilder.buildTimelineItems(
            steps: [step],
            run: nil,
            stepArtifactContentCache: [:],
            debugModeEnabled: true,
            isStreaming: { _ in false }
        )

        XCTAssertEqual(answerBubbles(in: items).count, 1,
                       "debug mode renders the raw conversation, suppression off")
    }
}
