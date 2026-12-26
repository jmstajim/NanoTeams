import XCTest
@testable import NanoTeams

/// Structural pins for the two seams that arm the loop detector's INFORMATION BOUNDARY.
///
/// Both halves fail SILENTLY when their seam is dropped, and neither failure is visible to
/// a behavioural test of the pieces:
///
///  - **In-step.** `ToolCallTracker` records tool calls and nothing else, so the only way it
///    learns that information reached the model is the explicit
///    `noteExternalInformationArrived` at the injection site. Drop it and every unit test of
///    the tracker and the detector stays green while the false positive returns in full.
///  - **Committed.** `DelegationLoopWatcher` only ever sees flattened tuples, so the boundary
///    is computed by the caller. The argument itself is now required (no default — see
///    `testCommittedBoundary_hasNoDefault`), so the compiler catches an omitted one; what it
///    cannot catch is a WRONG value. A boundary read off the `.assistant`-filtered slice, or
///    off any narrowed one, is silently always nil and restores the false positive in full.
///
/// The in-step seam also has a catastrophic MIS-wiring: arming it unconditionally (rather
/// than on the delivery flag) marks the first call of every iteration, which makes the
/// trailing run 1 forever — `.repetitiveTool` would then never fire at all, for anyone.
///
/// Needles are assembled at runtime and line comments stripped, so this file's own prose can
/// neither satisfy nor trip the scans (house shape — `SupervisorAnswerDeliveryPinTests`,
/// `ConversationAppendInvariantTests`).
final class InformationBoundaryWiringPinTests: XCTestCase {

