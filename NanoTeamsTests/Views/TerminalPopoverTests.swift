import AppKit
import SwiftUI
import XCTest
@testable import NanoTeams

/// Tests for `TerminalPopover` — pure screen-space placement math, borderless `NSPanel`
/// behavior (key focus, Escape dismissal, nested child popovers, Rule #50 no-mask shadow),
/// and the structural regression pin keeping native rounded `.popover(` out of `Views/`.
@MainActor
final class TerminalPopoverTests: XCTestCase {

    private var trackedWindows: [NSWindow] = []

    override func tearDown() async throws {
        for window in trackedWindows.reversed() {
            for child in window.childWindows ?? [] {
                window.removeChildWindow(child)
                child.orderOut(nil)
                child.close()
            }
            window.orderOut(nil)
            window.close()
        }
        trackedWindows.removeAll()
        try await super.tearDown()
    }

    private func track<W: NSWindow>(_ window: W) -> W {
        trackedWindows.append(window)
        return window
    }

    // MARK: - TerminalPopoverLayout (4 edges)

    func testLayoutPlacesPopoverOnAllFourPreferredEdgesWhenRoomAvailable() {
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let anchor = CGRect(x: 700, y: 450, width: 40, height: 28)
        let size = CGSize(width: 260, height: 180)
        let gap = TerminalPopoverLayout.defaultGap

        let bottom = TerminalPopoverLayout.frame(
            anchor: anchor, contentSize: size, preferredEdge: .bottom, visibleFrame: screen
        )
        XCTAssertEqual(bottom.maxY, anchor.minY - gap, accuracy: 0.5, ".bottom opens below anchor")
        XCTAssertEqual(bottom.midX, anchor.midX, accuracy: 1.0)
        XCTAssertEqual(bottom.size, size)

        let top = TerminalPopoverLayout.frame(
            anchor: anchor, contentSize: size, preferredEdge: .top, visibleFrame: screen
        )
        XCTAssertEqual(top.minY, anchor.maxY + gap, accuracy: 0.5, ".top opens above anchor")
        XCTAssertEqual(top.midX, anchor.midX, accuracy: 1.0)

        let trailing = TerminalPopoverLayout.frame(
            anchor: anchor, contentSize: size, preferredEdge: .trailing, visibleFrame: screen
        )
        XCTAssertEqual(trailing.minX, anchor.maxX + gap, accuracy: 0.5, ".trailing opens to the right")
        XCTAssertEqual(trailing.midY, anchor.midY, accuracy: 1.0)

        let leading = TerminalPopoverLayout.frame(
            anchor: anchor, contentSize: size, preferredEdge: .leading, visibleFrame: screen
        )
        XCTAssertEqual(leading.maxX, anchor.minX - gap, accuracy: 0.5, ".leading opens to the left")
        XCTAssertEqual(leading.midY, anchor.midY, accuracy: 1.0)
    }

    // MARK: - Edge flipping on screen overflow

    func testLayoutFlipsOppositeEdgeWhenPreferredSideOverflowsScreen() {
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let size = CGSize(width: 260, height: 200)
        let gap = TerminalPopoverLayout.defaultGap

        // Anchor near bottom edge with `.bottom` -> flips above.
        let nearBottom = CGRect(x: 500, y: 40, width: 32, height: 28)
        let flippedUp = TerminalPopoverLayout.frame(
            anchor: nearBottom, contentSize: size, preferredEdge: .bottom, visibleFrame: screen
        )
        XCTAssertEqual(flippedUp.minY, nearBottom.maxY + gap, accuracy: 0.5)

        // Anchor near top edge with `.top` -> flips below.
        let nearTop = CGRect(x: 500, y: 840, width: 32, height: 28)
        let flippedDown = TerminalPopoverLayout.frame(
            anchor: nearTop, contentSize: size, preferredEdge: .top, visibleFrame: screen
        )
        XCTAssertEqual(flippedDown.maxY, nearTop.minY - gap, accuracy: 0.5)

        // Anchor near right edge with `.trailing` -> flips left.
        let nearRight = CGRect(x: 1380, y: 450, width: 32, height: 28)
        let flippedLeft = TerminalPopoverLayout.frame(
            anchor: nearRight, contentSize: size, preferredEdge: .trailing, visibleFrame: screen
        )
        XCTAssertEqual(flippedLeft.maxX, nearRight.minX - gap, accuracy: 0.5)

        // Anchor near left edge with `.leading` -> flips right.
        let nearLeft = CGRect(x: 20, y: 450, width: 32, height: 28)
        let flippedRight = TerminalPopoverLayout.frame(
            anchor: nearLeft, contentSize: size, preferredEdge: .leading, visibleFrame: screen
        )
        XCTAssertEqual(flippedRight.minX, nearLeft.maxX + gap, accuracy: 0.5)
    }

