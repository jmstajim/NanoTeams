import XCTest

@testable import NanoTeams

/// Four one-shot LLM services that read only `contentDelta`, and one that read the
/// reasoning channel and then threw it away.
///
/// A reasoning model routes its entire reply through `reasoning_content` and leaves
/// `content` empty, and nothing merges the two on the way in — `SSEEventParser` maps
/// `reasoning.delta` to `.thinkingDelta`, and both parsers' `ThinkTagSplitter` actively pull
/// inline `<think>` OUT of content. So each of these services did not see a degraded
/// answer; it saw no answer, and reported that as the model's fault:
///
/// - the work-folder summary became "Model returned no usable context. Try a more
///   descriptive prompt" — advice about a prompt that had just worked;
/// - the image analysis became `{"ok":true,…,"analysis":""}`;
/// - the generated team became "AI did not return a team configuration";
/// - the delegated Supervisor's decision became "(no answer provided)", delivered to a
///   whole child team as the Supervisor speaking;
/// - the meeting turn became a blank line every later speaker had to read.
final class OneShotReasoningChannelCoverageTests: XCTestCase {

    // MARK: - Doubles

    /// Emits `thinking` on the reasoning channel and `content` on the visible one.
    private final class ScriptedClient: LLMClient, @unchecked Sendable {
        var content = ""
        var thinking = ""
        /// What the SECOND call answers on the content channel — the judges' retry turn.
        var contentOnSecondCall: String?
        /// The stop reason the server states after the reply, when it states one.
        var doneReason: String?
        private(set) var calls = 0
        private(set) var lastMessages: [ChatMessage] = []

        func streamChat(
            config: LLMConfig, messages: [ChatMessage], tools: [ToolSchema],
            logger: NetworkLogger?, stepID: String?, roleName: String?
        ) -> AsyncThrowingStream<StreamEvent, Error> {
            calls += 1
            lastMessages = messages
            let content = calls >= 2 ? (contentOnSecondCall ?? self.content) : self.content
            let thinking = self.thinking
            let doneReason = self.doneReason
            return AsyncThrowingStream { continuation in
                if !thinking.isEmpty { continuation.yield(StreamEvent(thinkingDelta: thinking)) }
                if !content.isEmpty { continuation.yield(StreamEvent(contentDelta: content)) }
                if let doneReason { continuation.yield(StreamEvent(serverDoneReason: doneReason)) }
                continuation.finish()
            }
        }

        func fetchModels(config: LLMConfig, visionOnly: Bool) async throws -> [LLMModelInfo] { [] }
    }

    private var client: ScriptedClient!
    private var tempDir: URL!

    private let config = LLMConfig(
        provider: .lmStudio, baseURLString: "http://x", modelName: "m")

    override func setUp() {
        super.setUp()
        MonotonicClock.shared.reset()
        client = ScriptedClient()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("nt-oneshot-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(
            at: tempDir, withIntermediateDirectories: true)
        try? "let x = 1".write(
            to: tempDir.appendingPathComponent("Main.swift"), atomically: true, encoding: .utf8)
    }

    override func tearDown() {
        if let tempDir { try? FileManager.default.removeItem(at: tempDir) }
        tempDir = nil
        client = nil
        super.tearDown()
    }

    // MARK: - Work folder context

    /// RED: drop the `thinkingDelta` accumulation in `WorkFolderContextService.stream` →
    /// this returns nil, and the orchestrator's `.emptyOutput` arm tells the user "Model
    /// returned no usable context. Try a more descriptive prompt or check that your LLM is
    /// responding" about a model that just answered.
    func testWorkFolderContext_reasoningOnlyReply_isUsed() async throws {
        client.thinking = "A Swift package with one source file."

        let context = try await WorkFolderContextService(client: client)
            .generate(workFolderRoot: tempDir, config: config)

        XCTAssertEqual(context, "A Swift package with one source file.")
    }

