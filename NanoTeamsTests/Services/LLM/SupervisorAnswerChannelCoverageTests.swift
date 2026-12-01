import XCTest

@testable import NanoTeams

/// What the app does with the Supervisor's answer once it has one — and what it does when
/// it never gets one.
///
/// `SupervisorAutoAnswerService.swift` measured 58/58 lines covered before this file
/// existed, which is the point worth recording: every branch ran, and all three defects
/// below were live. Coverage says a line executed, not that anyone checked what it produced.
final class SupervisorAnswerChannelCoverageTests: XCTestCase {

    // MARK: - Doubles

    /// Emits a scripted stream. `thinking` goes to the reasoning channel, which is where a
    /// reasoning model puts everything — neither client ever routes it into `contentDelta`
    /// (`SSEEventParser` maps `reasoning.delta` to `.thinkingDelta`, and both parsers'
    /// `ThinkTagSplitter` actively pulls inline `<think>` OUT of content).
    private final class ScriptedClient: LLMClient, @unchecked Sendable {
        var content: [String] = []
        var thinking: [String] = []
        var error: Error?
        /// The stop reason the server states on the last event, when it states one.
        var doneReason: String?

        func streamChat(
            config: LLMConfig, messages: [ChatMessage], tools: [ToolSchema],
            logger: NetworkLogger?, stepID: String?, roleName: String?
        ) -> AsyncThrowingStream<StreamEvent, Error> {
            let (content, thinking, error, doneReason) = (self.content, self.thinking, self.error, self.doneReason)
            return AsyncThrowingStream { continuation in
                if let error {
                    continuation.finish(throwing: error)
                    return
                }
                for chunk in thinking { continuation.yield(StreamEvent(thinkingDelta: chunk)) }
                for chunk in content { continuation.yield(StreamEvent(contentDelta: chunk)) }
                if let doneReason { continuation.yield(StreamEvent(serverDoneReason: doneReason)) }
                continuation.finish()
            }
        }

        func fetchModels(config: LLMConfig, visionOnly: Bool) async throws -> [LLMModelInfo] { [] }
    }

    private var client: ScriptedClient!
    private var task: NTMSTask!

    override func setUp() {
        super.setUp()
        MonotonicClock.shared.reset()
        client = ScriptedClient()
        var seeded = NTMSTask(id: 1, title: "T", supervisorTask: "brief")
        var run = Run(id: 0, teamID: NTMSID.from(name: "team"))
        run.steps = [StepExecution(id: "engineer", role: .softwareEngineer, title: "Build")]
        seeded.runs = [run]
        task = seeded
    }

    override func tearDown() {
        client = nil
        task = nil
        super.tearDown()
    }

    private func generate() async -> SupervisorAutoAnswerService.Reply? {
        try? await SupervisorAutoAnswerService.generateAnswer(
            question: "Postgres or SQLite?",
            task: task, runIndex: 0, stepIndex: 0,
            client: client,
            config: LLMConfig(provider: .lmStudio, baseURLString: "http://x", modelName: "m"),
            artifactReader: { _ in nil })
    }

    // MARK: - The reasoning channel

    /// RED: drop the `thinkingDelta` accumulation and the empty-content fallback → the
    /// answer becomes `fallbackAnswer`.
    ///
    /// A reasoning model that writes its decision into `reasoning_content` and leaves
    /// `content` empty had that decision thrown away and replaced with "Proceed with the
    /// most reasonable assumption and document the decision." The role was told to guess on
    /// the very turn a real answer had been produced. `+TeammateConsultation` and both
    /// judges next door already recover it.
    func testReasoningOnlyReply_isUsed_notReplacedByTheCannedFallback() async {
        client.thinking = ["Use Postgres — ", "the app needs transactions."]
        client.content = []

        let answer = await generate()

        XCTAssertEqual(answer, .answered("Use Postgres — the app needs transactions."))
        XCTAssertNotEqual(answer, .unavailable)
    }

    /// Content wins when both channels speak — the reasoning channel is a fallback, not a
    /// second source. Otherwise a model that thinks out loud and then answers would have
    /// its deliberation delivered as the decision.
    func testContentWins_whenBothChannelsSpeak() async {
        client.thinking = ["hmm, maybe SQLite, no wait"]
        client.content = ["Use Postgres."]

        let answer = await generate()

        XCTAssertEqual(answer, .answered("Use Postgres."))
    }

