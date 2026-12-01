import XCTest

@testable import NanoTeams

/// The app's notices to the PERSON (`MessageSourceContext.personNotice` — today the role-override
/// pre-flight's two notes, which name an address) reach the person and never a model (DEBTS
/// D-B42): every reader that hands a model the display record drops them, and the pre-flight tags
/// each note by its reader.
final class PersonNoticeReadersTests: XCTestCase {

    private let address = "http://127.0.0.1:1234"

    private func notice(_ text: String) -> LLMMessage {
        LLMMessage(role: .system, content: text, sourceContext: .personNotice)
    }

    private var fallbackNote: String { LLMExecutionService.preflightFallbackNote(baseURL: address) }

    // MARK: - The classification

    /// The full table, so a context added later is classified on purpose: the four the app writes
    /// for the person alone are dropped by both model readers; everything else was sent.
    func testIsForThePersonOnly_table() {
        let personOnly: Set<MessageSourceContext> = [.serverError, .compaction, .toolAcknowledgement, .personNotice]
        XCTAssertGreaterThanOrEqual(MessageSourceContext.allCases.count, 18, "anti-vacuum")
        for context in MessageSourceContext.allCases {
            XCTAssertEqual(context.isForThePersonOnly, personOnly.contains(context), "\(context)")
        }
    }

    /// A notice is not news a model reacts to, nor an answer to a park.
    func testAPersonNotice_isNeitherAnInformationBoundaryNorAnAnswer() {
        XCTAssertFalse(MessageSourceContext.personNotice.carriesUnsolicitedInformation)
        XCTAssertFalse(MessageSourceContext.personNotice.resolvesSupervisorAsk)
        XCTAssertFalse(MessageSourceContext.personNotice.rendersAsSupervisorUtterance)
        XCTAssertFalse(MessageSourceContext.personNotice.mayEmbedAttachmentMarkers)
        XCTAssertEqual(MessageSourceContext.personNotice.displayLabel, "notice")
    }

    // MARK: - The readers that hand a model the display record

    /// The degraded replay drops the notice — the address with it — and keeps what the model
    /// was sent around it.
    /// RED: take `.personNotice` out of `isForThePersonOnly` → the replay carries the address.
    func testTheDegradedReplay_dropsTheNotice() {
        let rebuilt = ConversationReplay.rebuildFromDisplayRecord([
            LLMMessage(role: .system, content: "System"),
            notice(fallbackNote),
            LLMMessage(role: .user, content: "Task"),
            LLMMessage(role: .assistant, content: "Done."),
        ])
        XCTAssertEqual(rebuilt.map(\.content), ["System", "Task", "Done."])
        XCTAssertFalse(rebuilt.contains { ($0.content ?? "").contains(address) })
    }

    /// A record holding nothing but the notice resumes as a fresh step.
    func testARecordOfOnlyTheNotice_resumesFresh() {
        var step = StepExecution(id: "r", role: .softwareEngineer, title: "x")
        step.llmConversation = [notice(fallbackNote)]
        XCTAssertNil(ConversationReplay.resume(from: step))
    }

    /// The delegated Supervisor exchange seeds a model from the same record: it drops every turn
    /// the app wrote for the person — the notice, a retry note, the compaction record — and keeps
    /// the rest, the delegation pairs included.
    /// RED: drop the `isForThePersonOnly` filter from `buildSeed` → the seed carries the address.
    @MainActor
    func testTheDelegatedExchangeSeed_dropsWhatIsForThePersonOnly() async {
        var step = StepExecution(id: "r", role: .softwareEngineer, title: "x")
        step.llmConversation = [
            LLMMessage(role: .system, content: "System"),
            notice(fallbackNote),
            LLMMessage(role: .assistant, content: "LLM server error (attempt 2/3)", sourceContext: .serverError),
            LLMMessage(role: .user, content: "Compacted 9000 → 2000 tokens", sourceContext: .compaction),
            LLMMessage(role: .user, content: "Child asks", sourceContext: .delegatedQuestion),
            LLMMessage(role: .assistant, content: "Answer"),
        ]
        let seed = DelegatedSupervisorAnswerService.buildSeed(
            step: step, questionTurn: ChatMessage(role: .user, content: "q"))
        XCTAssertEqual(seed.map(\.content), ["System", "Child asks", "Answer", "q"])
    }

    // MARK: - Notes an earlier build wrote untagged

    /// The two notes as builds before 2026-11-30 wrote them: `.system`, no source context — and
    /// the invalid-address note with its old second sentence.
    private var legacyNotes: [LLMMessage] {
        [
            LLMMessage(role: .system, content: "LLM server (\(address)) unavailable, using default."),
            LLMMessage(
                role: .system,
                content: "LLM override URL is invalid: htp:/x. "
                    + "This role is running against a misconfigured endpoint; only the supervisor can correct it."),
        ]
    }

    /// The degraded replay reads exactly the steps persisted before the wire transcript, which is
    /// where untagged notes live.
    ///
    /// RED: read `message.sourceContext?.isForThePersonOnly == true` alone in
    /// `rebuildFromDisplayRecord` → both legacy notes, the address with them, are replayed.
    func testTheDegradedReplay_dropsTheNotesAnEarlierBuildWroteUntagged() {
        let rebuilt = ConversationReplay.rebuildFromDisplayRecord(
            [LLMMessage(role: .system, content: "System")] + legacyNotes
                + [LLMMessage(role: .user, content: "Task")])
        XCTAssertEqual(rebuilt.map(\.content), ["System", "Task"])
    }