    // MARK: - Multi-monitor clamping & dynamic growth

    func testLayoutClampsInsideSecondaryMonitorVisibleFrame() {
        let secondary = CGRect(x: 1920, y: 100, width: 1280, height: 720)
        let inset = TerminalPopoverLayout.defaultScreenInset
        let size = CGSize(width: 300, height: 180)

        // Anchor flush against right edge of secondary display -> clamped inside right inset.
        let rightEdgeAnchor = CGRect(x: 3170, y: 740, width: 28, height: 28)
        let clampedRight = TerminalPopoverLayout.frame(
            anchor: rightEdgeAnchor, contentSize: size, preferredEdge: .bottom, visibleFrame: secondary
        )
        XCTAssertLessThanOrEqual(clampedRight.maxX, secondary.maxX - inset + 0.5)
        XCTAssertGreaterThanOrEqual(clampedRight.minX, secondary.minX + inset - 0.5)

        // Anchor flush against left edge -> clamped inside left inset.
        let leftEdgeAnchor = CGRect(x: 1924, y: 740, width: 28, height: 28)
        let clampedLeft = TerminalPopoverLayout.frame(
            anchor: leftEdgeAnchor, contentSize: size, preferredEdge: .bottom, visibleFrame: secondary
        )
        XCTAssertGreaterThanOrEqual(clampedLeft.minX, secondary.minX + inset - 0.5)
    }

    func testDynamicHeightGrowthStaysAnchoredToTriggerEdge() {
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let statusBarAnchor = CGRect(x: 600, y: 30, width: 120, height: 22)

        let shortAbove = TerminalPopoverLayout.frame(
            anchor: statusBarAnchor, contentSize: CGSize(width: 320, height: 120),
            preferredEdge: .top, visibleFrame: screen
        )
        let tallAbove = TerminalPopoverLayout.frame(
            anchor: statusBarAnchor, contentSize: CGSize(width: 320, height: 280),
            preferredEdge: .top, visibleFrame: screen
        )
        XCTAssertEqual(shortAbove.minY, tallAbove.minY, "`.top` popover grows upward with minY pinned")
        XCTAssertGreaterThan(tallAbove.maxY, shortAbove.maxY)

        let topBarAnchor = CGRect(x: 800, y: 820, width: 28, height: 28)
        let shortBelow = TerminalPopoverLayout.frame(
            anchor: topBarAnchor, contentSize: CGSize(width: 264, height: 180),
            preferredEdge: .bottom, visibleFrame: screen
        )
        let tallBelow = TerminalPopoverLayout.frame(
            anchor: topBarAnchor, contentSize: CGSize(width: 264, height: 340),
            preferredEdge: .bottom, visibleFrame: screen
        )
        XCTAssertEqual(shortBelow.maxY, tallBelow.maxY, "`.bottom` popover grows downward with maxY pinned")
        XCTAssertLessThan(tallBelow.minY, shortBelow.minY)
    }