    /// RED: remove the `ModelTokenCleaner.clean` from `WorkFolderContextService.stream` →
    /// the envelope survives.
    ///
    /// This is the one site in the cluster with NO downstream cleaner: the value travels
    /// `WorkFolderManagementService` → `generateWorkFolderContext` →
    /// `updateWorkFolderContext` (which only trims) → `mutateWorkFolder` and lands in
    /// `settings.context`, which `PromptBuilder.buildWorkFolderContextMessage` renders into
    /// the system prompt of EVERY role on EVERY request — segment 0, where a stray token
    /// would sit for the life of the work folder.
    func testWorkFolderContext_stripsModelTokens() async throws {
        client.content = "<|channel|>final<|message|>A Swift package.<|end|>"

        let context = try await WorkFolderContextService(client: client)
            .generate(workFolderRoot: tempDir, config: config)

        XCTAssertEqual(context, "A Swift package.")
        XCTAssertFalse(context?.contains("<|") ?? true, context ?? "nil")
    }

    /// Both channels silent is a genuinely empty result, and `nil` — which routes to the
    /// generic info banner — is the right outcome there. Without this the fix above could
    /// degenerate into "always return something".
    func testWorkFolderContext_bothChannelsEmpty_stillReturnsNil() async throws {
        let context = try await WorkFolderContextService(client: client)
            .generate(workFolderRoot: tempDir, config: config)
        XCTAssertNil(context)
    }

    // MARK: - Vision

    /// RED: drop the `thinkingDelta` accumulation in `VisionAnalysisService.analyze` →
    /// this returns "".
    func testVision_reasoningOnlyReply_isUsed() async throws {
        client.thinking = "A login form with two text fields."

        let analysis = try await VisionAnalysisService.analyze(
            prompt: "what is this?", imageBase64: "AAAA", mimeType: "image/png",
            config: config, client: client)

        XCTAssertEqual(analysis, "A login form with two text fields.")
    }

    /// The service still returns "" when BOTH channels are silent — that is the input
    /// `+Vision` is contractually required to turn into an error rather than an empty
    /// success, and the assertion below is what keeps the two halves honest.
    func testVision_bothChannelsEmpty_returnsEmpty() async throws {
        let analysis = try await VisionAnalysisService.analyze(
            prompt: "what is this?", imageBase64: "AAAA", mimeType: "image/png",
            config: config, client: client)
        XCTAssertTrue(analysis.isEmpty)
    }

    // MARK: - Team generation

    /// RED: revert `parseSource()` to `fullContent` at the Harmony path → the envelope is
    /// invisible, no path sets `lastArgumentsJSON`, and the outcome is
    /// `GenerationError.noResponse`.
    ///
    /// The second assertion is the expensive half: `generate`'s ONE corrective retry is
    /// gated on `lastArgumentsJSON != nil`, so a reasoning-channel envelope did not merely
    /// fail — it failed in the one shape that also suppresses the retry built to rescue it.
    func testTeamGeneration_harmonyEnvelopeInTheReasoningChannel_isParsed() async {
        let teamConfig = """
        {"name":"Duo","roles":[{"name":"Engineer","prompt":"Build it",\
        "produces_artifacts":["Notes"],"requires_artifacts":["Supervisor Task"],\
        "tools":["read_file"]}],"supervisor_requires":["Notes"]}
        """
        let escaped = teamConfig
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        // The envelope shape `TeamGenerationServiceTests` already pins as one a real model
        // emits, moved verbatim onto the reasoning channel.
        client.thinking = "<|channel|>final <|constrain|>create_team<|message|>"
            + "{\"name\":\"create_team\",\"arguments\":{\"team_config\":\"\(escaped)\"}}"

        let outcome = await TeamGenerationService.generateWithDiagnostics(
            taskDescription: "build a thing", config: config, client: client)

        guard case .success(let build) = outcome.result else {
            return XCTFail("expected a parsed team, got \(outcome.result)")
        }
        XCTAssertEqual(build.team.name, "Duo")
        XCTAssertEqual(outcome.diagnostics.parsingPath, .harmony)
        XCTAssertNotNil(
            outcome.diagnostics.lastArgumentsJSON,
            "the corrective retry is gated on this being non-nil")
    }

