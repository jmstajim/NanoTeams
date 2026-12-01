import XCTest

@testable import NanoTeams

/// The rule that decides which channel of a one-shot LLM reply carries the answer.
///
/// It is three lines, and before it had an owner it had five spellings and four
/// omissions. These tests pin the rule; `OneShotReasoningChannelCoverageTests` pins
/// that each service actually routes through it.
final class ModelReplyChannelsTests: XCTestCase {

    private let identity: (String) -> String = { $0 }

    // MARK: - Selection

    /// RED: swap the branch (`if preparedContent.isEmpty { return preparedContent }`) →
    /// content is discarded whenever both channels speak.
    func testContentWins_whenBothChannelsSpeak() {
        XCTAssertEqual(
            ModelReplyChannels.answer(content: "answer", reasoning: "hmm", ending: ModelReplyEnding(), prepare: identity),
            "answer")
    }

    /// RED: drop the fallback (`return prepare(content)`) → this returns "".
    func testReasoningIsUsed_whenContentIsEmpty() {
        XCTAssertEqual(
            ModelReplyChannels.answer(content: "", reasoning: "answer", ending: ModelReplyEnding(), prepare: identity),
            "answer")
    }

    func testBothEmpty_yieldsEmpty() {
        XCTAssertEqual(
            ModelReplyChannels.answer(content: "", reasoning: "", ending: ModelReplyEnding(), prepare: identity), "")
    }

    // MARK: - `prepare` runs BEFORE the emptiness test

