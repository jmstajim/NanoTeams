import SwiftUI
import XCTest

@testable import NanoTeams

/// `ToolCallCardModel` — every field a tool-call card renders, derived ONCE from the call.
///
/// The parse-once property is pinned as wiring in `Ratchet/BodyPassHoistPinTests` (a test
/// that calls `make` cannot count how many times a body calls it — CLAUDE.md #57). What
/// this file pins is that folding four computed properties into one derivation did not
/// change any of their ANSWERS.
@MainActor
final class ToolCallCardModelTests: XCTestCase {

    private func call(_ name: String, args: String, result: String? = nil,
                      isError: Bool = false) -> StepToolCall {
        StepToolCall(name: name, argumentsJSON: args, resultJSON: result, isError: isError)
    }

    func testSearch_exploratoryFlagDrivesTheBadge() {
        let on = ToolCallCardModel.make(
            call: call(ToolNames.search, args: #"{"query": "x", "exploratory": true}"#))
        XCTAssertTrue(on.isExploratorySearch)
        let off = ToolCallCardModel.make(
            call: call(ToolNames.search, args: #"{"query": "x"}"#))
        XCTAssertFalse(off.isExploratorySearch)
    }

    func testExploratoryBadge_isSearchOnly_evenWhenTheArgIsPresent() {
        // The `canonicalName == search` guard, pinned on its own: without it any tool
        // whose args happen to carry `exploratory` would grow a binoculars badge.
        let model = ToolCallCardModel.make(
            call: call(ToolNames.readFile, args: #"{"path": "a.swift", "exploratory": true}"#))
        XCTAssertFalse(model.isExploratorySearch)
    }

    func testCanonicalName_stripsTheModelEmittedNamespace() {
        let model = ToolCallCardModel.make(
            call: call("repo_browser.read_file", args: #"{"path": "a.swift"}"#))
        XCTAssertEqual(model.canonicalName, ToolNames.readFile,
                       "the card and tool-name matching always work on the canonical form; "
                           + "`call.name` stays as-emitted for the error envelope")
    }

    func testAskTeammate_carriesTheQuestionAsACustomSummary_andStillShowsArguments() {
        let model = ToolCallCardModel.make(
            call: call(ToolNames.askTeammate,
                       args: #"{"teammate": "tech_lead", "question": "Which module owns retry?"}"#))
        XCTAssertEqual(model.customSummary, .question("Which module owns retry?"))
        XCTAssertFalse(model.argumentSummary.isEmpty,
                       "`ask_teammate` is NOT in `customSummaryTools`, so the argument tail "
                           + "renders beside the question. Note the summarizer keys on "
                           + "`teammate`, not `role` — an argument dict without it summarizes "
                           + "to empty, which is what this fixture originally got wrong")
    }

    func testRequestTeamMeeting_suppressesTheArgumentTail_becauseItsSummaryOwnsTheRow() {
        let model = ToolCallCardModel.make(
            call: call(ToolNames.requestTeamMeeting,
                       args: #"{"topic": "Retry policy", "participants": []}"#))
        XCTAssertEqual(model.customSummary, .meeting(topic: "Retry policy", participantNames: []))
        XCTAssertEqual(model.argumentSummary, "",
                       "a tool in `customSummaryTools` renders its rich summary INSTEAD of "
                           + "the tail; both would double the row")
    }

    func testMalformedJSON_keepsTheContractTheStringFormAlwaysHad() {
        let model = ToolCallCardModel.make(call: call(ToolNames.readFile, args: "broken"))
        XCTAssertEqual(model.argumentSummary, "?",
                       "`summarizeArguments` has always answered `?` for unparseable "
                           + "arguments; routing through the dict primitive must not change it")
        XCTAssertNil(model.customSummary)
        XCTAssertFalse(model.isExploratorySearch)
    }

    /// The forwarder and the primitive must never become a second opinion (CLAUDE.md #91).
    func testDictAndStringCardSummariesAgree() {
        let cases: [(String, String, String?)] = [
            (ToolNames.readFile, #"{"path": "Sources/A.swift"}"#, nil),
            (ToolNames.editFile, #"{"path": "Sources/A.swift"}"#,
             #"{"ok": true, "data": {"path": "Sources/A.swift", "start_line": 12, "end_line": 40, "replacements_made": 3}}"#),
            (ToolNames.editFile, #"{"path": "Sources/A.swift"}"#,
             #"{"ok": true, "data": {"start_line": 7, "end_line": 7}}"#),
            (ToolNames.search, #"{"query": "retry"}"#, nil),
            (ToolNames.readFile, "broken", nil),
        ]
        for (tool, args, result) in cases {
            let viaString = ToolCallSummarizer.cardSummary(
                toolName: tool, argumentsJSON: args, resultJSON: result, isError: false)
            let viaDict = ToolCallSummarizer.cardSummary(
                toolName: tool, arguments: JSONUtilities.parseJSONDictionary(args),
                resultJSON: result, isError: false)
            XCTAssertEqual(viaString, viaDict, "the two entry points disagree for \(tool)")
        }
    }

    /// The `edit_file` branch reads three keys out of ONE envelope parse now. Each key
    /// still has to reach the summary, or "parse once" silently became "read less".
    func testEditFileSummary_stillCarriesPathSpanAndReplacementCount() {
        let summary = ToolCallSummarizer.cardSummary(
            toolName: ToolNames.editFile,
            argumentsJSON: #"{"path": "ignored.swift"}"#,
            resultJSON: #"{"ok": true, "data": {"path": "Real.swift", "start_line": 12, "end_line": 40, "replacements_made": 3}}"#,
            isError: false)
        XCTAssertTrue(summary.contains("Real.swift"), "path came from the ENVELOPE, not args")
        XCTAssertTrue(summary.contains("12-40"), "the line span survived the shared parse")
        XCTAssertTrue(summary.contains("3"), "the replacement count survived the shared parse")
    }

    // MARK: - Tool-Call Status Derivation & Color Mapping

    func testStatus_derivesInFlightSuccessAndErrorFromStepToolCall() {
        let pending = ToolCallCardModel.make(
            call: call(ToolNames.readFile, args: #"{"path":"a.swift"}"#, result: nil, isError: false))
        XCTAssertEqual(pending.status, .inFlight)
        XCTAssertTrue(pending.status.isInFlight)
        XCTAssertEqual(pending.status.accessibilityStatusText, "Running")

        let analyzing = ToolCallCardModel.make(
            call: call(ToolNames.analyzeImage, args: "{}", result: #"{"status":"analyzing"}"#, isError: false))
        XCTAssertEqual(analyzing.status, .inFlight)
        XCTAssertTrue(analyzing.status.isInFlight)

        let generating = ToolCallCardModel.make(
            call: call(ToolNames.createTeam, args: "{}", result: #"{"status":"generating"}"#, isError: false))
        XCTAssertEqual(generating.status, .inFlight)
        XCTAssertTrue(generating.status.isInFlight)

        let succeeded = ToolCallCardModel.make(
            call: call(ToolNames.readFile, args: #"{"path":"a.swift"}"#, result: #"{"ok":true}"#, isError: false))
        XCTAssertEqual(succeeded.status, .success)
        XCTAssertFalse(succeeded.status.isInFlight)
        XCTAssertEqual(succeeded.status.accessibilityStatusText, "Succeeded")

        let failed = ToolCallCardModel.make(
            call: call(ToolNames.writeFile, args: #"{"path":"a.swift"}"#, result: #"{"error":"denied"}"#, isError: true))
        XCTAssertEqual(failed.status, .error)
        XCTAssertFalse(failed.status.isInFlight)
        XCTAssertEqual(failed.status.accessibilityStatusText, "Failed")
    }

    func testStatusColors_resolveToCalibratedPerThemeTokensAcrossThemes() {
        let storage = InMemoryConfigurationStorage()
        Theme._testUseIsolatedStorage(storage)
        defer { Theme._testResetStorage() }

        let probeThemes: [(Theme, Bool)] = [
            (.terminal, true),
            (.oled, true),
            (.cobalt, true),
            (.plum, true),
            (.light, false),
            (.blush, false),
            (.dawn, false),
        ]

        func expectedRGBA(_ hex: UInt64) -> [CGFloat] {
            [CGFloat((hex >> 16) & 0xFF) / 255.0,
             CGFloat((hex >> 8) & 0xFF) / 255.0,
             CGFloat(hex & 0xFF) / 255.0,
             1.0]
        }

        func assertMatches(_ color: Color, hex: UInt64, dark: Bool, _ label: String) {
            let actual = ColorResolution.rgba(color, dark: dark)
            let expected = expectedRGBA(hex)
            for (a, e) in zip(actual, expected) {
                XCTAssertEqual(a, e, accuracy: 0.004, label)
            }
        }

        for (theme, isDark) in probeThemes {
            storage.set(theme.rawValue, forKey: UserDefaultsKeys.activeTheme)
            let palette = theme.palette(isDark: isDark)

            assertMatches(ToolCallCardModel.Status.inFlight.color, hex: palette.toolPending, dark: isDark,
                          "\(theme.rawValue): inFlight color must match toolPending")
            assertMatches(ToolCallCardModel.Status.success.color, hex: palette.toolSuccess, dark: isDark,
                          "\(theme.rawValue): success color must match toolSuccess")
            assertMatches(ToolCallCardModel.Status.error.color, hex: palette.toolError, dark: isDark,
                          "\(theme.rawValue): error color must match toolError")

            assertMatches(ToolCallCardModel.Status.inFlight.leadingGlyphColor, hex: palette.toolPending, dark: isDark,
                          "\(theme.rawValue): inFlight left spinner must use gray toolPending")
            assertMatches(ToolCallCardModel.Status.success.leadingGlyphColor, hex: palette.textTertiary, dark: isDark,
                          "\(theme.rawValue): completed `$` glyph must use textTertiary")
            assertMatches(ToolCallCardModel.Status.error.leadingGlyphColor, hex: palette.textTertiary, dark: isDark,
                          "\(theme.rawValue): failed `$` glyph must use textTertiary")
        }
    }

    func testToolCallItemViewAndCollapsedGroup_removeTrailingOkErrorAndUseLeftStatusGlyph() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // TeamBoard/
            .deletingLastPathComponent() // Views/
            .deletingLastPathComponent() // NanoTeamsTests/
            .deletingLastPathComponent() // repo root

        func strippedCode(_ relativePath: String) throws -> String {
            let raw = try String(contentsOf: repoRoot.appendingPathComponent(relativePath), encoding: .utf8)
            return raw
                .split(separator: "\n", omittingEmptySubsequences: false)
                .map { line in
                    let s = String(line)
                    return s.trimmingCharacters(in: .whitespaces).hasPrefix("//") ? "" : s
                }
                .joined(separator: "\n")
        }

        let cardCode = try strippedCode("NanoTeams/Views/TeamBoard/ActivityFeed/ToolCallItemView.swift")
        XCTAssertFalse(cardCode.contains("resultIndicator"),
                       "ToolCallItemView must not render a trailing resultIndicator")
        XCTAssertFalse(cardCode.contains(#"Text("→")"#),
                       "ToolCallItemView must not render a trailing `→` arrow")
        XCTAssertFalse(cardCode.contains(#"Text("ok")"#) || cardCode.contains(#""error" : "ok""#),
                       "ToolCallItemView must not render trailing `ok` / `error` text")
        XCTAssertTrue(cardCode.contains("StatusGlyph(") && cardCode.contains("animatesWork: model.status.isInFlight"),
                      "ToolCallItemView must render the in-flight spinner in the left `$` MonoCell slot via StatusGlyph")
        XCTAssertTrue(cardCode.contains(".accessibilityValue(model.status.accessibilityStatusText)"),
                      "ToolCallItemView must still expose status to VoiceOver after removing `→ ok` / `→ error`")

        let feedCode = try strippedCode("NanoTeams/Views/TeamBoard/TeamActivityFeedView.swift")
        let groupStart = try XCTUnwrap(feedCode.range(of: "struct ToolCallGroupRow"))
        let groupCode = String(feedCode[groupStart.lowerBound...])
        XCTAssertFalse(groupCode.contains(#"Text("→")"#) || groupCode.contains(#"Text("ok")"#),
                       "ToolCallGroupRow must not render trailing `→ ok`")
        XCTAssertTrue(groupCode.contains(".foregroundStyle(Colors.toolSuccess)"),
                      "ToolCallGroupRow summary must use calibrated Colors.toolSuccess")
        XCTAssertTrue(groupCode.contains("StatusGlyph("),
                      "ToolCallGroupRow `$` slot must use StatusGlyph/MonoCell to match ToolCallItemView")
        XCTAssertTrue(groupCode.contains(".accessibilityValue("),
                      "ToolCallGroupRow must expose completion status to VoiceOver")
    }
}