    /// RED: revert `parseSource()` to `fullContent` at the JSON-extract path → `nil`
    /// path and `noResponse`.
    func testTeamGeneration_bareJSONInTheReasoningChannel_isParsed() async {
        client.thinking = """
        Here is the team:
        {"name":"Solo","roles":[{"name":"Engineer","prompt":"Build it",\
        "produces_artifacts":["Notes"],"requires_artifacts":["Supervisor Task"],\
        "tools":["read_file"]}],"supervisor_requires":["Notes"]}
        """

        let outcome = await TeamGenerationService.generateWithDiagnostics(
            taskDescription: "build a thing", config: config, client: client)

        guard case .success(let build) = outcome.result else {
            return XCTFail("expected a parsed team, got \(outcome.result)")
        }
        XCTAssertEqual(build.team.name, "Solo")
        XCTAssertEqual(outcome.diagnostics.parsingPath, .jsonExtract)
    }

    /// RED: revert the three `diagnostics.rawContent = parseSource()` assignments to
    /// `fullContent` → this is "".
    ///
    /// `rawContent` has exactly one reader — the `create_team` trainer's
    /// `rawContentPreview`/`rawContentLength`, i.e. the audit loop that exists to diagnose
    /// failed generations. Recording "" for a model that produced a full config is the
    /// misdiagnosis this whole wave is about, reproduced inside the diagnostics.
    func testTeamGeneration_diagnosticsRecordWhatTheParserActuallyRead() async {
        client.thinking = "not a config at all"

        let outcome = await TeamGenerationService.generateWithDiagnostics(
            taskDescription: "build a thing", config: config, client: client)

        XCTAssertEqual(outcome.diagnostics.rawContent, "not a config at all")
    }

    /// Content still wins when both channels speak — a model that thinks out loud and then
    /// emits the real call must not have its deliberation parsed instead.
    func testTeamGeneration_contentWins_whenBothChannelsSpeak() async {
        client.thinking = """
        {"name":"WRONG","roles":[{"name":"Engineer","prompt":"x",\
        "produces_artifacts":["Notes"],"requires_artifacts":["Supervisor Task"],\
        "tools":["read_file"]}],"supervisor_requires":["Notes"]}
        """
        client.content = """
        {"name":"RIGHT","roles":[{"name":"Engineer","prompt":"x",\
        "produces_artifacts":["Notes"],"requires_artifacts":["Supervisor Task"],\
        "tools":["read_file"]}],"supervisor_requires":["Notes"]}
        """

        let outcome = await TeamGenerationService.generateWithDiagnostics(
            taskDescription: "build a thing", config: config, client: client)

        guard case .success(let build) = outcome.result else {
            return XCTFail("expected a parsed team, got \(outcome.result)")
        }
        XCTAssertEqual(build.team.name, "RIGHT")
    }

    // MARK: - Prompt improvement and the bash advisory

    /// The tenth consumer of the shape: `improve` accumulated `contentDelta` alone and
    /// returned `""` for a reasoning model's whole rewrite (2026-09-07).
    func testPromptImprovement_rewriteOnlyInTheReasoningChannel_isHonoured() async throws {
        client.thinking = "Rewrite: build a calculator with a history view."

        let improved = try await PromptImprovementService.improve(
            prompt: "calc app", config: config, client: client)

        XCTAssertEqual(improved, "Rewrite: build a calculator with a history view.")
    }

    func testPromptImprovement_contentWins_overTheReasoningChannel() async throws {
        client.content = "Visible rewrite."
        client.thinking = "Discarded deliberation."

        let improved = try await PromptImprovementService.improve(
            prompt: "calc app", config: config, client: client)

        XCTAssertEqual(improved, "Visible rewrite.")
    }

    func testBashExplain_descriptionOnlyInTheReasoningChannel_isHonoured() async {
        client.thinking = "Lists the files. It looks safe."

        let text = await BashExplainService.explain(
            command: "ls", workingDirectory: nil, policy: BashPolicy(), config: config, client: client)

        XCTAssertEqual(text, "Lists the files. It looks safe.")
    }

    // MARK: - The two judges