    /// Both channels empty is a genuinely absent answer, and the canned fallback is the
    /// right outcome there. Without this the fix above could be "always prefer thinking".
    func testBothChannelsEmpty_stillFallsBack() async {
        let answer = await generate()
        XCTAssertEqual(answer, .unavailable)
    }

    // MARK: - Model tokens

    /// RED: remove the `cleanHarmonyTokens` call → the raw envelope survives.
    ///
    /// This string is JSON-encoded into the `ask_supervisor` tool result (resent on every
    /// later iteration of the step) AND persisted to `step.supervisorAnswer`, which the feed
    /// renders as the Supervisor speaking. Nothing downstream sanitizes either copy — the
    /// `ModelTokenCleaner` calls in the streaming path all clean the ASSISTANT's own output,
    /// never a tool-role message the app injects.
    func testHarmonyEnvelope_isStrippedFromTheAnswer() async {
        client.content = ["<|channel|>final<|message|>Use Postgres.<|end|>"]

        let answer = await generate()

        XCTAssertEqual(answer, .answered("Use Postgres."))
        XCTAssertFalse(answer?.replyText(for: nil).contains("<|") ?? true, "raw model tokens reached the answer")
    }

    /// The reasoning fallback is cleaned too — a reasoning channel is MORE likely to carry
    /// envelope debris, not less.
    func testHarmonyEnvelope_isStrippedFromTheReasoningFallback() async {
        client.thinking = ["<|channel|>final<|message|>Use SQLite.<|end|>"]

        let answer = await generate()

        XCTAssertEqual(answer, .answered("Use SQLite."))
    }

    /// An UNRECOGNISED channel keyword (`analysis` is not in `cleanHarmonyTokens`' list)
    /// leaves its bare word behind — `<|channel|>` goes, `analysis` stays. Recorded as the
    /// current shape rather than asserted as desirable: the guarantee this fix owes is that
    /// no `<|…|>` token reaches the answer, and that holds.
    func testUnrecognisedChannelKeyword_leavesNoTokens_evenIfItLeavesItsWord() async {
        client.thinking = ["<|channel|>analysis<|message|>Use SQLite.<|end|>"]

        let answer = await generate()

        XCTAssertFalse(answer?.replyText(for: nil).contains("<|") ?? true, "no model tokens may survive: \(String(describing: answer))")
        XCTAssertTrue(answer?.replyText(for: nil).contains("Use SQLite.") ?? false, String(describing: answer))
    }

    // MARK: - Cancellation is not an answer

    /// RED: replace the cancellation arm with the old bare `catch { return fallbackAnswer }`
    /// → this returns the canned decision instead of nil.
    ///
    /// Pause cancels the step task and `streamChat` throws. `cancelStepExecution` AWAITS the
    /// running task before clearing the execution state, so `isExecutionLive` is still true
    /// in the catch — `recordAutoSupervisorAnswer` would stamp `fallbackAnswer` onto the step
    /// as an auto answer,
    /// clear `needsSupervisorInput`, and resolve the question the user paused to consider.
    func testCancellation_yieldsNoAnswerAtAll() async {
        client.error = CancellationError()
        let answer = await generate()
        XCTAssertNil(answer, "a Pause must not be recorded as a Supervisor decision")
    }