    func testLayoutSanitizesZeroAndNonFiniteSizesAndEmptyScreenBounds() {
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let anchor = CGRect(x: 400, y: 400, width: 28, height: 28)

        for degenerate in [
            CGSize.zero,
            CGSize(width: -10, height: -5),
            CGSize(width: CGFloat.nan, height: CGFloat.infinity),
        ] {
            let rect = TerminalPopoverLayout.frame(
                anchor: anchor, contentSize: degenerate, preferredEdge: .bottom, visibleFrame: screen
            )
            XCTAssertTrue(rect.origin.x.isFinite && rect.origin.y.isFinite)
            XCTAssertGreaterThanOrEqual(rect.width, 1)
            XCTAssertGreaterThanOrEqual(rect.height, 1)
        }

        let noBounds = TerminalPopoverLayout.frame(
            anchor: anchor, contentSize: CGSize(width: 200, height: 100),
            preferredEdge: .bottom, visibleFrame: .zero
        )
        XCTAssertTrue(noBounds.origin.x.isFinite && noBounds.origin.y.isFinite)
        XCTAssertEqual(noBounds.size, CGSize(width: 200, height: 100))
    }

    func testLayoutWhenNeitherSideFits_picksSideWithMoreRoomAndClamps() {
        let inset = TerminalPopoverLayout.defaultScreenInset
        let screen = CGRect(x: 0, y: 0, width: 320, height: 220)
        let oversized = CGSize(width: 260, height: 180)

        // More room above than below while preferring .bottom: picks above and clamps inside top inset.
        let lowerAnchor = CGRect(x: 100, y: 50, width: 20, height: 20)
        let placedAbove = TerminalPopoverLayout.frame(
            anchor: lowerAnchor, contentSize: oversized, preferredEdge: .bottom, visibleFrame: screen
        )
        XCTAssertEqual(placedAbove.maxY, screen.maxY - inset, accuracy: 0.5)

        // More room below than above while preferring .top: picks below and clamps inside bottom inset.
        let upperAnchor = CGRect(x: 100, y: 150, width: 20, height: 20)
        let placedBelow = TerminalPopoverLayout.frame(
            anchor: upperAnchor, contentSize: oversized, preferredEdge: .top, visibleFrame: screen
        )
        XCTAssertEqual(placedBelow.minY, screen.minY + inset, accuracy: 0.5)

        // Equal room while preferring .top: tie breaks to the preferred high side.
        let centeredAnchor = CGRect(x: 150, y: 100, width: 20, height: 20)
        let tieTop = TerminalPopoverLayout.frame(
            anchor: centeredAnchor, contentSize: oversized, preferredEdge: .top, visibleFrame: screen
        )
        XCTAssertEqual(tieTop.maxY, screen.maxY - inset, accuracy: 0.5)

        // Equal room while preferring .bottom: tie breaks to the preferred low side.
        let tieBottom = TerminalPopoverLayout.frame(
            anchor: centeredAnchor, contentSize: oversized, preferredEdge: .bottom, visibleFrame: screen
        )
        XCTAssertEqual(tieBottom.minY, screen.minY + inset, accuracy: 0.5)

        // Horizontal: more room on the trailing side while preferring .leading.
        let leftAnchor = CGRect(x: 50, y: 100, width: 20, height: 20)
        let placedRight = TerminalPopoverLayout.frame(
            anchor: leftAnchor, contentSize: oversized, preferredEdge: .leading, visibleFrame: screen
        )
        XCTAssertEqual(placedRight.maxX, screen.maxX - inset, accuracy: 0.5)

        // Horizontal: more room on the leading side while preferring .trailing.
        let rightAnchor = CGRect(x: 250, y: 100, width: 20, height: 20)
        let placedLeft = TerminalPopoverLayout.frame(
            anchor: rightAnchor, contentSize: oversized, preferredEdge: .trailing, visibleFrame: screen
        )
        XCTAssertEqual(placedLeft.minX, screen.minX + inset, accuracy: 0.5)
    }

    // MARK: - TerminalPopoverPanel AppKit invariants