    /// The reasoning channel is asymmetric for a GATE (playbook R2.3.6, decided 2026-09-07):
    /// a `DENY` found only there is honoured, an `OK` found only there is not a verdict —
    /// the judge asks once more for the object in its visible reply and denies when that
    /// reply is empty again. Until then both judges promoted the channel symmetrically, and
    /// a reasoning model could mint an allow from the channel the prompt tells it to keep
    /// private.
    func testBashJudge_allowOnlyInTheReasoningChannel_isNotAVerdict_andIsDeniedAfterOneRetry() async throws {
        client.thinking = #"{"decision":"OK","reason":"read only"}"#

        let ruling = await BashJudgeService.judge(
            command: "ls", workingDirectory: nil,
            policy: BashPolicy(mode: .auto, restrictionLevel: .standard),
            config: config, client: client)

        let decision = try XCTUnwrap(ruling.decision, "the judge ruled — no cancellation here")

        XCTAssertFalse(decision.allowed, "got: \(decision.reason)")
        XCTAssertEqual(decision.reason, JudgeReplyChannelPolicy.reasoningOnlyAllowReason)
        XCTAssertEqual(client.calls, 2, "one retry asking for the visible object, then deny")
    }

    func testBashJudge_denyOnlyInTheReasoningChannel_isHonoured_withoutARetry() async throws {
        client.thinking = #"{"decision":"DENY","reason":"deletes files"}"#

        let ruling = await BashJudgeService.judge(
            command: "rm -rf x", workingDirectory: nil,
            policy: BashPolicy(mode: .auto, restrictionLevel: .standard),
            config: config, client: client)

        let decision = try XCTUnwrap(ruling.decision, "the judge ruled — no cancellation here")

        XCTAssertFalse(decision.allowed)
        XCTAssertEqual(decision.reason, "deletes files")
        XCTAssertEqual(client.calls, 1, "a fail-closed answer needs no second attempt")
    }

    func testBashJudge_retryThatMovesTheAllowIntoContent_isHonoured() async throws {
        client.thinking = #"{"decision":"OK","reason":"read only"}"#
        client.contentOnSecondCall = #"{"decision":"OK","reason":"read only"}"#

        let ruling = await BashJudgeService.judge(
            command: "ls", workingDirectory: nil,
            policy: BashPolicy(mode: .auto, restrictionLevel: .standard),
            config: config, client: client)

        let decision = try XCTUnwrap(ruling.decision, "the judge ruled — no cancellation here")

        XCTAssertTrue(decision.allowed, "got: \(decision.reason)")
        XCTAssertEqual(client.calls, 2)
        XCTAssertEqual(client.lastMessages.last?.content, JudgeReplyChannelPolicy.retryInstruction,
                       "the retry turn carries exactly the one instruction")
    }

    /// RED: swap `content:` and `reasoning:` at the `BashJudgeService` call site → the
    /// discarded deliberation overrides the actual verdict and this ALLOWS.
    ///
    /// The seam's own tests pin the rule; this pins that the judge hands it the two
    /// channels the right way round — a one-word mutation nothing else would catch, and
    /// the one direction where being wrong turns a DENY into an ALLOW.
    func testBashJudge_contentVerdictWins_overAReasoningChannelSecondGuess() async throws {
        client.content = #"{"decision":"DENY","reason":"deletes files"}"#
        client.thinking = #"{"decision":"OK"}"#

        let ruling = await BashJudgeService.judge(
            command: "rm -rf /", workingDirectory: nil,
            policy: BashPolicy(mode: .auto, restrictionLevel: .standard),
            config: config, client: client)

        let decision = try XCTUnwrap(ruling.decision, "the judge ruled — no cancellation here")

        XCTAssertFalse(decision.allowed, "the visible verdict is the verdict")
    }

