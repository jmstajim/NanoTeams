import XCTest

@testable import NanoTeams

/// Source-level pins for three guards in `NTMSOrchestrator+WorkFolderManagement` and for the
/// run-timeout watchdog in `NTMSOrchestrator+Scheduling`.
///
/// Each protects the same shape: a value captured before a LONG `await`, used after it, where
/// the thing it names may have moved. `switchTeam` captures a task id and a team id, then
/// suspends in `pauseRun` — which awaits a step's cancellation handler (up to
/// `LLMConstants.cancelHandlerTimeoutSeconds`), a recursive child-pause cascade and a disk
/// write — before persisting. `setUpSearchIndexCoordinatorIfEnabled` builds a coordinator bound
/// to one folder and suspends in `start()` before publishing it.
/// `setAgentInstructionInjected` draws a conclusion from a scan another refresh may have
/// superseded.
///
/// A held task write does open a window of this shape deterministically: `mutateTask` commits in
/// memory and then awaits its detached write, so the caller resumes only when that write returns,
/// and the test repository's `TaskWriteHold` holds the write until the test releases it. That is
/// how `WorkFolderOpenStraddleTests` opens the watchdog's two windows, and the watchdog's pin
/// below is the second mechanism beside those tests — the one that names the moved line in
/// milliseconds (CLAUDE.md #60). The three work-folder guards stay source-only pins for reasons of
/// their own: the coordinator's window is `start()` and the promotion's is a detached rescan,
/// neither of them a task write, and `switchTeam` re-checks behind `pauseRun`, most of whose
/// suspensions run through `TeamEngine` and `LLMExecutionService` — both `final`, so neither
/// `pause()` nor `cancelStepExecution` can be overridden to switch folders mid-suspension. Adding
/// a production seam for the sole benefit of those tests would be worse than the structural pin —
/// and a behavioural test built on "the scheduler will probably interleave" is the flake this
/// project has already paid for twice (CLAUDE.md, 2026-07-18 and 2026-08-09).
///
/// So these assert the guard EXISTS and sits between the suspension and the write. That is
/// exactly the property a behavioural test cannot observe: not "does the guard work" (it is an
/// equality check — a unit test of it would be vacuous) but "was it removed".
final class WorkFolderRaceGuardPinTests: XCTestCase {

    private func source(_ relativePath: String) throws -> String {
        try String(
            contentsOf: RatchetSourceScan.repoRoot.appendingPathComponent(relativePath),
            encoding: .utf8)
    }

    /// Source with `//` comments stripped.
    ///
    /// Not optional hygiene: the first cut of `testInjectedPromotion_onlyConcludesFromItsOwnScan`
    /// matched raw text, and the RED run proved it — commenting the guard out with `// MUT`
    /// left the word in place and the pin passed against code with the guard disabled. Every
    /// source-scan pin in this project strips comments for exactly this reason.
    private func workFolderManagementSource() throws -> String {
        try strippedSource("NanoTeams/Services/Core/NTMSOrchestrator+WorkFolderManagement.swift")
    }

    private func schedulingSource() throws -> String {
        try strippedSource("NanoTeams/Services/Core/NTMSOrchestrator+Scheduling.swift")
    }

    private func strippedSource(_ relativePath: String) throws -> String {
        // The NAIVE spelling on purpose — this suite counts structure, not needles; see the
        // spelling's own doc in `RatchetSourceScan` for the distinction.
        RatchetSourceScan.strippingLineCommentsNaively(try source(relativePath))
    }

    /// Body of `func <name>` up to the next top-level `    func ` / `    private func `.
    private func body(of function: String, in text: String) throws -> String {
        guard let start = text.range(of: "func \(function)") else {
            throw XCTSkip("\(function) not found — re-point this pin at its new seam")
        }
        let rest = text[start.upperBound...]
        let end = rest.range(of: "\n    func ") ?? rest.range(of: "\n    private func ")
        return String(rest[..<(end?.lowerBound ?? rest.endIndex)])
    }

    // MARK: - switchTeam

