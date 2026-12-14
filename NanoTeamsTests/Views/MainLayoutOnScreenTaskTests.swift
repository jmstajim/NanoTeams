import SwiftUI
import XCTest

@testable import NanoTeams

/// `MainLayoutView.onScreenTaskID` — the mirror that tells `PrefixCacheReporter` which task the
/// user is actually LOOKING at.
///
/// Worth its own pin because the alternative it replaced (`NTMSOrchestrator.activeTaskID`) is
/// "last task ever opened", is never reset to nil, and is written by the Autovisor pane's own
/// `switchTask(to:)` — so a manager waking every 60 s would banner about its cache misses while
/// the user sat on the Watchtower.
@MainActor
final class MainLayoutOnScreenTaskTests: XCTestCase {

    private let managerID = 99

    func testTaskDestination_mirrorsThatTask() {
        XCTAssertEqual(
            MainLayoutView.onScreenTaskID(for: .task(7), autovisorTaskID: managerID), 7)
    }

    /// The manager's chat is a real on-screen task even though it is hidden from every task
    /// enumeration — while the user is reading it, its misses are the ones worth a banner.
    func testAutovisorDestination_mirrorsTheManagerTask() {
        XCTAssertEqual(
            MainLayoutView.onScreenTaskID(for: .autovisor, autovisorTaskID: managerID), managerID)
    }

    /// Before `ensureAutovisorTask` has run there is no manager task to mirror.
    func testAutovisorDestination_beforeTheManagerExists_isNil() {
        XCTAssertNil(MainLayoutView.onScreenTaskID(for: .autovisor, autovisorTaskID: nil))
    }

    /// The Watchtower is nobody's task. A banner fired here would be about work the user is not
    /// looking at.
    func testWatchtowerAndNoSelection_areNotATask() {
        XCTAssertNil(
            MainLayoutView.onScreenTaskID(for: .watchtower, autovisorTaskID: managerID))
        XCTAssertNil(MainLayoutView.onScreenTaskID(for: nil, autovisorTaskID: managerID))
    }

    // MARK: - Window Minimum Width & Narrow-Layout Invariants

    func testWindowLayoutMinimumWidthAndSplitTokens() {
        XCTAssertEqual(WindowLayout.mainMinWidth, 440)
        XCTAssertLessThanOrEqual(WindowLayout.mainMinWidth, WindowLayout.mainDefaultWidth)
        XCTAssertEqual(WindowLayout.sidebarMinWidth, 200)
        XCTAssertEqual(WindowLayout.teamBoardActivityMinWidth, 200)
        XCTAssertEqual(WindowLayout.teamBoardGraphMinWidth, 160)
        XCTAssertEqual(
            WindowLayout.teamBoardSplitMinWidth,
            WindowLayout.teamBoardActivityMinWidth + WindowLayout.teamBoardGraphMinWidth
        )
        XCTAssertGreaterThanOrEqual(
            WindowLayout.mainMinWidth,
            WindowLayout.sidebarMinWidth + WindowLayout.teamBoardActivityMinWidth
        )
    }

    func testMainWindowGroup_enforcesContentMinSizeResizability() throws {
        let appURL = RatchetSourceScan.repoRoot
            .appendingPathComponent("NanoTeams/App/NanoTeamsApp.swift")
        let code = RatchetSourceScan.strippingLineComments(
            try String(contentsOf: appURL, encoding: .utf8)
        )
        XCTAssertTrue(
            code.contains(".windowResizability(.contentMinSize)"),
            "Main WindowGroup must opt into .windowResizability(.contentMinSize) so AppKit respects WindowLayout.mainMinWidth"
        )
    }