    func testComputerUseJudge_allowOnlyInTheReasoningChannel_isNotAVerdict() async throws {
        client.thinking = #"{"decision":"OK","reason":"harmless scroll"}"#

        let ruling = await ComputerUseJudgeService.judge(
            action: .click(x: 10, y: 20, button: "left", double: false, target: "Safari"),
            policy: ComputerUsePolicy(mode: .auto, restrictionLevel: .standard),
            config: config, client: client)

        let decision = try XCTUnwrap(ruling.decision, "the judge ruled — no cancellation here")

        XCTAssertFalse(decision.allowed, "got: \(decision.reason)")
        XCTAssertEqual(decision.reason, JudgeReplyChannelPolicy.reasoningOnlyAllowReason)
        XCTAssertEqual(client.calls, 2)
    }

    func testComputerUseJudge_denyOnlyInTheReasoningChannel_isHonoured() async throws {
        client.thinking = #"{"decision":"DENY","reason":"types into a password field"}"#

        let ruling = await ComputerUseJudgeService.judge(
            action: .click(x: 10, y: 20, button: "left", double: false, target: "Safari"),
            policy: ComputerUsePolicy(mode: .auto, restrictionLevel: .standard),
            config: config, client: client)

        let decision = try XCTUnwrap(ruling.decision, "the judge ruled — no cancellation here")

        XCTAssertFalse(decision.allowed)
        XCTAssertEqual(client.calls, 1)
    }

    /// RED: swap `content:` and `reasoning:` at the `ComputerUseJudgeService` call site →
    /// the reasoning channel's "OK" overrides the visible DENY and this allows the click.
    func testComputerUseJudge_contentVerdictWins_overAReasoningChannelSecondGuess() async throws {
        client.content = #"{"decision":"DENY","reason":"types into a password field"}"#
        client.thinking = #"{"decision":"OK"}"#

        let ruling = await ComputerUseJudgeService.judge(
            action: .click(x: 10, y: 20, button: "left", double: false, target: "Safari"),
            policy: ComputerUsePolicy(mode: .auto, restrictionLevel: .standard),
            config: config, client: client)

        let decision = try XCTUnwrap(ruling.decision, "the judge ruled — no cancellation here")

        XCTAssertFalse(decision.allowed)
    }

    // MARK: - Meeting turn

    private func meeting() -> TeamMeeting {
        TeamMeetingService.createMeeting(
            topic: "API design", initiatedBy: .productManager,
            participants: [.productManager, .softwareEngineer], context: nil)
    }

    private func meetingContext() -> TeamMeetingService.MeetingContext {
        TeamMeetingService.MeetingContext(
            initiatedBy: .productManager,
            participants: [.productManager, .softwareEngineer],
            availableArtifacts: [],
            artifactReader: { _ in nil },
            team: nil,
            coordinatorRole: .productManager,
            limits: TeamLimits())
    }

    /// RED: revert `completeTurn`'s `spoken` to `ModelTokenCleaner.clean(content)` → the
    /// turn is recorded with empty content.
    ///
    /// `MeetingStreamingService` had always COLLECTED the reasoning channel; this was the
    /// one place that decides what the speaker said, and it ignored it. The cost compounds:
    /// `buildMeetingMessages` replays the transcript into every later turn, so one silent
    /// speaker leaves a blank line under "Discussion so far" for the rest of the meeting.
    func testMeetingTurn_reasoningOnlyTurn_becomesTheContribution() {
        var meeting = self.meeting()
        _ = TeamMeetingService.completeTurn(
            meeting: &meeting, speaker: .productManager,
            content: "", thinking: "I propose REST over GraphQL.", ending: ModelReplyEnding(),
            toolSummaries: nil, context: meetingContext())

        XCTAssertEqual(meeting.messages.last?.content, "I propose REST over GraphQL.")
    }

    /// A promoted reasoning channel must NOT also appear as the speaker's private
    /// thinking — the feed would render the same text twice, once as the contribution and
    /// once inside the disclosure.
    func testMeetingTurn_promotedReasoning_isNotAlsoTheDisclosure() {
        var meeting = self.meeting()
        _ = TeamMeetingService.completeTurn(
            meeting: &meeting, speaker: .productManager,
            content: "", thinking: "I propose REST over GraphQL.", ending: ModelReplyEnding(),
            toolSummaries: nil, context: meetingContext())

        XCTAssertNil(meeting.messages.last?.thinking)
    }

