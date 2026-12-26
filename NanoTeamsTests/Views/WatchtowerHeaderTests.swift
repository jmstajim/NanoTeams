import XCTest
@testable import NanoTeams

/// Tests the pure blink-gating policy of `WatchtowerHeader`. `shouldBlink` is
/// `nonisolated static`, so this suite needs no `@MainActor` and constructs no
/// view — sidestepping the sync-test main-actor abort gotcha (CLAUDE.md).
final class WatchtowerHeaderTests: XCTestCase {

    // MARK: - shouldBlink (finding #5: no forever-ticking TimelineView with nothing to animate)

    /// Motion allowed + pending work → blink (mount the `TimelineView`).
    func testShouldBlink_motionAllowedWithTasks_isTrue() {
        XCTAssertTrue(WatchtowerHeader.shouldBlink(reduceMotion: false, hasTasks: true))
    }

    /// Reduce Motion → static (steady) cursor, no blink — the `TimelineView` (and
    /// its forever 0.55s ticks) must not be mounted.
    func testShouldBlink_reduceMotion_isFalse() {
        XCTAssertFalse(WatchtowerHeader.shouldBlink(reduceMotion: true, hasTasks: true))
    }

    /// Empty inbox → no cursor is rendered at all, so no blink.
    func testShouldBlink_emptyInbox_isFalse() {
        XCTAssertFalse(WatchtowerHeader.shouldBlink(reduceMotion: false, hasTasks: false))
    }

    /// Both conditions failing → still no blink (no double-negative resurrection).
    func testShouldBlink_reduceMotionAndEmptyInbox_isFalse() {
        XCTAssertFalse(WatchtowerHeader.shouldBlink(reduceMotion: true, hasTasks: false))
    }

    // MARK: - headlineParts (pluralization: noun + verb agree in number)

    /// Single pending task → singular noun AND singular verb: "1 task needs you".
    /// Regression: the masthead previously hardcoded "tasks"/"need" → "1 tasks need you".
    func testHeadlineParts_oneTask_isSingular() {
        let parts = WatchtowerHeader.headlineParts(needsYouCount: 1)
        XCTAssertEqual(parts.prefix, "1 task ")
        XCTAssertEqual(parts.accent, "needs you")
        XCTAssertEqual(parts.prefix + parts.accent, "1 task needs you")
    }

    /// Multiple pending tasks → plural noun AND plural verb: "3 tasks need you".
    func testHeadlineParts_manyTasks_isPlural() {
        let parts = WatchtowerHeader.headlineParts(needsYouCount: 3)
        XCTAssertEqual(parts.prefix, "3 tasks ")
        XCTAssertEqual(parts.accent, "need you")
        XCTAssertEqual(parts.prefix + parts.accent, "3 tasks need you")
    }

    /// Boundary: exactly 2 is plural (only 1 is singular).
    func testHeadlineParts_twoTasks_isPlural() {
        let parts = WatchtowerHeader.headlineParts(needsYouCount: 2)
        XCTAssertEqual(parts.prefix, "2 tasks ")
        XCTAssertEqual(parts.accent, "need you")
    }

    /// Empty inbox → no count prefix, resting "all clear" phrase (no cursor target).
    func testHeadlineParts_emptyInbox_isAllClear() {
        let parts = WatchtowerHeader.headlineParts(needsYouCount: 0)
        XCTAssertEqual(parts.prefix, "")
        XCTAssertEqual(parts.accent, "all clear")
    }

    /// Defensive: a negative count (unreachable in practice) is treated as empty,
    /// not as a malformed "−1 tasks" headline.
    func testHeadlineParts_negativeCount_isAllClear() {
        let parts = WatchtowerHeader.headlineParts(needsYouCount: -1)
        XCTAssertEqual(parts.prefix, "")
        XCTAssertEqual(parts.accent, "all clear")
    }

    // MARK: - quickCaptureShortcuts

    /// Header shortcut hints stay in lockstep with the global Carbon hotkeys
    /// advertised by `QuickCaptureController.unclaimedHotkeyMessage`, the menu
    /// command table (`AppMenuCommand.quickTask`), and `KeyboardShortcutsSheetView`.
    func testQuickCaptureShortcuts_matchRegisteredGlobalHotkeys() throws {
        let hints = WatchtowerHeader.quickCaptureShortcuts
        XCTAssertEqual(hints.map(\.keys), ["⌃⌥⌘0", "⌃⌥⌘K"])
        XCTAssertEqual(Set(hints.map(\.id)).count, hints.count)
        XCTAssertEqual(hints.first?.keys.last, AppMenuCommand.quickTask.shortcutKey)

        let unclaimed = try XCTUnwrap(
            QuickCaptureController.unclaimedHotkeyMessage(
                openRegistered: false,
                clipRegistered: false
            )
        )
        let sheetURL = RatchetSourceScan.repoRoot
            .appendingPathComponent("NanoTeams/Views/Settings/KeyboardShortcutsSheetView.swift")
        let sheetCode = RatchetSourceScan.strippingLineComments(
            try String(contentsOf: sheetURL, encoding: .utf8)
        )
        for hint in hints {
            XCTAssertTrue(
                unclaimed.contains("\(hint.keys) (\(hint.title))"),
                "Expected '\(hint.keys) (\(hint.title))' in '\(unclaimed)'"
            )
            XCTAssertTrue(
                sheetCode.contains("\"\(hint.keys)\""),
                "Expected '\(hint.keys)' in KeyboardShortcutsSheetView.swift"
            )
        }
    }