    func testSidebarSplitLayoutColumnWidths_neverOverflowAtMinWidthOrDefault() {
        // At 440pt minimum window width with sidebar open: 200pt sidebar + 240pt detail.
        let atMin = SidebarSplitLayout.columnWidths(
            totalWidth: WindowLayout.mainMinWidth,
            hasSidebar: true,
            minSidebarWidth: WindowLayout.sidebarMinWidth,
            idealSidebarWidth: WindowLayout.sidebarIdealWidth,
            detailMinWidth: WindowLayout.teamBoardActivityMinWidth
        )
        XCTAssertEqual(atMin.sidebar, 200)
        XCTAssertEqual(atMin.detail, 240)
        XCTAssertEqual(atMin.sidebar + atMin.detail, WindowLayout.mainMinWidth)

        // Even if detail reports a larger minimum (e.g. 360pt split), strictly partition bounds.
        let oversizedDetail = SidebarSplitLayout.columnWidths(
            totalWidth: WindowLayout.mainMinWidth,
            hasSidebar: true,
            minSidebarWidth: WindowLayout.sidebarMinWidth,
            idealSidebarWidth: WindowLayout.sidebarIdealWidth,
            detailMinWidth: WindowLayout.teamBoardSplitMinWidth
        )
        XCTAssertEqual(oversizedDetail.sidebar, 200)
        XCTAssertEqual(oversizedDetail.detail, 240)
        XCTAssertEqual(oversizedDetail.sidebar + oversizedDetail.detail, WindowLayout.mainMinWidth)

        // Collapsed sidebar at 440pt gives detail the full 440pt (>= 360pt split floor).
        let collapsed = SidebarSplitLayout.columnWidths(
            totalWidth: WindowLayout.mainMinWidth,
            hasSidebar: false,
            minSidebarWidth: WindowLayout.sidebarMinWidth,
            idealSidebarWidth: WindowLayout.sidebarIdealWidth,
            detailMinWidth: WindowLayout.teamBoardActivityMinWidth
        )
        XCTAssertEqual(collapsed.sidebar, 0)
        XCTAssertEqual(collapsed.detail, WindowLayout.mainMinWidth)

        // Default width (760pt) gives sidebar its full ideal 256pt width.
        let atDefault = SidebarSplitLayout.columnWidths(
            totalWidth: WindowLayout.mainDefaultWidth,
            hasSidebar: true,
            minSidebarWidth: WindowLayout.sidebarMinWidth,
            idealSidebarWidth: WindowLayout.sidebarIdealWidth,
            detailMinWidth: WindowLayout.teamBoardActivityMinWidth
        )
        XCTAssertEqual(atDefault.sidebar, WindowLayout.sidebarIdealWidth)
        XCTAssertEqual(atDefault.detail, WindowLayout.mainDefaultWidth - WindowLayout.sidebarIdealWidth)

        // Defensive sub-minimum / non-finite widths never exceed total width or produce NaN.
        for width: CGFloat in [0, 120, -10, .nan, .infinity] {
            let result = SidebarSplitLayout.columnWidths(
                totalWidth: width,
                hasSidebar: true,
                minSidebarWidth: WindowLayout.sidebarMinWidth,
                idealSidebarWidth: WindowLayout.sidebarIdealWidth,
                detailMinWidth: WindowLayout.teamBoardActivityMinWidth
            )
            let expectedSum = width.isFinite ? max(0, width) : 0
            XCTAssertTrue(result.sidebar.isFinite && result.detail.isFinite)
            XCTAssertGreaterThanOrEqual(result.sidebar, 0)
            XCTAssertGreaterThanOrEqual(result.detail, 0)
            XCTAssertEqual(result.sidebar + result.detail, expectedSum, accuracy: 0.001)
        }
    }

