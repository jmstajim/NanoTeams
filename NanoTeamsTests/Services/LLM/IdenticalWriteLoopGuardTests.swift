import XCTest

@testable import NanoTeams

/// Guards the identical-write loop fix: a second `write_file` with the same `(path, content)`
/// in one step is rejected as a loop. Reproduces the Gemma-4-26b-a4b incident
/// (tasks/9/subtasks/10 — Software Engineer wrote `script.js` 14× with the exact same
/// 3945-byte content) at the per-step tracker level — `ToolCallTracker` records each
/// `write_file` fingerprint and the atomic `checkAndRecordWrite` short-circuits duplicates.
final class IdenticalWriteLoopGuardTests: XCTestCase {

    private typealias TN = ToolNames

    var sut: ToolCallTracker!

    override func setUp() {
        super.setUp()
        MonotonicClock.shared.reset()
        sut = ToolCallTracker()
    }

    override func tearDown() {
        sut = nil
        super.tearDown()
    }

    // MARK: - The fingerprint reads what the runtime reads

    /// A write the runtime refuses before any handler runs writes nothing, so it must leave no
    /// fingerprint: its corrected retry is the FIRST write, not "an identical write already
    /// executed".
    func testARefusedWrite_leavesNoFingerprint_soItsCorrectedRetryRuns() {
        let refused = #"{"path":"a.js","\npath":"b.js","content":"X"}"#
        XCTAssertFalse(sut.checkAndRecordWrite(toolName: TN.writeFile, argumentsJSON: refused))
        XCTAssertFalse(
            sut.checkAndRecordWrite(toolName: TN.writeFile, argumentsJSON: #"{"path":"a.js","content":"X"}"#),
            "nothing was written by the refused call")
    }

    /// Two spellings the runtime dispatches identically are one write.
    func testAPaddedKeyOrAReentrantEnvelope_isTheSameWrite() {
        XCTAssertFalse(sut.checkAndRecordWrite(
            toolName: TN.writeFile, argumentsJSON: #"{"path":"a.js","content":"X"}"#))
        XCTAssertTrue(sut.checkAndRecordWrite(
            toolName: TN.writeFile, argumentsJSON: #"{" path":"a.js","content":"X"}"#))
        XCTAssertTrue(sut.checkAndRecordWrite(
            toolName: TN.writeFile,
            argumentsJSON: #"{"name":"write_file","arguments":{"path":"a.js","content":"X"}}"#))
    }

    /// A model repeating one REFUSED call with its keys reordered is still repeating it — the
    /// identity reads what the call was read as, not its bytes.
    func testARefusedCallRepeatedInAnotherKeyOrder_isOneIdentity() {
        XCTAssertEqual(
            ToolCallTracker.argumentsIdentity(toolName: TN.search, forJSON: #"{"query":"x","paths":5}"#),
            ToolCallTracker.argumentsIdentity(toolName: TN.search, forJSON: #"{ "paths": 5, "query": "x" }"#))
    }

    func testTheLoopIdentity_readsTheArgumentsTheRuntimeDispatches() {
        XCTAssertEqual(
            ToolCallTracker.argumentsIdentity(toolName: TN.readFile, forJSON: #"{"path":"a.txt"}"#),
            ToolCallTracker.argumentsIdentity(toolName: TN.readFile, forJSON: #"{"\npath":"a.txt"}"#))
        XCTAssertNotEqual(
            ToolCallTracker.argumentsIdentity(toolName: TN.readFile, forJSON: #"{"path":"a.txt"}"#),
            ToolCallTracker.argumentsIdentity(toolName: TN.readFile, forJSON: #"{"path":"b.txt"}"#))
    }

    // MARK: - Identical write detection

    func testIsDuplicateIdenticalWrite_returnsFalse_forFirstCall() {
        let args = #"{"path":"script.js","content":"hello"}"#
        XCTAssertFalse(sut.isDuplicateIdenticalWrite(toolName: TN.writeFile, argumentsJSON: args))
    }

    func testIsDuplicateIdenticalWrite_returnsTrue_afterIdenticalRecord() {
        let args = #"{"path":"script.js","content":"hello"}"#
        sut.recordWriteFingerprint(toolName: TN.writeFile, argumentsJSON: args)
        XCTAssertTrue(sut.isDuplicateIdenticalWrite(toolName: TN.writeFile, argumentsJSON: args))
    }

    func testIsDuplicateIdenticalWrite_returnsFalse_forDifferentContentSamePath() {
        let first = #"{"path":"script.js","content":"hello"}"#
        let second = #"{"path":"script.js","content":"world"}"#
        sut.recordWriteFingerprint(toolName: TN.writeFile, argumentsJSON: first)
        XCTAssertFalse(sut.isDuplicateIdenticalWrite(toolName: TN.writeFile, argumentsJSON: second))
    }

    func testIsDuplicateIdenticalWrite_returnsFalse_forSameContentDifferentPath() {
        let first = #"{"path":"a.js","content":"hello"}"#
        let second = #"{"path":"b.js","content":"hello"}"#
        sut.recordWriteFingerprint(toolName: TN.writeFile, argumentsJSON: first)
        XCTAssertFalse(sut.isDuplicateIdenticalWrite(toolName: TN.writeFile, argumentsJSON: second))
    }

    func testIsDuplicateIdenticalWrite_isolatedToWriteFile() {
        // edit_file goes through a different code path (anchor-based replace) and isn't covered
        // by this guard — repeated edit_file calls have natural failure modes (anchor not found
        // after first edit). The guard intentionally fires only on `write_file`.
        let args = #"{"path":"script.js","old_text":"a","new_text":"b"}"#
        sut.recordWriteFingerprint(toolName: TN.editFile, argumentsJSON: args)
        XCTAssertFalse(sut.isDuplicateIdenticalWrite(toolName: TN.editFile, argumentsJSON: args))
    }

    func testRecordWriteFingerprint_handlesInvalidJSON_silently() {
        // Garbage input shouldn't crash or poison the fingerprint set.
        sut.recordWriteFingerprint(toolName: TN.writeFile, argumentsJSON: "not json")
        XCTAssertFalse(sut.isDuplicateIdenticalWrite(toolName: TN.writeFile, argumentsJSON: "not json"))
    }

    func testRecordWriteFingerprint_ignoresMissingFields() {
        // Missing `content` → no fingerprint recorded.
        sut.recordWriteFingerprint(toolName: TN.writeFile, argumentsJSON: #"{"path":"foo.js"}"#)
        XCTAssertFalse(sut.isDuplicateIdenticalWrite(
            toolName: TN.writeFile,
            argumentsJSON: #"{"path":"foo.js","content":"x"}"#
        ))
    }

    /// The 14× identical-content scenario from the Gemma incident: one record, then 13 duplicate
    /// detections all hit. Establishes the loop is detected from call #2 onward.
    func testIsDuplicateIdenticalWrite_repeatedDetections_afterFirstRecord() {
        let content = String(repeating: "x", count: 3945)
        let args = "{\"path\":\"script.js\",\"content\":\"\(content)\"}"
        sut.recordWriteFingerprint(toolName: TN.writeFile, argumentsJSON: args)

        for callIndex in 2...14 {
            XCTAssertTrue(
                sut.isDuplicateIdenticalWrite(toolName: TN.writeFile, argumentsJSON: args),
                "Call #\(callIndex) should be flagged as identical-write loop"
            )
        }
    }

    // MARK: - Atomic check-and-record (write-guard ordering invariant)

    /// `checkAndRecordWrite` fuses `isDuplicateIdenticalWrite` + `recordWriteFingerprint`
    /// into one method so the ordering invariant lives in the type, not in a caller
    /// comment. First call returns `false` (not yet a duplicate) AND records the
    /// fingerprint as a side effect; subsequent identical calls return `true`.
    func testCheckAndRecordWrite_firstCall_returnsFalseAndRecordsFingerprint() {
        let args = #"{"path":"script.js","content":"hello"}"#

        XCTAssertFalse(sut.checkAndRecordWrite(toolName: TN.writeFile, argumentsJSON: args),
                       "First write_file must not be flagged as duplicate")
        // Side effect: fingerprint recorded — observable via the legacy split API.
        XCTAssertTrue(sut.isDuplicateIdenticalWrite(toolName: TN.writeFile, argumentsJSON: args),
                      "checkAndRecordWrite must record the fingerprint atomically")
    }

    func testCheckAndRecordWrite_secondIdenticalCall_returnsTrue() {
        let args = #"{"path":"script.js","content":"hello"}"#
        _ = sut.checkAndRecordWrite(toolName: TN.writeFile, argumentsJSON: args)
        XCTAssertTrue(sut.checkAndRecordWrite(toolName: TN.writeFile, argumentsJSON: args),
                      "Second identical checkAndRecordWrite must return true")
    }

    func testCheckAndRecordWrite_differentContentSamePath_returnsFalse() {
        let first = #"{"path":"script.js","content":"hello"}"#
        let second = #"{"path":"script.js","content":"world"}"#
        _ = sut.checkAndRecordWrite(toolName: TN.writeFile, argumentsJSON: first)
        XCTAssertFalse(sut.checkAndRecordWrite(toolName: TN.writeFile, argumentsJSON: second))
    }

    /// `edit_file` and other non-`write_file` tools go through their own collision modes;
    /// the fingerprint guard intentionally fires only on `write_file`. The atomic helper
    /// must preserve that: every non-write_file call returns `false`, regardless of repetition.
    func testCheckAndRecordWrite_isolatedToWriteFile() {
        let args = #"{"path":"script.js","old_text":"a","new_text":"b"}"#
        XCTAssertFalse(sut.checkAndRecordWrite(toolName: TN.editFile, argumentsJSON: args))
        XCTAssertFalse(sut.checkAndRecordWrite(toolName: TN.editFile, argumentsJSON: args))
    }

    // MARK: - A duplicate is a repeat of the LAST write to the path

    private func write(_ path: String, _ content: String) -> String {
        #"{"path":"\#(path)","content":"\#(content)"}"#
    }

    /// The 2026-11-30 Splash run (pt1): `count.txt` written `3`, then `4`, then `3` again — the
    /// third write was the correction, and the guard refused it as "already executed", leaving
    /// `4` on disk while the model read the refusal as proof the file held `3`.
    ///
    /// RED: key the guard on every `(path, content)` the step saw (`Set<WriteFingerprint>`) →
    /// the third `checkAndRecordWrite` returns `true` and this assertion fails.
    func testAToBToA_theReturnToTheFirstContentRuns() {
        XCTAssertFalse(sut.checkAndRecordWrite(toolName: TN.writeFile, argumentsJSON: write("count.txt", "3")))
        XCTAssertFalse(sut.checkAndRecordWrite(toolName: TN.writeFile, argumentsJSON: write("count.txt", "4")))
        XCTAssertFalse(
            sut.checkAndRecordWrite(toolName: TN.writeFile, argumentsJSON: write("count.txt", "3")),
            "the file holds 4 — writing 3 is a change, not a repeat")
        XCTAssertTrue(
            sut.checkAndRecordWrite(toolName: TN.writeFile, argumentsJSON: write("count.txt", "3")),
            "and writing 3 once more IS a repeat")
    }

    // MARK: - One file, several spellings of its path

    /// A tracker whose write guard names files as the file tools resolve them, over a fresh work
    /// folder; returns the folder's path as the resolver standardizes it.
    private func useAResolvingTracker() throws -> String {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("IdenticalWriteLoopGuardTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        sut = ToolCallTracker(fileResolver: SandboxPathResolver.fileTools(workFolderRoot: root))
        return root.standardizedFileURL.path
    }

    /// `A → B → A` where the model spelled the path two ways: the third write is still the
    /// correction, and a fourth under a third spelling is still the repeat.
    ///
    /// RED (before the 2.1.0 audit, 2026-11-30): the guard keyed by the `path` argument as
    /// written, so `./count.txt` was another file, the third write was refused as "already
    /// executed" and the file kept `4`.
    func testAToBToA_underTwoSpellingsOfThePath_theReturnRuns() throws {
        let root = try useAResolvingTracker()
        XCTAssertFalse(sut.checkAndRecordWrite(toolName: TN.writeFile, argumentsJSON: write("count.txt", "3")))
        XCTAssertFalse(sut.checkAndRecordWrite(toolName: TN.writeFile, argumentsJSON: write("./count.txt", "4")))
        XCTAssertFalse(
            sut.checkAndRecordWrite(toolName: TN.writeFile, argumentsJSON: write("count.txt", "3")),
            "the file holds 4 — writing 3 is a change, not a repeat")
        XCTAssertTrue(
            sut.checkAndRecordWrite(toolName: TN.writeFile, argumentsJSON: write("\(root)/count.txt", "3")),
            "and writing 3 once more, spelled absolutely, IS a repeat")
    }

    /// An edit or a delete that names the file another way still changed it.
    ///
    /// RED (before the 2.1.0 audit, 2026-11-30): the forget path cleared only the spelling the
    /// edit used, so writing the old content back was refused.
    func testAnEditOrADelete_underAnotherSpelling_forgetsTheLastWrite() throws {
        _ = try useAResolvingTracker()
        let args = write("src/a.txt", "X")
        XCTAssertFalse(sut.checkAndRecordWrite(toolName: TN.writeFile, argumentsJSON: args))
        sut.record(
            toolName: TN.editFile, argumentsJSON: #"{"path":"./src//a.txt","old_text":"X","new_text":"Z"}"#,
            resultJSON: #"{"ok":true}"#, isError: false)
        XCTAssertFalse(sut.checkAndRecordWrite(toolName: TN.writeFile, argumentsJSON: args), "after the edit")
        sut.record(
            toolName: TN.deleteFile, argumentsJSON: #"{"path":"src/./a.txt"}"#,
            resultJSON: #"{"ok":true}"#, isError: false)
        XCTAssertFalse(sut.checkAndRecordWrite(toolName: TN.writeFile, argumentsJSON: args), "after the delete")
    }

    /// Corner: a path the resolver refuses writes nothing; it keys as spelled, so a repeat of it
    /// in one batch is still the guard's to refuse, and another file's write is untouched.
    func testAPathTheResolverRefuses_keysAsSpelled() throws {
        _ = try useAResolvingTracker()
        XCTAssertFalse(sut.checkAndRecordWrite(toolName: TN.writeFile, argumentsJSON: write("../outside.txt", "X")))
        XCTAssertTrue(sut.checkAndRecordWrite(toolName: TN.writeFile, argumentsJSON: write("../outside.txt", "X")))
        XCTAssertFalse(sut.checkAndRecordWrite(toolName: TN.writeFile, argumentsJSON: write("outside.txt", "X")))
    }

    /// A write to ANOTHER path in between changes nothing about this one.
    func testAWriteToAnotherPath_inBetween_keepsTheRepeatARepeat() {
        XCTAssertFalse(sut.checkAndRecordWrite(toolName: TN.writeFile, argumentsJSON: write("a.txt", "X")))
        XCTAssertFalse(sut.checkAndRecordWrite(toolName: TN.writeFile, argumentsJSON: write("b.txt", "Y")))
        XCTAssertTrue(sut.checkAndRecordWrite(toolName: TN.writeFile, argumentsJSON: write("a.txt", "X")))
    }

    /// The guard's own refusal is recorded as a failed `write_file`, and it must NOT clear the
    /// fingerprint — the Gemma loop (14 identical writes) stays refused from the second on.
    ///
    /// RED: drop `!Self.isIdenticalWriteLoopRefusal(resultJSON)` from `forgetWritesChangedBy` →
    /// the third identical write returns `false` (it would run again).
    func testTheGuardsOwnRefusal_keepsTheFingerprint() {
        let args = write("script.js", "X")
        XCTAssertFalse(sut.checkAndRecordWrite(toolName: TN.writeFile, argumentsJSON: args))
        sut.record(toolName: TN.writeFile, argumentsJSON: args, resultJSON: #"{"ok":true}"#, isError: false)
        XCTAssertTrue(sut.checkAndRecordWrite(toolName: TN.writeFile, argumentsJSON: args))
        let refusal = LLMExecutionService.makeIdenticalWriteLoopResult(
            call: StepToolCall(name: TN.writeFile, argumentsJSON: args))
        sut.record(toolName: TN.writeFile, argumentsJSON: args, resultJSON: refusal.outputJSON, isError: true)
        XCTAssertTrue(sut.checkAndRecordWrite(toolName: TN.writeFile, argumentsJSON: args))
    }

    /// A write that ran and FAILED in its handler wrote nothing: its identical retry is the
    /// first write, not "an identical write already executed".
    ///
    /// RED: drop the failed-`write_file` arm of `forgetWritesChangedBy` → the retry is refused.
    func testAWriteThatFailedInItsHandler_doesNotMakeItsRetryARepeat() {
        let args = write("locked.txt", "X")
        XCTAssertFalse(sut.checkAndRecordWrite(toolName: TN.writeFile, argumentsJSON: args))
        sut.record(
            toolName: TN.writeFile, argumentsJSON: args,
            resultJSON: #"{"ok":false,"error":{"code":"WRITE_FAILED","message":"disk full"}}"#,
            isError: true)
        XCTAssertFalse(sut.checkAndRecordWrite(toolName: TN.writeFile, argumentsJSON: args))
    }

    /// A failed write of OTHER content must not clear the last successful write's fingerprint.
    func testAFailedWriteOfOtherContent_keepsTheLastSuccessfulOne() {
        let first = write("a.txt", "X")
        XCTAssertFalse(sut.checkAndRecordWrite(toolName: TN.writeFile, argumentsJSON: first))
        sut.record(toolName: TN.writeFile, argumentsJSON: first, resultJSON: #"{"ok":true}"#, isError: false)
        // A failure recorded for a write the guard never fingerprinted (a refused call's
        // arguments) leaves the stored fingerprint alone.
        sut.record(
            toolName: TN.writeFile, argumentsJSON: write("a.txt", "Y"),
            resultJSON: #"{"ok":false}"#, isError: true)
        XCTAssertTrue(sut.checkAndRecordWrite(toolName: TN.writeFile, argumentsJSON: first))
    }

    /// `edit_file` on the path changed the file, so writing the old content back is a change.
    ///
    /// RED: drop the `fileWriteTools` arm (or the whole `record` hook) → the write is refused.
    func testASuccessfulEditOfThePath_forgetsItsLastWrite() {
        let args = write("a.txt", "X")
        XCTAssertFalse(sut.checkAndRecordWrite(toolName: TN.writeFile, argumentsJSON: args))
        sut.record(
            toolName: TN.editFile, argumentsJSON: #"{"path":"a.txt","old_text":"X","new_text":"Z"}"#,
            resultJSON: #"{"ok":true}"#, isError: false)
        XCTAssertFalse(sut.checkAndRecordWrite(toolName: TN.writeFile, argumentsJSON: args))
    }

    func testADeleteOfThePath_forgetsItsLastWrite() {
        let args = write("a.txt", "X")
        XCTAssertFalse(sut.checkAndRecordWrite(toolName: TN.writeFile, argumentsJSON: args))
        sut.record(toolName: TN.deleteFile, argumentsJSON: #"{"path":"a.txt"}"#, resultJSON: #"{"ok":true}"#, isError: false)
        XCTAssertFalse(sut.checkAndRecordWrite(toolName: TN.writeFile, argumentsJSON: args))
    }

    /// Corner cases of the same hook: an edit of ANOTHER path, a FAILED edit, and a read change
    /// nothing the step knows.
    func testAnEditOfAnotherPath_aFailedEdit_andARead_keepTheRepeatARepeat() {
        let args = write("a.txt", "X")
        XCTAssertFalse(sut.checkAndRecordWrite(toolName: TN.writeFile, argumentsJSON: args))
        sut.record(
            toolName: TN.editFile, argumentsJSON: #"{"path":"b.txt","old_text":"X","new_text":"Z"}"#,
            resultJSON: #"{"ok":true}"#, isError: false)
        sut.record(
            toolName: TN.editFile, argumentsJSON: #"{"path":"a.txt","old_text":"Q","new_text":"Z"}"#,
            resultJSON: #"{"ok":false}"#, isError: true)
        sut.record(toolName: TN.readFile, argumentsJSON: #"{"path":"a.txt"}"#, resultJSON: #"{"ok":true}"#, isError: false)
        XCTAssertTrue(sut.checkAndRecordWrite(toolName: TN.writeFile, argumentsJSON: args))
    }

    /// The shell and the Git writers change files without naming them: every path is forgotten.
    ///
    /// RED: replace `lastWriteByPath.removeAll()` with `return` → both writes are refused.
    func testTheShellOrAGitWriter_forgetsEveryPath() {
        XCTAssertFalse(sut.checkAndRecordWrite(toolName: TN.writeFile, argumentsJSON: write("a.txt", "X")))
        sut.record(toolName: TN.bash, argumentsJSON: #"{"command":"git checkout ."}"#, resultJSON: #"{"ok":true}"#, isError: false)
        XCTAssertFalse(sut.checkAndRecordWrite(toolName: TN.writeFile, argumentsJSON: write("a.txt", "X")))

        sut.record(toolName: TN.gitStash, argumentsJSON: "{}", resultJSON: #"{"ok":true}"#, isError: false)
        XCTAssertFalse(sut.checkAndRecordWrite(toolName: TN.writeFile, argumentsJSON: write("a.txt", "X")))
    }

    // MARK: - Per-step isolation

    func testFingerprintsResetWhenNewTrackerCreated() {
        // ToolCallTracker is per-step; a fresh instance must not see fingerprints from a prior step.
        let args = #"{"path":"script.js","content":"hello"}"#
        sut.recordWriteFingerprint(toolName: TN.writeFile, argumentsJSON: args)
        XCTAssertTrue(sut.isDuplicateIdenticalWrite(toolName: TN.writeFile, argumentsJSON: args))

        let nextStep = ToolCallTracker()
        XCTAssertFalse(nextStep.isDuplicateIdenticalWrite(toolName: TN.writeFile, argumentsJSON: args))
    }

    // MARK: - Reject envelope shape

    func testMakeIdenticalWriteLoopResult_envelopeShape() {
        let call = StepToolCall(
            providerID: "tool-call-1",
            name: TN.writeFile,
            argumentsJSON: #"{"path":"script.js","content":"hello"}"#
        )
        let result = LLMExecutionService.makeIdenticalWriteLoopResult(call: call)
        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.outputJSON.contains(#""error":"identical_write_loop""#))
        XCTAssertTrue(result.outputJSON.contains(#""path":"script.js""#))
        XCTAssertEqual(result.providerID, "tool-call-1")
    }

    /// A model-authored `path` containing a quote used to emit MALFORMED JSON as the
    /// answer to the call the model has to correct — the envelope was concatenated, not
    /// serialized, and this arm escaped nothing at all.
    func testIdenticalWriteLoop_pathWithQuotesAndBackslashes_staysValidJSON() throws {
        let nasty = #"dir/"od\d".txt"#
        let call = StepToolCall(
            name: ToolNames.writeFile,
            argumentsJSON: #"{"path":"\#(nasty.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\""))","content":"x"}"#)
        let result = LLMExecutionService.makeIdenticalWriteLoopResult(call: call)

        let json = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(result.outputJSON.utf8)) as? [String: Any],
            "envelope must be parseable JSON, got: \(result.outputJSON)")
        XCTAssertEqual(json["error"] as? String, "identical_write_loop")
        XCTAssertEqual(json["path"] as? String, nasty)
        XCTAssertTrue((json["message"] as? String)?.contains(nasty) == true)
    }
}