    /// RED: delete `guard workFolderURL == folderURL else { return }` from `switchTeam` → a
    /// folder switch during `pauseRun` lets `mutateTask` bind the NEW folder's URL while the
    /// task id and team id came from the old one. Task ids are per-folder sequential ints, so
    /// the collision is the norm: folder A's team id is pinned onto an unrelated task in folder
    /// B and `TeamSwitchPlanner.filteredSteps` deletes every step whose role isn't in A's
    /// roster — that task's run history, on disk.
    func testSwitchTeam_reChecksTheFolderBetweenPauseAndPersist() throws {
        let text = try body(of: "switchTeam(to teamID: NTMSID)", in: workFolderManagementSource())
        // Assembled at runtime: a literal here would let this file's own prose satisfy a
        // future scan of the test target (CLAUDE.md, 2026-08-07).
        let guardNeedle = "guard workFolderURL == " + "folderURL"
        guard let pauseIndex = text.range(of: "await pauseRun(")?.upperBound,
              let guardIndex = text.range(of: guardNeedle)?.lowerBound,
              let writeIndex = text.range(of: "await mutateTask(")?.lowerBound
        else {
            return XCTFail(
                "switchTeam must re-check the captured work folder between `pauseRun` and "
                    + "`mutateTask`; one of the three anchors is missing")
        }
        XCTAssertTrue(
            pauseIndex < guardIndex && guardIndex < writeIndex,
            "the folder re-check must sit AFTER the suspension it guards and BEFORE the write")
    }

    // MARK: - Search index coordinator

    /// RED: relax the install guard back to `if searchIndexCoordinator != nil` → a coordinator
    /// built for folder A is published after A has been closed. Nothing tears it down (the
    /// switch's own teardown already ran against a nil slot), so its FSEventStream and index
    /// writes keep running against the previous project, default storage acquires an index the
    /// method's own doc forbids, and `exploratory_search` matches filenames against one
    /// folder's roster while executing against another.
    func testCoordinatorInstall_reChecksTheFolderAfterStart() throws {
        let text = try body(
            of: "setUpSearchIndexCoordinatorIfEnabled(lifecycle:", in: workFolderManagementSource())
        guard let startIndex = text.range(of: "await coordinator.start()")?.upperBound,
              let assignIndex = text.range(of: "searchIndexCoordinator = coordinator")?.lowerBound
        else { return XCTFail("the install anchors are missing") }

        let between = String(text[startIndex..<assignIndex])
        XCTAssertTrue(
            between.contains("workFolderURL == " + "url"),
            "the coordinator must not be published for a folder that is no longer open")
        XCTAssertTrue(
            between.contains("await coordinator.stop()"),
            "the coordinator we built must be torn down when we lose either race")
    }

    // MARK: - Agent-instruction promotion

    /// RED: drop `authoritative` from the condition → a scan superseded by any concurrent
    /// refresh (a second grid tick, or any `startRun` while Settings is open) is treated as
    /// evidence, and the user's just-persisted setting is rolled back with a wrong explanation
    /// about a perfectly readable file.
    func testInjectedPromotion_onlyConcludesFromItsOwnScan() throws {
        let text = try body(
            of: "setAgentInstructionInjected(relativePath:", in: workFolderManagementSource())
        let bindNeedle = "let authoritative = await " + "refreshAgentInstructions()"
        XCTAssertTrue(
            text.contains(bindNeedle),
            "the promotion must observe whether its own scan was published")
        guard let bindIndex = text.range(of: bindNeedle)?.upperBound,
              let concludeIndex = text.range(of: "injectedFiles.contains")?.lowerBound
        else { return XCTFail("the conclusion anchor is missing") }
        XCTAssertTrue(
            String(text[bindIndex..<concludeIndex]).contains("authoritative"),
            "the conclusion must be gated on the scan being this call's own")
    }

    /// Guards the three pins above against silently scanning nothing — a rename or an extraction
    /// behind a helper would make every `range(of:)` above miss and the assertions vacuous.
    ///
    /// RED: rename or extract any of the five anchors (hoist the `pauseRun`/`mutateTask` pair
    /// into a helper, or rename `searchIndexCoordinator`) → this reds while the three pins above
    /// go quietly vacuous. That is the point: the failure lands here, where the invariant is
    /// written down, instead of on three assertions that silently stopped scanning anything.
    func testThePinsAreNotVacuous() throws {
        let text = try workFolderManagementSource()
        for anchor in [
            "await pauseRun(", "await mutateTask(", "await coordinator.start()",
            "searchIndexCoordinator = coordinator", "injectedFiles.contains",
        ] {
            XCTAssertTrue(text.contains(anchor), "anchor vanished: \(anchor)")
        }
        let scheduling = try schedulingSource()
        for anchor in ["await mutateTask(", "await pauseRun("] {
            XCTAssertTrue(scheduling.contains(anchor), "scheduling anchor vanished: \(anchor)")
        }
    }

    // MARK: - Run-timeout watchdog