    func testTeamBoardRightRailSuppressionAndToggleAtMinWidth() {
        // Before first geometry measurement, rail stays suppressed so min-width probe stays at 200pt.
        XCTAssertFalse(TeamBoardView.shouldRenderRightRail(isGraphPanelVisible: true, availableWidth: nil))
        // At 240pt detail (440pt window with 200pt sidebar), HSplitView would overflow -> suppressed.
        XCTAssertFalse(TeamBoardView.shouldRenderRightRail(isGraphPanelVisible: true, availableWidth: 240))
        XCTAssertFalse(TeamBoardView.shouldRenderRightRail(isGraphPanelVisible: true, availableWidth: 359))
        // At 360pt+ (or 440pt with sidebar collapsed), Chat + Graph fit cleanly -> rendered.
        XCTAssertTrue(TeamBoardView.shouldRenderRightRail(isGraphPanelVisible: true, availableWidth: 360))
        XCTAssertTrue(TeamBoardView.shouldRenderRightRail(isGraphPanelVisible: true, availableWidth: 440))
        XCTAssertFalse(TeamBoardView.shouldRenderRightRail(isGraphPanelVisible: false, availableWidth: 440))

        // Tapping right-panel toggle at 240pt (width-suppressed) collapses sidebar so split can open.
        let openFromNarrow = TeamBoardView.toggleRightPanel(isGraphPanelVisible: true, availableWidth: 240)
        XCTAssertEqual(
            openFromNarrow,
            TeamBoardView.RightPanelToggleResult(nextGraphPanelVisible: true, shouldCollapseSidebar: true)
        )

        // Tapping when already rendered hides it without touching the sidebar.
        let hideWhenRendered = TeamBoardView.toggleRightPanel(isGraphPanelVisible: true, availableWidth: 440)
        XCTAssertEqual(
            hideWhenRendered,
            TeamBoardView.RightPanelToggleResult(nextGraphPanelVisible: false, shouldCollapseSidebar: false)
        )

        // Tapping when hidden with ample room shows it without touching the sidebar.
        let showWhenWide = TeamBoardView.toggleRightPanel(isGraphPanelVisible: false, availableWidth: 440)
        XCTAssertEqual(
            showWhenWide,
            TeamBoardView.RightPanelToggleResult(nextGraphPanelVisible: true, shouldCollapseSidebar: false)
        )
    }

    func testTeamBoardTopBarAndStatusBarCompactBreakpoints() {
        XCTAssertTrue(TeamBoardTopBar<EmptyView>.isCompact(forWidth: 240))
        XCTAssertFalse(TeamBoardTopBar<EmptyView>.isCompact(forWidth: TeamBoardTopBar<EmptyView>.compactBreakpoint))
        XCTAssertFalse(TeamBoardTopBar<EmptyView>.isCompact(forWidth: 440))
        XCTAssertFalse(TeamBoardTopBar<EmptyView>.isCompact(forWidth: nil))

        XCTAssertTrue(TerminalStatusBar.isCompact(forWidth: WindowLayout.mainMinWidth))
        XCTAssertFalse(TerminalStatusBar.isCompact(forWidth: TerminalStatusBar.compactBreakpoint))
        XCTAssertFalse(TerminalStatusBar.isCompact(forWidth: WindowLayout.mainDefaultWidth))
        XCTAssertFalse(TerminalStatusBar.isCompact(forWidth: nil))
    }

    func testRecipientChipRowNarrowTruncationAndScrollAnchor() {
        XCTAssertEqual(RecipientChipRow<String, EmptyView>.scrollAnchor(chipCount: 0), .leading)
        XCTAssertEqual(RecipientChipRow<String, EmptyView>.scrollAnchor(chipCount: 1), .leading)
        XCTAssertEqual(RecipientChipRow<String, EmptyView>.scrollAnchor(chipCount: 2), .center)

        XCTAssertEqual(RecipientChipRow<String, EmptyView>.maxPillWidth(forContainerWidth: 195.8), 195)
        XCTAssertNil(RecipientChipRow<String, EmptyView>.maxPillWidth(forContainerWidth: 0))
        XCTAssertNil(RecipientChipRow<String, EmptyView>.maxPillWidth(forContainerWidth: -20))
        XCTAssertNil(RecipientChipRow<String, EmptyView>.maxPillWidth(forContainerWidth: .nan))
        XCTAssertNil(RecipientChipRow<String, EmptyView>.maxPillWidth(forContainerWidth: .infinity))
    }
}