    private var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // LLM
            .deletingLastPathComponent()  // Services
            .deletingLastPathComponent()  // NanoTeamsTests
            .deletingLastPathComponent()  // repo root
    }

    private static let iterationPath = "NanoTeams/Services/LLM/LLMExecutionService+ToolIteration.swift"
    private static let streamingPath = "NanoTeams/Services/Core/NTMSOrchestrator+Streaming.swift"
    /// The two declarations of the boundary parameter, scanned for a re-added default, each
    /// with the exact spelling of ITS parameter: the scanner takes a plain `Date?`, the watcher
    /// takes it lazily so a child in cooldown never pays the walk.
    private static let declarationNeedles: [String: String] = [
        "NanoTeams/Services/LLM/LoopDetection/LoopScanner.swift":
            "informationBoundary: " + "Date?",
        "NanoTeams/Services/LLM/DelegationLoopWatcher.swift":
            "informationBoundary: " + "@autoclosure () -> Date?",
    ]
    private static let declarationPaths = Array(declarationNeedles.keys).sorted()
    private static let watcherPath = "NanoTeams/Services/LLM/DelegationLoopWatcher.swift"

    /// Strips line comments so a scan can only be satisfied by CODE. Without this a pin
    /// passes on a file where the mechanism was deleted and only its explanation remains —
    /// the exact way a structural guard rots into decoration.
    private func code(_ source: String) -> String {
        source
            .components(separatedBy: "\n")
            .map { line -> String in
                guard let comment = line.range(of: "//") else { return line }
                return String(line[line.startIndex..<comment.lowerBound])
            }
            .joined(separator: "\n")
    }

    private func source(_ relativePath: String) throws -> String {
        try code(String(contentsOf: repoRoot.appendingPathComponent(relativePath), encoding: .utf8))
    }

    /// Both scanned files are build sources, so they exist in every compiling checkout
    /// (including the public mirror, which ships no non-build files). A broken `#filePath`
    /// derivation would make every scan below pass vacuously.
    func testRepoRootResolves() {
        for path in [Self.iterationPath, Self.streamingPath] + Self.declarationPaths {
            XCTAssertTrue(
                FileManager.default.fileExists(atPath: repoRoot.appendingPathComponent(path).path),
                "\(path) not found — the #filePath derivation is broken")
        }
    }

    // MARK: - In-step seam

    func testInStepBoundary_isArmedAtTheInjectionSite() throws {
        let fileText = try source(Self.iterationPath)
        guard let iterationStart = fileText.range(of: "func runOneLLMToolIteration") else {
            return XCTFail("runOneLLMToolIteration not found — did the file move?")
        }
        let injectNeedle = "injectQueuedSupervisorMessage" + "("
        guard let callSite = fileText.range(
            of: injectNeedle, range: iterationStart.upperBound..<fileText.endIndex)
        else {
            return XCTFail("The tool loop no longer injects queued Supervisor messages")
        }
        // Forward window: the arm sits just after the call's argument list.
        let windowEnd = fileText.index(callSite.upperBound, offsetBy: 500, limitedBy: fileText.endIndex)
            ?? fileText.endIndex
        let following = String(fileText[callSite.upperBound..<windowEnd])
        XCTAssertTrue(
            following.contains("noteExternalInformationArrived"),
            "A delivered Supervisor turn must open an information epoch on the tracker — "
                + "without it the detector counts a repeat that straddles brand-new information "
                + "as a loop. Window: \(following)")
    }

    /// The arm must be gated on the value the injection RETURNED, not merely on some
    /// conditional. The identifier is read out of the source rather than hard-coded, so a
    /// rename is not a false failure, and the window is character-based so a multi-line
    /// rewrite still passes — the earlier version asserted `"if "` on the same LINE, which
    /// is a property of line-wrapping and would have accepted `if true { … }`.
    ///
    /// RED: change the arm to an unconditional `tracker.noteExternalInformationArrived()`
    /// → this fails, and in production every iteration would mark its first call, pinning
    /// the trailing run at 1 so `.repetitiveTool` could never fire again.
    func testInStepBoundary_isGatedOnActualDelivery() throws {
        let fileText = try source(Self.iterationPath)
        // Literal search, not a regex: the needle ends in `(`, which a regex would read as
        // an unbalanced capture group.
        let injectNeedle = "injectQueuedSupervisorMessage" + "("
        guard let call = fileText.range(of: injectNeedle) else {
            return XCTFail("The tool loop no longer injects queued Supervisor messages")
        }
        let lineStart = fileText[fileText.startIndex..<call.lowerBound].lastIndex(of: "\n")
            .map { fileText.index(after: $0) } ?? fileText.startIndex
        let binding = String(fileText[lineStart..<call.lowerBound])
        guard binding.contains("let "), binding.contains("=") else {
            return XCTFail("The injection result is no longer bound to a name — the arm below "
                + "cannot be gated on a delivery it never captured. Line: \(binding)")
        }
        let deliveredIdent = binding
            .replacingOccurrences(of: "let ", with: " ")
            .components(separatedBy: "=")[0]
            .trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertFalse(deliveredIdent.isEmpty, "Could not read the bound identifier out of: \(binding)")

        // The identifier must appear as the CONDITION of the branch guarding the arm, not
        // merely somewhere nearby: `_ = deliveredExternalInformation` on the line above an
        // unconditional arm mentions it too, and a proximity check accepts that (measured —
        // that mutation produced zero reds against the first two versions of this pin).
        let conditions = ["if " + deliveredIdent, "guard " + deliveredIdent]
        let armNeedle = "noteExternalInformationArrived"
        var searchStart = fileText.startIndex
        var armCount = 0
        while let arm = fileText.range(of: armNeedle, range: searchStart..<fileText.endIndex) {
            armCount += 1
            let windowStart = fileText.index(arm.lowerBound, offsetBy: -120, limitedBy: fileText.startIndex)
                ?? fileText.startIndex
            let preceding = String(fileText[windowStart..<arm.lowerBound])
            XCTAssertTrue(
                conditions.contains(where: preceding.contains),
                "Arming the epoch must be branched on the injection reporting a delivery — "
                    + "expected `if \(deliveredIdent)` (or `guard`) directly above it. An "
                    + "unconditional arm marks every iteration's first call and silently disables "
                    + "repetition detection. Window: \(preceding)")
            searchStart = arm.upperBound
        }
        XCTAssertEqual(armCount, 1, "Expected exactly one in-step boundary arm, found \(armCount)")
    }

    // MARK: - Committed seam

    func testCommittedBoundary_isWiredAtTheCommitStreamingCallSite() throws {
        let fileText = try source(Self.streamingPath)
        let watcherNeedle = "considerCommitted" + "("
        guard let callSite = fileText.range(of: watcherNeedle) else {
            return XCTFail("commitStreaming no longer runs the post-commit loop scan")
        }
        let windowEnd = fileText.index(callSite.upperBound, offsetBy: 400, limitedBy: fileText.endIndex)
            ?? fileText.endIndex
        let arguments = String(fileText[callSite.upperBound..<windowEnd])
        XCTAssertTrue(
            arguments.contains("informationBoundary:"),
            "The watcher sees only tuples, so the caller must hand it the boundary. "
                + "Belt-and-braces beside the compiler (the parameter is required), and the "
                + "anchor the value pin below searches from. Window: \(arguments)")
    }

    /// The parameter must stay REQUIRED at both declarations.
    ///
    /// A default here would not be inert: `nil` asserts "this conversation contains no
    /// unsolicited arrival", which is a fact only the caller can know, and a caller who
    /// omits the argument silently restores the pre-fix false positive rather than failing.
    /// `cutoffDate` beside it may default because `.distantPast` expresses a POLICY the
    /// caller owns ("don't filter"); this one would assert a FACT about the caller's data.
    /// The compiler is the enforcement — but only while there is no default, and re-adding
    /// one to spare a few test call sites is exactly the shortcut that would look harmless.
    ///
    /// RED: restore `informationBoundary: Date? = nil` on either declaration → this fails
    /// naming the file, and in production the next caller added anywhere can drop the
    /// boundary without a compile error.
    func testCommittedBoundary_hasNoDefault() throws {
        for (path, declaration) in Self.declarationNeedles.sorted(by: { $0.key < $1.key }) {
            let fileText = try source(path)
            guard let decl = fileText.range(of: declaration) else {
                return XCTFail("\(path) no longer declares the boundary parameter")
            }
            // Scope to THIS parameter's own segment — up to the `,` that starts the next
            // one or the `)` that closes the list — not to the rest of the line. A
            // legitimate default on a NEIGHBOURING parameter declared on the same line
            // would otherwise fail this pin for the wrong reason.
            let tail = fileText[decl.upperBound...]
            let segmentEnd = tail.firstIndex(where: { $0 == "," || $0 == ")" || $0 == "\n" })
                ?? fileText.endIndex
            let remainder = String(fileText[decl.upperBound..<segmentEnd])
            XCTAssertFalse(
                remainder.contains("="),
                "\(path) gave `informationBoundary` a default. `nil` is not a neutral "
                    + "fallback — it claims the conversation held no arrival, which silently "
                    + "reverts the fix for any caller that forgets it. Remainder: \(remainder)")
        }
    }

    /// The boundary is a `.user` turn, so it is invisible in the `.assistant`-filtered
    /// `recentAssistant` slice built two statements above. It must be read off the
    /// UNFILTERED conversation or it is always nil.
    ///
    /// RED: narrow the argument to `step.llmConversation.filter { $0.role == .assistant }`
    /// or `.suffix(5)` → this fails on the narrowing operator. Asserting only that the text
    /// MENTIONS `step.llmConversation` would pass on both, since both mention it.
    func testCommittedBoundary_readsTheUnfilteredConversation() throws {
        let fileText = try source(Self.streamingPath)
        guard let argument = fileText.range(of: "informationBoundary:") else {
            return XCTFail("The committed boundary is not wired at all")
        }
        let lineEnd = fileText[argument.upperBound...].firstIndex(of: "\n") ?? fileText.endIndex
        let value = String(fileText[argument.upperBound..<lineEnd])
        XCTAssertTrue(
            value.contains("step.llmConversation"),
            "The boundary must be derived from the full conversation. Argument: \(value)")
        XCTAssertFalse(
            value.contains("recentAssistant"),
            "recentAssistant is .assistant-filtered — a boundary read from it is always nil")
        // The boundary turn is a `.user` message near the tail; ANY narrowing can drop it,
        // and a dropped boundary is indistinguishable from "no news arrived".
        for narrowing in [".filter", ".suffix", ".prefix", ".dropFirst", ".dropLast"] {
            XCTAssertFalse(
                value.contains(narrowing),
                "`\(narrowing)` narrows the conversation before the boundary is read — the "
                    + "arrival it must find is exactly what a narrowing can drop. Argument: \(value)")
        }
    }

    /// The watcher must take the boundary LAZILY and read it only past its cooldown gate.
    /// `watchesCommitted` already keeps a non-child from building the arguments; what remains is
    /// a child task inside its cooldown window, whose `lastArrival` walk the watcher discards at
    /// `isInCooldown`. An eager parameter returns the same `Date?` — the regression is invisible
    /// in output and shows only as a whole-conversation walk per committed turn.
    ///
    /// RED: drop `@autoclosure` (parameter back to `Date?`) → fails on the declaration; move
    /// `let boundary = informationBoundary()` above the cooldown guard → fails on the ordering.
    func testCommittedBoundary_isTakenLazilyByTheWatcher() throws {
        let fileText = try source(Self.watcherPath)
        let lazyNeedle = "informationBoundary: " + "@autoclosure"
        XCTAssertTrue(fileText.contains(lazyNeedle),
                      "the watcher's `informationBoundary` must be an @autoclosure, or every "
                          + "committed turn on a cooling-down child walks its conversation again")
        guard let body = RatchetSourceScan.functionBody(after: "func considerCommitted", in: fileText) else {
            return XCTFail("considerCommitted not found — did the method move?")
        }
        guard let gate = body.range(of: "isInCooldown(") else {
            return XCTFail("considerCommitted no longer has a cooldown gate — re-aim this pin")
        }
        guard let read = body.range(of: "informationBoundary()") else {
            return XCTFail("considerCommitted never evaluates the boundary closure — the scan "
                + "would run with no boundary at all")
        }
        XCTAssertLessThan(gate.lowerBound, read.lowerBound,
                          "the boundary must be evaluated AFTER the cooldown gate — above it, "
                              + "the laziness buys nothing")
        XCTAssertEqual(body.components(separatedBy: "informationBoundary()").count - 1, 1,
                       "evaluated exactly once: a second evaluation is a second full walk")
    }
}