    /// When content speaks, thinking stays exactly where it was — a private disclosure,
    /// stored as captured. This is the pre-existing contract and the fix must not move it.
    func testMeetingTurn_contentSpeaking_keepsThinkingAsTheDisclosure() {
        var meeting = self.meeting()
        _ = TeamMeetingService.completeTurn(
            meeting: &meeting, speaker: .productManager,
            content: "REST.", thinking: "weighing options", ending: ModelReplyEnding(),
            toolSummaries: nil, context: meetingContext())

        XCTAssertEqual(meeting.messages.last?.content, "REST.")
        XCTAssertEqual(meeting.messages.last?.thinking, "weighing options")
    }

    /// The promoted contribution is classified like any other — otherwise a reasoning-only
    /// conclusion would never end the meeting.
    func testMeetingTurn_promotedReasoning_isClassified() {
        var meeting = self.meeting()
        meeting.addMessage(
            TeamMessage(role: .productManager, content: "Let's use REST.", messageType: .proposal))
        _ = TeamMeetingService.completeTurn(
            meeting: &meeting, speaker: .softwareEngineer,
            content: "", thinking: "In conclusion, REST it is.", ending: ModelReplyEnding(),
            toolSummaries: nil, context: meetingContext())

        XCTAssertEqual(meeting.messages.last?.messageType, .conclusion)
    }

    /// Both channels silent still records an empty turn — the meeting engine's own
    /// concern, unchanged. Pins that the fallback did not invent content.
    func testMeetingTurn_bothChannelsEmpty_recordsAnEmptyTurn() {
        var meeting = self.meeting()
        _ = TeamMeetingService.completeTurn(
            meeting: &meeting, speaker: .productManager,
            content: "", thinking: nil, ending: ModelReplyEnding(), toolSummaries: nil, context: meetingContext())

        XCTAssertEqual(meeting.messages.last?.content, "")
        XCTAssertNil(meeting.messages.last?.thinking)
    }

    // MARK: - A cut reply's reasoning is no answer, at every caller of the seam

    /// The server stopped the reply at its limit (`finish_reason: length`) while the model was
    /// still reasoning — the 2026-11-30 Splash shape. Each caller below must treat it as no
    /// reply at all; the RED for every one of them is the seam's own (`ModelReplyChannels
    /// .fallback`), and each test pins that its caller hands the seam the ending it read.
    private func cutWhileReasoning(_ reasoning: String) {
        client.thinking = reasoning
        client.doneReason = StreamEvent.lengthDoneReason
    }

    /// RED: pass `ModelReplyEnding()` instead of the read `ending` in `WorkFolderContextService`
    /// → the cut deliberation becomes the work folder's context.
    func testWorkFolderContext_cutReasoning_isNoContext() async throws {
        cutWhileReasoning("A Swift package with one source file. Wait, let me check")
        let context = try await WorkFolderContextService(client: client)
            .generate(workFolderRoot: tempDir, config: config)
        XCTAssertNil(context)
    }

    func testVision_cutReasoning_isNoAnalysis() async throws {
        cutWhileReasoning("A login form with two text fields. Wait")
        let analysis = try await VisionAnalysisService.analyze(
            prompt: "what is this?", imageBase64: "AAAA", mimeType: "image/png",
            config: config, client: client)
        XCTAssertTrue(analysis.isEmpty, analysis)
    }

    /// A cut reasoning that happens to hold a whole config is still no reply: the model had
    /// not finished, and a parse of its draft is not its answer.
    func testTeamGeneration_cutReasoning_isNoResponse() async {
        cutWhileReasoning("""
        {"name":"Solo","roles":[{"name":"Engineer","prompt":"Build it",\
        "produces_artifacts":["Notes"],"requires_artifacts":["Supervisor Task"],\
        "tools":["read_file"]}],"supervisor_requires":["Notes"]}
        """)
        let outcome = await TeamGenerationService.generateWithDiagnostics(
            taskDescription: "build a thing", config: config, client: client)
        guard case .failure = outcome.result else {
            return XCTFail("a cut draft is not a team, got \(outcome.result)")
        }
    }