    /// Each progressive density tier shortens or drops labels cleanly without changing key combos.
    func testQuickCaptureShortcuts_densityLabels() {
        XCTAssertEqual(WatchtowerHeader.ShortcutDensity.allCases, [.full, .compact, .keysOnly])
        let hints = WatchtowerHeader.quickCaptureShortcuts
        XCTAssertEqual(hints.map { $0.label(for: .full) }, ["Quick Capture", "Context"])
        XCTAssertEqual(hints.map { $0.label(for: .compact) }, ["Quick", "Context"])
        XCTAssertEqual(hints.map { $0.label(for: .keysOnly) }, [nil, nil])
    }

    /// Tooltip and VoiceOver copy keep both title and key glyphs so `.keysOnly` stays clear,
    /// and Context Capture notes another app because `ClipboardCaptureService` skips self-capture.
    func testQuickCaptureShortcuts_helpAndAccessibilityCarryTitleAndKeys() throws {
        let hints = WatchtowerHeader.quickCaptureShortcuts
        for hint in hints {
            XCTAssertTrue(hint.help.contains(hint.title), hint.help)
            XCTAssertTrue(hint.help.contains(hint.keys), hint.help)
            XCTAssertTrue(hint.accessibilityLabel.contains(hint.title), hint.accessibilityLabel)
            XCTAssertTrue(hint.accessibilityLabel.contains(hint.keys), hint.accessibilityLabel)
            XCTAssertFalse(hint.accessibilityHint.allSatisfy(\.isWhitespace))
        }

        let contextHint = try XCTUnwrap(hints.first { $0.id == "contextCapture" })
        XCTAssertTrue(contextHint.help.contains("another app"), contextHint.help)
        XCTAssertTrue(contextHint.accessibilityHint.contains("another app"), contextHint.accessibilityHint)
    }

    /// Pins that `WatchtowerHeader.body` renders all three density tiers through `ViewThatFits`
    /// with a single `Spacing.small` fallback gap (not a dead `quickCaptureShortcuts` constant).
    func testWatchtowerHeaderBody_wiresAllShortcutDensityTiersAndFallback() throws {
        let headerURL = RatchetSourceScan.repoRoot
            .appendingPathComponent("NanoTeams/Views/Watchtower/WatchtowerHeader.swift")
        let code = RatchetSourceScan.strippingLineComments(
            try String(contentsOf: headerURL, encoding: .utf8)
        )
        let body = try XCTUnwrap(
            RatchetSourceScan.functionBody(after: "var body: some View", in: code)
        )
        XCTAssertTrue(body.contains("ViewThatFits(in: .horizontal)"))
        XCTAssertTrue(body.contains("shortcutStrip(.full)"))
        XCTAssertTrue(body.contains("shortcutStrip(.compact)"))
        XCTAssertTrue(body.contains("shortcutStrip(.keysOnly)"))
        XCTAssertTrue(body.contains("frame(width: Spacing.small, height: 0)"))
        XCTAssertTrue(code.contains("Self.quickCaptureShortcuts"))
        XCTAssertTrue(code.contains(".help(hint.help)"))
        XCTAssertTrue(code.contains(".accessibilityLabel(hint.accessibilityLabel)"))
    }

    // MARK: - Narrow Watchtower Breakpoints (240pt detail beside 200pt sidebar)

    func testWatchtowerNarrowBreakpoints_compactAt240ptAndFullAtDefault() {
        let minDetailWidth = WindowLayout.mainMinWidth - WindowLayout.sidebarMinWidth
        XCTAssertEqual(minDetailWidth, 240)

        XCTAssertTrue(WatchtowerHeader.isNarrow(forWidth: minDetailWidth))
        XCTAssertFalse(WatchtowerHeader.isNarrow(forWidth: WatchtowerHeader.narrowBreakpoint))
        XCTAssertFalse(WatchtowerHeader.isNarrow(forWidth: nil))

        XCTAssertTrue(WatchtowerAutovisorCard.isCompactHeader(forWidth: minDetailWidth))
        XCTAssertFalse(WatchtowerAutovisorCard.isCompactHeader(forWidth: WatchtowerAutovisorCard.compactHeaderBreakpoint))
        XCTAssertFalse(WatchtowerAutovisorCard.isCompactHeader(forWidth: WindowLayout.mainMinWidth))
        XCTAssertFalse(WatchtowerAutovisorCard.isCompactHeader(forWidth: nil))

        XCTAssertTrue(WatchtowerTimeline.isCompactHeader(forWidth: minDetailWidth))
        XCTAssertFalse(WatchtowerTimeline.isCompactHeader(forWidth: WatchtowerTimeline.compactHeaderBreakpoint))
        XCTAssertFalse(WatchtowerTimeline.isCompactHeader(forWidth: WindowLayout.mainMinWidth))
        XCTAssertFalse(WatchtowerTimeline.isCompactHeader(forWidth: nil))
    }
}