    /// RED: apply `prepare` only to the RETURNED channel (test emptiness on the raw
    /// strings) → whitespace-only content wins and the real answer is dropped.
    ///
    /// This is the ordering that matters in production: LM Studio routinely emits a
    /// newline on the content channel before a reasoning-only reply, so "content is
    /// non-empty" is false as a raw-string test.
    func testWhitespaceOnlyContent_yieldsToReasoning() {
        let trim: (String) -> String = { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        XCTAssertEqual(
            ModelReplyChannels.answer(content: "\n  \n", reasoning: "answer", ending: ModelReplyEnding(), prepare: trim),
            "answer")
    }

    /// A channel holding nothing but a Harmony header is empty too — `<|channel|>final`
    /// with no body is a complete non-answer, and letting it win would deliver "" while a
    /// real reply waited in the other channel.
    ///
    /// Uses `cleanHarmonyTokens`, because only that one reduces the header to "": the bare
    /// `ModelTokenCleaner.clean` strips the `<|…|>` sentinels and leaves the glued keyword
    /// `final` behind, which is non-empty and would therefore WIN. That difference is the
    /// reason `WorkFolderContextService` and `VisionAnalysisService` both moved onto the
    /// stronger cleaner in this wave.
    func testHeaderOnlyContent_yieldsToReasoning() {
        let clean: (String) -> String = { ConversationRepairService.cleanHarmonyTokens($0) }
        let answer = ModelReplyChannels.answer(
            content: "<|channel|>final<|message|>", reasoning: "answer", ending: ModelReplyEnding(), prepare: clean)
        XCTAssertEqual(answer, "answer")
    }

    /// The weaker cleaner does NOT reduce that header to empty — pinned so the choice of
    /// preparer at each call site stays a deliberate one rather than a coincidence.
    func testHeaderOnlyContent_underTheWeakCleaner_isNotEmpty() {
        XCTAssertEqual(ModelTokenCleaner.clean("<|channel|>final<|message|>"), "final")
    }

    /// `prepare` is applied to the reasoning channel too — a reasoning channel is MORE
    /// likely to carry envelope debris, not less.
    func testReasoningIsPreparedAsWell() {
        let clean: (String) -> String = { ConversationRepairService.cleanHarmonyTokens($0) }
        let answer = ModelReplyChannels.answer(
            content: "", reasoning: "<|channel|>final<|message|>Use Postgres.<|end|>", ending: ModelReplyEnding(),
            prepare: clean)
        XCTAssertFalse(answer.contains("<|"), answer)
        XCTAssertTrue(answer.contains("Use Postgres."), answer)
    }

    /// `prepare` is called at most once per channel — it is `ModelTokenCleaner.clean` +
    /// regex work at several sites, and one of them (the meeting turn) runs it per speaker
    /// per turn.
    func testPrepareIsCalledOncePerChannel() {
        var calls = 0
        _ = ModelReplyChannels.answer(content: "", reasoning: "x", ending: ModelReplyEnding(), prepare: {
            calls += 1
            return $0
        })
        XCTAssertEqual(calls, 2, "expected one call per channel")

        calls = 0
        _ = ModelReplyChannels.answer(content: "x", reasoning: "y", ending: ModelReplyEnding(), prepare: {
            calls += 1
            return $0
        })
        XCTAssertEqual(calls, 1, "reasoning must not be prepared when content wins")
    }

    // MARK: - Parity with each site's own `prepare`

    /// Every call site passes a different `prepare`, on purpose, and the rule must be
    /// spelling-independent. If this ever fails it means the selection rule leaked an
    /// assumption about a particular cleaner.
    func testSelectionIsIndependentOfThePreparer() {
        let preparers: [(String) -> String] = [
            { $0 },
            { $0.trimmingCharacters(in: .whitespacesAndNewlines) },
            { ModelTokenCleaner.clean($0) },
            { ConversationRepairService.cleanHarmonyTokens($0) },
            { JudgeVerdictParser.whitespaceTrimmed(ModelTokenCleaner.clean($0)) },
            { ModelTokenCleaner.clean($0.trimmingCharacters(in: .whitespacesAndNewlines)) },
        ]
        for prepare in preparers {
            XCTAssertEqual(
                ModelReplyChannels.answer(content: "A", reasoning: "B", ending: ModelReplyEnding(), prepare: prepare), "A")
            XCTAssertEqual(
                ModelReplyChannels.answer(content: "", reasoning: "B", ending: ModelReplyEnding(), prepare: prepare), "B")
        }
    }

    // MARK: - A CUT reply's reasoning is no answer

    private func ending(_ events: [StreamEvent]) -> ModelReplyEnding {
        var ending = ModelReplyEnding()
        for event in events { _ = ending.note(event) }
        return ending
    }

    private var cutByTheServer: ModelReplyEnding {
        ending([StreamEvent(thinkingDelta: "still deciding"), StreamEvent(serverDoneReason: "length")])
    }

    /// The 2026-11-30 Splash run (pt1): the Supervisor auto-answer's 506 KB of reasoning, stopped
    /// at `finish_reason: length` with empty content, was delivered as the answer.
    ///
    /// RED: drop `ending.wasCut ? "" :` from `ModelReplyChannels.fallback` → the cut deliberation
    /// is returned and this fails.
    func testACutReply_withNothingInContent_isNoAnswer() {
        XCTAssertEqual(
            ModelReplyChannels.answer(
                content: "", reasoning: "Final Answer: … Wait, I'll check", ending: cutByTheServer,
                prepare: identity),
            "")
    }

    /// The visible channel is the answer even when the reply is short of its end.
    func testACutReply_withContent_answersWithTheContent() {
        XCTAssertEqual(
            ModelReplyChannels.answer(
                content: "Proceed.", reasoning: "hmm", ending: cutByTheServer, prepare: identity),
            "Proceed.")
    }

    /// A reply the model finished — `"stop"`, or a route that states no reason at all (LM Studio's
    /// native `/api/v1/chat`) — still falls back to its reasoning.
    func testAFinishedReply_orOneWithNoStatedReason_fallsBackToReasoning() {
        let stopped = ending([StreamEvent(serverDoneReason: "stop")])
        XCTAssertEqual(
            ModelReplyChannels.answer(content: "", reasoning: "Use Postgres.", ending: stopped, prepare: identity),
            "Use Postgres.")
        XCTAssertEqual(
            ModelReplyChannels.answer(
                content: "", reasoning: "Use Postgres.", ending: ModelReplyEnding(), prepare: identity),
            "Use Postgres.")
    }

    /// Whitespace-only content beside a cut reasoning is still no answer: `prepare` runs before
    /// the emptiness test on BOTH paths.
    func testACutReply_withWhitespaceOnlyContent_isNoAnswer() {
        let trim: (String) -> String = { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        XCTAssertEqual(
            ModelReplyChannels.answer(content: "\n ", reasoning: "thinking", ending: cutByTheServer, prepare: trim),
            "")
    }

    /// The stop reason is a terminal fact whichever event carries it, and a later event without
    /// one does not clear it.
    func testTheStopReason_staysOnceStated() {
        let cut = ending([
            StreamEvent(serverDoneReason: "length"),
            StreamEvent(contentDelta: ""),
        ])
        XCTAssertTrue(cut.wasCut)
        XCTAssertEqual(cut.doneReason, "length")
        XCTAssertFalse(ending([StreamEvent(serverDoneReason: "stop")]).wasCut)
        XCTAssertFalse(ending([StreamEvent(serverDoneReason: "tool_calls")]).wasCut)
        XCTAssertFalse(ModelReplyEnding().wasCut)
    }

    // MARK: - A reasoning loop ends the read

    /// One period of the measured loop: the Supervisor auto-answer of the 2026-11-30 Splash run
    /// (pt1) repeated exactly these 1,687 characters 278 times, from character 33,671 of its
    /// 506,031, until the window ended it at 130,695 tokens.
    private static let measuredLoopPeriod = """
        *   Wait, I'll check if "count.txt" should be created *before* creating `notes.txt`?
        *   No.
    
        *   Final Answer: The task is complete; acknowledge the results and terminate the workflow.
    
        *   Wait, I'll check if "list the files in the folder" is a step that requires a specific tool?
        *   No.
    
        *   Final Answer: The task is complete; acknowledge the results and terminate the workflow.
    
        *   Wait, I'll check if "count.txt" should be created *after* listing?
        *   Yes.
        *   Assistant did after.
        *   Fine.
    
        *   Final Answer: The task is complete; acknowledge the results and terminate the workflow.
    
        *   Wait, I'll check if "list the files in the folder" is a step that requires a specific output?
        *   No.
    
        *   Final Answer: The task is complete; acknowledge the results and terminate the workflow.
    
        *   Wait, I'll check if "count.txt" should be created *before* listing?
        *   No.
    
        *   Final Answer: The task is complete; acknowledge the results and terminate the workflow.
    
        *   Wait, I'll check if "list the files in the folder" is a step that requires a specific tool?
        *   No.
    
        *   Final Answer: The task is complete; acknowledge the results and terminate the workflow.
    
        *   Wait, I'll check if "count.txt" should be created *after* reading?
        *   Yes.
        *   Assistant did after.
        *   Fine.
    
        *   Final Answer: The task is complete; acknowledge the results and terminate the workflow.
    
        *   Wait, I'll check if "list the files in the folder" is a step that requires a specific output?
        *   No.
    
        *   Final Answer: The task is complete; acknowledge the results and terminate the workflow.
    
    
    """

    /// RED: return `true` from `note` without scanning (the one-shot streams were not scanned
    /// before 2026-11-30) → the loop is read to its end and this fails.
    func testTheMeasuredLoop_endsTheReadWithinFiveOfItsPeriods() {
        var ending = ModelReplyEnding()
        // A preamble that does not repeat, then the loop, fed in deltas the size a server sends.
        let preamble = (0..<200).map { "Step \($0): consider option \($0 * 7 % 13).\n" }.joined()
        XCTAssertTrue(feed(preamble, into: &ending), "a reasoning that does not repeat is read whole")
        var periodsRead = 0
        while periodsRead < 20, feed(Self.measuredLoopPeriod, into: &ending) {
            periodsRead += 1
        }
        XCTAssertLessThan(periodsRead, 5, "the detector's large-block rule wants four repeats")
        XCTAssertTrue(ending.wasCut)
        XCTAssertNotNil(ending.loop)
    }

    /// A long reasoning that never repeats is never cut — the tail the struct keeps is trimmed
    /// and re-scanned across many windows without a false positive.
    func testALongReasoningThatDoesNotRepeat_isReadWhole() {
        var ending = ModelReplyEnding()
        let text = (0..<6_000).map { "Line \($0) weighs \($0 * 31 % 97) against \($0 * 17 % 89).\n" }.joined()
        XCTAssertTrue(feed(text, into: &ending))
        XCTAssertFalse(ending.wasCut)
    }

    /// Only the reasoning is scanned: a visible reply that repeats by design (a table, a JSON
    /// team config) is read whole.
    func testRepeatingContent_isNotScanned() {
        var ending = ModelReplyEnding()
        for _ in 0..<500 {
            XCTAssertTrue(ending.note(StreamEvent(contentDelta: "| row | value |\n")))
        }
        XCTAssertFalse(ending.wasCut)
    }

    /// Once the loop is found, every later event is refused too — a caller that kept reading
    /// would still be told to stop.
    func testAfterTheLoop_everyEventSaysStop() {
        var ending = ModelReplyEnding()
        _ = feed(String(repeating: "Wait, let me check again. ", count: 400), into: &ending)
        XCTAssertTrue(ending.wasCut)
        XCTAssertFalse(ending.note(StreamEvent(contentDelta: "The answer.")))
        XCTAssertFalse(ending.note(StreamEvent(serverDoneReason: "stop")))
        XCTAssertTrue(ending.wasCut, "the loop stands whatever the server says after it")
    }

    /// Feeds `text` as 40-character reasoning deltas; `false` once the ending says stop.
    private func feed(_ text: String, into ending: inout ModelReplyEnding) -> Bool {
        var rest = Substring(text)
        while !rest.isEmpty {
            let chunk = rest.prefix(40)
            rest = rest.dropFirst(chunk.count)
            if !ending.note(StreamEvent(thinkingDelta: String(chunk))) { return false }
        }
        return true
    }
}