    /// The fourth site of the same shape. `evaluateRunTimeouts` samples its ids from
    /// `taskEngineStates` once, then suspends twice per id — the `timedOutAt` write and the pause
    /// — and it runs in the lifecycle the poll loop hands it, as `fireRecurrence` and
    /// `reconcileMissedRecurrences` do: the next open ends that lifecycle at its first line, and
    /// moves the folder's URL only at its commit.
    ///
    /// RED: delete either `guard isCurrentFolderLifecycle(lifecycle) else { return }` from the loop
    /// → a folder switch during `mutateTask` / `pauseRun` lets the pass stamp `timedOutAt` on, and
    /// pause, an unrelated same-numbered task in the new folder. Task ids are per-folder sequential
    /// ints, so the collision is the norm; the mark is persisted, renders as "(timed out)" in the
    /// run-history picker for good, and is reported to the Autovisor as `timed_out: true`. RED:
    /// make the watchdog read `currentFolderLifecycle` for itself → after the next open has
    /// committed that read answers for the next folder, and the last assertion fails.
    ///
    /// The behavioural half is
    /// `WorkFolderOpenStraddleTests.testTheWatchdogAcrossTheNextOpenPausesAndAnnouncesNothingThere`:
    /// it holds the pass in its `timedOutAt` write and in its last pause (`TaskWriteHold`) while the
    /// next open reads and commits.
    func testRunTimeouts_reChecksTheFolderAcrossBothSuspensions() throws {
        let source = try schedulingSource()
        guard let outerText = RatchetSourceScan.functionBody(
            after: "func evaluateRunTimeouts(now: Date = MonotonicClock.shared.now(), within lifecycle:",
            in: source),
              let helperText = RatchetSourceScan.functionBody(
            after: "private func pauseTimedOutTask(",
            in: source)
        else {
            return XCTFail("the watchdog no longer takes the poll loop's lifecycle — re-aim this pin "
                + "at whatever now tells it which folder it runs in")
        }
        let guardNeedle = "guard isCurrentFolderLifecycle(" + "lifecycle)"

        guard let loopIndex = outerText.range(of: "for taskID in activeTimeoutCandidateIDs()")?.upperBound,
              let pauseCallIndex = outerText.range(of: "await pauseTimedOutTask(")?.lowerBound,
              let mutateIndex = helperText.range(of: "await mutateTask(")?.lowerBound,
              let pauseIndex = helperText.range(of: "await pauseRun(")?.lowerBound
        else { return XCTFail("the watchdog's anchors are missing") }

        // One re-check inside the loop before acting on an id sampled before it (covers the
        // PREVIOUS iteration's suspensions), and one between the two suspensions of THIS
        // iteration inside `pauseTimedOutTask`.
        XCTAssertTrue(
            String(outerText[loopIndex..<pauseCallIndex]).contains(guardNeedle),
            "the loop body must re-check the folder before acting on an id sampled before it")
        XCTAssertTrue(
            String(helperText[mutateIndex..<pauseIndex]).contains(guardNeedle),
            "a switch during the persist must not be followed by a pause in the new folder")
        XCTAssertFalse(
            outerText.contains("currentFolderLifecycle") || helperText.contains("currentFolderLifecycle"),
            "the watchdog asks the lifecycle it was handed: a lifecycle read after a suspension "
                + "names whichever folder is current by then")
    }

    /// The other half of the same function: which clock its budget is measured on.
    /// Kept here rather than with the behavioural clock tests because it is the same
    /// "a value captured on one side of a boundary is used on the other" family, and because
    /// the signature is the whole defence — `RunTimeoutClockCoverageTests` proves the
    /// behaviour, this proves nobody quietly re-defaulted it.
    ///
    /// RED: change either default back to `Date()` → its assertion here fails — the poll loop's,
    /// which production reads, or the begun-now test seam's, which two behavioural tests read.
    func testRunTimeouts_defaultClockIsTheOneThatStampsTheRun() throws {
        let text = try schedulingSource()
        XCTAssertTrue(
            text.contains("func evaluateRunTimeouts(now: Date = " + "MonotonicClock.shared.now(), within lifecycle:"),
            "the budget is measured against `Run.createdAt`, a MonotonicClock stamp")
        XCTAssertTrue(
            text.contains("func evaluateRunTimeouts(now: Date = " + "MonotonicClock.shared.now()) async"),
            "…and so is the test seam's, a pass begun now in the folder described")
        XCTAssertTrue(
            try body(of: "fireRecurrence(taskID:", in: text).contains("recurrence.isDue(now: now)"),
            "the recurrence half still compares wall-clock `now` against a wall-clock "
                + "`nextFireAt` — this file deliberately uses two clocks")
    }
}
