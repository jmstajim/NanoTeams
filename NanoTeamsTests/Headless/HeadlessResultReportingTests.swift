import XCTest

@testable import NanoTeams

/// What `headless_result.json` says about a run — the two fields a live audit reads first, and
/// which the 2026-11-30 Splash runs showed were reporting the wrong thing or nothing at all.
@MainActor
final class HeadlessResultReportingTests: XCTestCase {

    var reporter: PrefixCacheReporter!

    override func setUp() async throws {
        try await super.setUp()
        reporter = PrefixCacheReporter()
    }

    override func tearDown() async throws {
        reporter = nil
        try await super.tearDown()
    }

    private func step(_ id: String, _ status: StepStatus, notes: [String] = []) -> StepExecution {
        var step = StepExecution(id: id, role: .softwareEngineer, title: id)
        step.status = status
        step.messages = notes.map { StepMessage(role: .softwareEngineer, content: $0) }
        return step
    }

    private func run(_ steps: [StepExecution]) -> Run {
        var run = Run(id: 0, teamID: NTMSID.from(name: "team"))
        run.steps = steps
        return run
    }

    // MARK: - The failure a FAILED run reports

    /// Run `strict`: the step failed with a full sentence while the banner slot was empty, and
    /// the result said "Engine failed".
    ///
    /// RED: return `[lastErrorMessage ?? "Engine failed"]` from `failureErrors` → this fails.
    func testAFailedStepsOwnReason_isTheError_notTheBannerSlot() async {
        let failed = step(
            "assistant", .failed,
            notes: ["\(StepExecution.llmErrorNotePrefix): Splash at http://127.0.0.1:8000 does not serve 'x'."])

        let errors = HeadlessRunner.failureErrors(
            run: run([failed]),
            lastErrorMessage: "…the prompt is about 147023 tokens… shorten the work-folder context")

        XCTAssertEqual(errors, ["Splash at http://127.0.0.1:8000 does not serve 'x'."])
    }

    /// Every failed step speaks, in the run's order; a step that did not fail does not, and a
    /// failed step that recorded no reason adds nothing.
    func testEveryFailedStep_inRunOrder_andOnlyFailedOnes() async {
        let errors = HeadlessRunner.failureErrors(
            run: run([
                step("a", .failed, notes: ["\(StepExecution.llmErrorNotePrefix): first"]),
                step("b", .done, notes: ["\(StepExecution.llmErrorNotePrefix): stale, from a retry"]),
                step("c", .failed),
                step("d", .failed, notes: ["\(StepExecution.llmErrorNotePrefix): second"]),
            ]),
            lastErrorMessage: nil)
        XCTAssertEqual(errors, ["first", "second"])
    }

    /// No step recorded a reason: the banner slot, then the generic line — never an empty list.
    func testNoRecordedReason_fallsBackToTheSlot_thenToTheGenericLine() async {
        XCTAssertEqual(
            HeadlessRunner.failureErrors(run: run([step("a", .failed)]), lastErrorMessage: "banner"),
            ["banner"])
        XCTAssertEqual(
            HeadlessRunner.failureErrors(run: run([step("a", .failed)]), lastErrorMessage: ""),
            ["Engine failed"])
        XCTAssertEqual(HeadlessRunner.failureErrors(run: nil, lastErrorMessage: nil), ["Engine failed"])
    }

    // MARK: - The prefix-cache misses the app reported

    /// RED: build the summary from nothing (the result carried no such field before 2026-11-30)
    /// → the counts the reporter holds never reach the run artifact.
    func testTheReportersCounts_reachTheResult() async {
        reporter.report(PrefixCacheMiss(
            owner: .step(taskID: 0, stepID: "assistant"), runID: 0, modelName: "m",
            diagnosis: .init(
                cause: .serverDroppedCache(suspect: nil), commonSegments: 0, previousSegments: 4,
                discardedTokens: 12_000)))
        reporter.report(PrefixCacheMiss(
            owner: .step(taskID: 0, stepID: "assistant"), runID: 0, modelName: "m",
            diagnosis: .init(
                cause: .modelReloaded, commonSegments: 0, previousSegments: 4,
                discardedTokens: 3_000)))

        let summary = HeadlessResult.PrefixCacheMissSummary(reporter)

        XCTAssertEqual(summary.missCount, 2)
        XCTAssertEqual(summary.discardedTokens, 15_000)
        XCTAssertEqual(summary.byCause, ["serverDroppedCache": 1, "modelReloaded": 1])
        XCTAssertEqual(summary.byOwner.values.reduce(0, +), 2)
    }

    /// A run with no miss says so with zeros — a count, not an absence.
    func testNoMiss_isReportedAsZero() async {
        let summary = HeadlessResult.PrefixCacheMissSummary(reporter)
        XCTAssertEqual(summary.missCount, 0)
        XCTAssertEqual(summary.discardedTokens, 0)
        XCTAssertTrue(summary.byCause.isEmpty)
        XCTAssertTrue(summary.byOwner.isEmpty)
    }

    // MARK: - The calls a role made, against the calls that ran

    /// native1 and native3 (2026-11-30) reported 22 calls against 21 rows in `tool_calls.jsonl`:
    /// the 22nd was the auto-finish turn's `ask_supervisor`, which never ran. `toolCallCount` now
    /// counts what reached a handler or a gate — each has a row — and the rest is reported apart.
    ///
    /// RED: count `step.toolCalls.count` → `ran` is 6.
    func testToolCallCounts_splitWhatRanFromWhatNeverDid() async {
        func call(_ name: String, _ result: String?, isError: Bool? = nil) -> StepToolCall {
            StepToolCall(name: name, argumentsJSON: "{}", resultJSON: result, isError: isError)
        }
        var s = step("assistant", .done)
        s.toolCalls = [
            call(ToolNames.writeFile, #"{"ok":true}"#, isError: false),
            // A refusal reached a handler or a gate, and is logged: it ran.
            call(ToolNames.readFile, makeErrorEnvelope(code: .invalidArgs, message: "x"), isError: true),
            // An ask that ran and waits for its answer.
            call(ToolNames.askSupervisor, #"{"data":{"status":"pending"},"ok":true}"#, isError: false),
            // A paused batch's unrun call, and the auto-finish turn's concluded ask.
            call(ToolNames.listFiles, makeCancelledResult(toolName: ToolNames.listFiles, argumentsJSON: "{}").outputJSON,
                 isError: true),
            call(ToolNames.askSupervisor, makeErrorEnvelope(code: .cancelled, message: DeferredCallReplies.notRun),
                 isError: true),
            // A record from before the fix: appended, never given a result.
            call(ToolNames.askSupervisor, nil),
        ]

        let counts = HeadlessRunner.toolCallCounts(of: s)

        XCTAssertEqual(counts.ran, 3)
        XCTAssertEqual(counts.notRun, 3)
    }

    func testToolCallCounts_aStepWithNoCalls_isZeroAndZero() async {
        let counts = HeadlessRunner.toolCallCounts(of: step("assistant", .done))
        XCTAssertEqual(counts.ran, 0)
        XCTAssertEqual(counts.notRun, 0)
    }
}