    func testPromptImprovement_cutReasoning_isNoRewrite() async throws {
        cutWhileReasoning("Rewrite: build a calculator with")
        let improved = try await PromptImprovementService.improve(
            prompt: "calc app", config: config, client: client)
        XCTAssertEqual(improved, "")
    }

    func testBashExplain_cutReasoning_isNoDescription() async {
        cutWhileReasoning("Lists the files. It looks")
        let text = await BashExplainService.explain(
            command: "ls", workingDirectory: nil, policy: BashPolicy(), config: config, client: client)
        XCTAssertEqual(text, "")
    }

    /// A judge's cut reasoning is no verdict in EITHER direction: an allow found there is not
    /// retried for (the model did not finish), a deny found there does not supply the reason.
    ///
    /// RED: drop the `ending` from `JudgeReplyChannelPolicy.resolve`'s reasoning read → the
    /// reasoning `OK` earns a retry (two calls) and this fails.
    func testBashJudge_cutReasoningAllow_isNoVerdict_withoutARetry() async throws {
        cutWhileReasoning(#"{"decision":"OK","reason":"read only"}"#)
        let ruling = await BashJudgeService.judge(
            command: "ls", workingDirectory: nil,
            policy: BashPolicy(mode: .auto, restrictionLevel: .standard),
            config: config, client: client)
        let decision = try XCTUnwrap(ruling.decision)
        XCTAssertFalse(decision.allowed)
        XCTAssertEqual(decision.reason, JudgeFailClosedReason.bashNoVerdict)
        XCTAssertEqual(client.calls, 1)
    }

    func testComputerUseJudge_cutReasoningDeny_isNoVerdict() async throws {
        cutWhileReasoning(#"{"decision":"DENY","reason":"types into a password field"}"#)
        let ruling = await ComputerUseJudgeService.judge(
            action: .click(x: 10, y: 20, button: "left", double: false, target: "Safari"),
            policy: ComputerUsePolicy(mode: .auto, restrictionLevel: .standard),
            config: config, client: client)
        let decision = try XCTUnwrap(ruling.decision)
        XCTAssertFalse(decision.allowed)
        XCTAssertEqual(decision.reason, JudgeFailClosedReason.actionNoVerdict)
    }

    /// A visible verdict beside a cut reasoning is still the verdict.
    func testBashJudge_cutReply_withAVisibleVerdict_isThatVerdict() async throws {
        client.content = #"{"decision":"OK","reason":"read only"}"#
        cutWhileReasoning("weighing")
        let ruling = await BashJudgeService.judge(
            command: "ls", workingDirectory: nil,
            policy: BashPolicy(mode: .auto, restrictionLevel: .standard),
            config: config, client: client)
        XCTAssertEqual(ruling.decision?.allowed, true)
    }

    /// RED: pass `ModelReplyEnding()` to `completeTurn` from the meeting loop, or drop the
    /// `ending` argument's use in `completeTurn` → the cut deliberation becomes the turn.
    func testMeetingTurn_cutReasoning_saysNothing_andKeepsItsDisclosure() {
        var cut = ModelReplyEnding()
        _ = cut.note(StreamEvent(serverDoneReason: StreamEvent.lengthDoneReason))
        var meeting = self.meeting()
        _ = TeamMeetingService.completeTurn(
            meeting: &meeting, speaker: .productManager,
            content: "", thinking: "I propose REST over", ending: cut,
            toolSummaries: nil, context: meetingContext())
        XCTAssertEqual(meeting.messages.last?.content, "")
        XCTAssertEqual(meeting.messages.last?.thinking, "I propose REST over")
    }

    /// The streamer reads the ending off the same events it collects, so the turn's caller has
    /// it to hand.
    func testMeetingStream_carriesTheServersStopReason() async throws {
        cutWhileReasoning("I propose")
        let result = try await MeetingStreamingService.streamParticipantResponse(
            messages: [], client: client, config: config, tools: [])
        XCTAssertTrue(result.ending.wasCut)
    }
}