    func testPanelInvariantsSupportTextFocusShadowAndEscapeDismissal() throws {
        let panel = track(TerminalPopoverPanel(contentRect: NSRect(x: 100, y: 100, width: 264, height: 200)))

        XCTAssertTrue(panel.styleMask.contains(.borderless))
        XCTAssertTrue(panel.styleMask.contains(.nonactivatingPanel))
        XCTAssertTrue(panel.canBecomeKey, "must accept key focus for search TextField / prompt TextEditor")
        XCTAssertFalse(panel.canBecomeMain, "must not steal main-window status from parent")
        XCTAssertFalse(panel.isOpaque)
        XCTAssertEqual(panel.backgroundColor, .clear)
        XCTAssertTrue(panel.hasShadow)
        XCTAssertEqual(panel.animationBehavior, .none)
        XCTAssertFalse(panel.isReleasedWhenClosed)

        var dismissCount = 0
        panel.onDismissRequested = { dismissCount += 1 }
        panel.cancelOperation(nil)
        XCTAssertEqual(dismissCount, 1)

        let escEvent = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: panel.windowNumber,
            context: nil,
            characters: "\u{1B}",
            charactersIgnoringModifiers: "\u{1B}",
            isARepeat: false,
            keyCode: 53
        ))
        panel.keyDown(with: escEvent)
        XCTAssertEqual(dismissCount, 2)
    }

    func testNestedChildPopoverSubtreeHelpersRecognizeDescendantsAndExcludeUnrelatedWindows() {
        let host = track(NSWindow(
            contentRect: NSRect(x: 100, y: 100, width: 600, height: 400),
            styleMask: [.titled], backing: .buffered, defer: false
        ))
        host.isReleasedWhenClosed = false

        let outer = track(TerminalPopoverPanel(contentRect: NSRect(x: 150, y: 150, width: 380, height: 240)))
        let inner = track(TerminalPopoverPanel(contentRect: NSRect(x: 200, y: 200, width: 260, height: 100)))
        let unrelated = track(NSWindow(
            contentRect: NSRect(x: 900, y: 100, width: 300, height: 200),
            styleMask: [.titled], backing: .buffered, defer: false
        ))
        unrelated.isReleasedWhenClosed = false

        host.addChildWindow(outer, ordered: .above)
        XCTAssertFalse(TerminalPopoverPanel.hasChildPopover(in: outer))

        outer.addChildWindow(inner, ordered: .above)
        XCTAssertTrue(TerminalPopoverPanel.hasChildPopover(in: outer))
        XCTAssertFalse(TerminalPopoverPanel.hasChildPopover(in: inner))
        XCTAssertTrue(TerminalPopoverPanel.isWindow(outer, inSubtreeOf: outer))
        XCTAssertTrue(TerminalPopoverPanel.isWindow(inner, inSubtreeOf: outer))
        XCTAssertFalse(TerminalPopoverPanel.isWindow(host, inSubtreeOf: outer))
        XCTAssertFalse(TerminalPopoverPanel.isWindow(unrelated, inSubtreeOf: outer))
        XCTAssertFalse(TerminalPopoverPanel.isWindow(nil, inSubtreeOf: outer))
    }

    func testContainsScreenPoint_checksVisibleRootAndDescendantWindows() {
        final class VisibilityStubWindow: NSWindow {
            var stubbedVisible = false
            override var isVisible: Bool { stubbedVisible }
        }

        let outer = track(VisibilityStubWindow(
            contentRect: NSRect(x: 100, y: 100, width: 200, height: 150),
            styleMask: [.borderless], backing: .buffered, defer: false
        ))
        let inner = track(VisibilityStubWindow(
            contentRect: NSRect(x: 400, y: 100, width: 120, height: 100),
            styleMask: [.borderless], backing: .buffered, defer: false
        ))
        outer.isReleasedWhenClosed = false
        inner.isReleasedWhenClosed = false
        outer.addChildWindow(inner, ordered: .above)

        let insideOuter = CGPoint(x: 150, y: 150)
        let insideInner = CGPoint(x: 450, y: 150)
        let outsideBoth = CGPoint(x: 900, y: 900)

        // Hidden windows never claim screen points.
        XCTAssertFalse(TerminalPopoverPanel.containsScreenPoint(insideOuter, inSubtreeOf: outer))
        XCTAssertFalse(TerminalPopoverPanel.containsScreenPoint(insideInner, inSubtreeOf: outer))

        // Hidden root still recurses into visible descendant windows.
        inner.stubbedVisible = true
        XCTAssertFalse(TerminalPopoverPanel.containsScreenPoint(insideOuter, inSubtreeOf: outer))
        XCTAssertTrue(TerminalPopoverPanel.containsScreenPoint(insideInner, inSubtreeOf: outer))

        outer.stubbedVisible = true
        XCTAssertTrue(TerminalPopoverPanel.containsScreenPoint(insideOuter, inSubtreeOf: outer))
        XCTAssertTrue(TerminalPopoverPanel.containsScreenPoint(insideInner, inSubtreeOf: outer))
        XCTAssertFalse(TerminalPopoverPanel.containsScreenPoint(outsideBoth, inSubtreeOf: outer))
    }

    // MARK: - Structural regression pins

    /// Every popover under `NanoTeams/Views/` must use `.terminalPopover(...)` so macOS's
    /// rounded speech-bubble `.popover(` never creeps back in. Matches SwiftUI modifier calls
    /// (`.popover(` not preceded by an identifier character, so `AutovisorGoalLintCopy.popover(for:)`
    /// is not misclassified).
    func testNoNativeSwiftUIPopoverRemainsInViews() throws {
        let viewsRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("NanoTeams/Views")

        let enumerator = try XCTUnwrap(FileManager.default.enumerator(
            at: viewsRoot,
            includingPropertiesForKeys: nil
        ))
        let pattern = try NSRegularExpression(pattern: #"(?<![A-Za-z0-9_])\.popover\("#)

        // Discriminating control: catches SwiftUI `.popover(` and ignores helper methods.
        XCTAssertTrue(Self.matches(pattern, in: "        .popover(isPresented: $isShowing) {"))
        XCTAssertFalse(Self.matches(pattern, in: "        let base = AutovisorGoalLintCopy.popover(for: findings)"))

        var offenders: [String] = []
        var scanned = 0
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            scanned += 1
            let text = try String(contentsOf: url, encoding: .utf8)
            for (index, rawLine) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                let code = RatchetSourceScan.strippingLineComments(String(rawLine))
                if Self.matches(pattern, in: code) {
                    let relative = url.path.replacingOccurrences(of: viewsRoot.path + "/", with: "")
                    offenders.append("\(relative):\(index + 1)")
                }
            }
        }

        XCTAssertGreaterThan(scanned, 100, "Views scan stopped walking files")
        XCTAssertTrue(
            offenders.isEmpty,
            "Native `.popover(` draws macOS rounded bubbles and arrows; use `.terminalPopover(` instead:\n"
                + offenders.sorted().joined(separator: "\n")
        )
    }

    private static func matches(_ regex: NSRegularExpression, in text: String) -> Bool {
        let ns = text as NSString
        return regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) != nil
    }

    /// Rule #50 guard: `TerminalPopover.swift` keeps square zero-radius chrome without
    /// `masksToBounds` / `cornerRadius` or ViewBuilder `.background` on the anchor modifier.
    func testTerminalPopoverUsesSquareUnmaskedChrome() throws {
        let source = try String(
            contentsOf: URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent("NanoTeams/Views/DesignSystem/TerminalPopover.swift"),
            encoding: .utf8
        )
        let stripped = source
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { RatchetSourceScan.strippingLineComments(String($0)) }
            .joined(separator: "\n")

        XCTAssertFalse(stripped.contains("masksToBounds"), "must not mask layer (CLAUDE.md #50)")
        XCTAssertFalse(stripped.contains("cornerRadius"), "popovers must stay 0pt square")
        XCTAssertFalse(stripped.contains(".clipShape("), "must not clipShape scrollview hosts (CLAUDE.md #50)")
        XCTAssertTrue(stripped.contains("content.overlay {"), "anchor must attach via .overlay (CLAUDE.md #50)")
    }
}