    @MainActor
    func testTheDelegatedExchangeSeed_dropsTheNotesAnEarlierBuildWroteUntagged() async {
        var step = StepExecution(id: "r", role: .softwareEngineer, title: "x")
        step.llmConversation = [LLMMessage(role: .system, content: "System")] + legacyNotes
        let seed = DelegatedSupervisorAnswerService.buildSeed(
            step: step, questionTurn: ChatMessage(role: .user, content: "q"))
        XCTAssertEqual(seed.map(\.content), ["System", "q"])
    }

    /// Recognition is by the pre-flight's own words on an untagged SYSTEM turn — nothing else:
    /// the model's credential note (untagged, other words) stays, and a person or a model who
    /// happens to type the same words is not the app's note.
    func testRecognition_isNarrow() {
        let kept: [LLMMessage] = [
            LLMMessage(role: .system, content: LLMAuthErrorClassifier.modelFacingMessage(forStatus: 401)),
            LLMMessage(role: .user, content: "LLM server (x) unavailable, using default."),
            LLMMessage(role: .assistant, content: "LLM override URL is invalid: I think."),
            LLMMessage(role: .system, content: "LLM server (x) is fine."),
            LLMMessage(
                role: .system, content: "LLM server (x) unavailable, using default.",
                sourceContext: .supervisorMessage),
        ]
        XCTAssertFalse(kept.contains { $0.isForThePersonOnly }, "\(kept.filter(\.isForThePersonOnly).map(\.content))")
        XCTAssertTrue(legacyNotes.allSatisfy(\.isForThePersonOnly))
        XCTAssertTrue(notice(fallbackNote).isForThePersonOnly)
    }

    /// The builders and the recogniser read one set of words: what this build writes is
    /// recognised too.
    func testTodaysNotes_areRecognisedByTheirWords() {
        XCTAssertTrue(LLMExecutionService.isPreflightNoteText(fallbackNote))
        XCTAssertTrue(LLMExecutionService.isPreflightNoteText(
            LLMExecutionService.preflightInvalidURLNote(baseURL: "htp:/x")))
    }

    // MARK: - The pre-flight tags each note by its reader

    private final class Session: NetworkSession, @unchecked Sendable {
        var status: Int?
        func sessionData(for request: URLRequest) async throws -> (Data, URLResponse) {
            guard let status else { throw URLError(.cannotConnectToHost) }
            return (Data(), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
        func sessionBytes(for request: URLRequest) async throws -> (URLSession.AsyncBytes, URLResponse) {
            fatalError("not used")
        }
    }

    private actor Notes {
        private(set) var all: [LLMExecutionService.PreflightNote] = []
        func add(_ note: LLMExecutionService.PreflightNote) { all.append(note) }
    }

    private func notes(overrideURL: String, status: Int?) async -> [LLMExecutionService.PreflightNote] {
        let session = Session()
        session.status = status
        let notes = Notes()
        _ = await LLMExecutionService.preflightDecision(
            effectiveConfig: LLMConfig(provider: .lmStudio, baseURLString: overrideURL, modelName: "o"),
            globalConfig: LLMConfig(provider: .lmStudio, baseURLString: "http://g:1234", modelName: "g"),
            session: session, resolver: StubLLMTokenResolver([:]),
            appendNote: { await notes.add($0) })
        return await notes.all
    }

    /// The two notes that name the address are the person's; the credential note — which names
    /// none and which the degraded replay keeps — is the model's.
    /// RED: write the fallback note `.forTheModel` → it persists untagged and the replay reads it.
    func testThePreflight_tagsEachNoteByItsReader() async {
        let unreachable = await notes(overrideURL: "http://override:9999", status: nil)
        XCTAssertEqual(unreachable, [.forThePerson("LLM server (http://override:9999) unavailable, using default.")])
        XCTAssertEqual(unreachable.first?.sourceContext, .personNotice)

        // An empty address is the one `URL(string:)` refuses on every OS this app runs on.
        let invalid = await notes(overrideURL: "", status: nil)
        XCTAssertEqual(invalid, [.forThePerson(LLMExecutionService.preflightInvalidURLNote(baseURL: ""))])
        let text = LLMExecutionService.preflightInvalidURLNote(baseURL: "not a url")
        XCTAssertTrue(text.hasPrefix("LLM override URL is invalid: not a url."), text)
        XCTAssertTrue(text.contains("the role's LLM tab"), text)
        XCTAssertFalse(text.contains("supervisor"), "written to the person, not about them: \(text)")

        let auth = await notes(overrideURL: "http://override:9999", status: 401)
        XCTAssertEqual(auth, [.forTheModel(LLMAuthErrorClassifier.modelFacingMessage(forStatus: 401))])
        XCTAssertNil(auth.first?.sourceContext)
    }

    /// The notes are no longer model-read anywhere, so they are no longer registered runtime
    /// prompts: a registry row would claim a model reads them.
    @MainActor
    func testTheNotes_areNotRegisteredRuntimePrompts() async {
        let names = RuntimePromptRegistry.entries.map(\.name)
        XCTAssertFalse(names.contains { $0.contains("preflightFallbackNote") || $0.contains("preflightInvalidURLNote") })
        XCTAssertTrue(names.contains("LLMAuthErrorClassifier.modelFacingMessage/401"), "anti-vacuum: the model's note stays")
    }
}