    /// URLSession reports a cancelled streaming task as `URLError.cancelled`, not
    /// `CancellationError`; which one surfaces depends on where the task happened to be
    /// suspended, i.e. on timing. Both spellings must mean the same thing.
    func testURLErrorCancelled_isAlsoTreatedAsCancellation() async {
        client.error = NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled)
        let answer = await generate()
        XCTAssertNil(answer)
    }

    /// A real transport failure is NOT a cancellation: the run continues, so the role needs
    /// an answer and the canned fallback is the correct one. This is the assertion that
    /// keeps the fix above from degenerating into "any error means cancelled".
    func testTransportFailure_stillFallsBack() async {
        client.error = NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotConnectToHost)
        let answer = await generate()
        XCTAssertEqual(answer, .unavailable)
    }

    // MARK: - The classifier itself

    /// RED: narrow `TeamGenerationService.isCancellation` to `error is CancellationError`
    /// (dropping the `URLError.cancelled` half) → the second case diverges and this fires.
    ///
    /// `TeamGenerationService` owned this rule and three other services were getting it
    /// wrong, so it moved to `CancellationClassifier` and the old name became an alias. Its
    /// own doc comment states why the two must agree: otherwise a paused generation is
    /// marked `.failed` at one layer and `.paused` at the other.
    func testTeamGenerationAlias_agreesWithTheClassifier() {
        let cases: [Error] = [
            CancellationError(),
            NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled),
            NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut),
            NSError(domain: "com.example", code: NSURLErrorCancelled),
        ]
        for error in cases {
            XCTAssertEqual(
                TeamGenerationService.isCancellation(error),
                CancellationClassifier.isCancellation(error),
                "divergence on \(error)")
        }
    }

    /// The domain matters: an unrelated domain that happens to use the same numeric code is
    /// not a cancellation. A bare `code == NSURLErrorCancelled` check would swallow it.
    func testForeignDomainWithTheSameCode_isNotCancellation() {
        XCTAssertFalse(
            CancellationClassifier.isCancellation(
                NSError(domain: "com.example", code: NSURLErrorCancelled)))
    }

    // MARK: - A cut reply is no decision

    /// The 2026-11-30 Splash run (pt1): the answerer looped in its reasoning until the server
    /// stopped it at the window (`finish_reason: length`, empty content), and the 506 KB of
    /// reasoning was delivered as the Supervisor's decision.
    ///
    /// RED: drop `guard !ending.wasCut else { return fallbackAnswer }` AND the seam's cut rule →
    /// the deliberation is returned and this fails.
    func testACutReasoningOnlyReply_isAnsweredWithTheFallback() async {
        client.thinking = ["Final Answer: proceed. ", "Wait, I'll check if"]
        client.doneReason = StreamEvent.lengthDoneReason

        let answer = await generate()

        XCTAssertEqual(answer, .unavailable)
    }

    /// A reply cut while still writing its VISIBLE answer is no decision either: a content loop
    /// stopped by the server's limit carries the same size into the role's wire.
    ///
    /// RED: drop `guard !ending.wasCut else { return fallbackAnswer }` → the cut content is
    /// returned.
    func testACutReplyWithContent_isAnsweredWithTheFallback() async {
        client.content = ["Proceed with REST. ", "Proceed with REST. ", "Proceed with"]
        client.doneReason = StreamEvent.lengthDoneReason

        let answer = await generate()

        XCTAssertEqual(answer, .unavailable)
    }

    /// A reply the model finished stays the decision, whichever channel carried it.
    func testAFinishedReply_isTheDecision() async {
        client.thinking = ["Use Postgres."]
        client.doneReason = "stop"

        let answer = await generate()

        XCTAssertEqual(answer, .answered("Use Postgres."))
    }

    /// The measured shape, short of the window: the reasoning repeats itself and the read ends
    /// there — the request is abandoned instead of read to its end.
    ///
    /// RED: replace `guard ending.note(event) else { break }` with `_ = ending.note(event)` → all
    /// 300 events are pulled and the first assertion fails.
    func testALoopingReasoning_endsTheReadAndIsAnsweredWithTheFallback() async {
        let lazy = PullCountingClient(
            events: Array(
                repeating: StreamEvent(thinkingDelta: "Wait, I'll check if the count is right. Final Answer: done. "),
                count: 300) + [StreamEvent(contentDelta: "LATE ANSWER")])

        let answer = try? await SupervisorAutoAnswerService.generateAnswer(
            question: "Postgres or SQLite?",
            task: task, runIndex: 0, stepIndex: 0,
            client: lazy,
            config: LLMConfig(provider: .lmStudio, baseURLString: "http://x", modelName: "m"),
            artifactReader: { _ in nil })

        XCTAssertLessThan(lazy.pulled, 100, "the read stops at the loop, not at the stream's end")
        XCTAssertEqual(answer, .unavailable)
    }

    /// Produces its events on demand, counting how many the reader asked for — a reader that
    /// stops early leaves the rest unproduced, as an abandoned request leaves the server's.
    private final class PullCountingClient: LLMClient, @unchecked Sendable {
        let events: [StreamEvent]
        private(set) var pulled = 0

        init(events: [StreamEvent]) { self.events = events }

        func streamChat(
            config: LLMConfig, messages: [ChatMessage], tools: [ToolSchema],
            logger: NetworkLogger?, stepID: String?, roleName: String?
        ) -> AsyncThrowingStream<StreamEvent, Error> {
            AsyncThrowingStream(unfolding: { [self] in
                guard pulled < events.count else { return nil }
                defer { pulled += 1 }
                return events[pulled]
            })
        }

        func fetchModels(config: LLMConfig, visionOnly: Bool) async throws -> [LLMModelInfo] { [] }
    }
}
