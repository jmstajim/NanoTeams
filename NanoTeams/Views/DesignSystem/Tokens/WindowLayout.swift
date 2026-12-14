import SwiftUI

/// Main window, sidebar, and team-board panel layout constants.
nonisolated enum WindowLayout {
    /// Default main window width
    static let mainDefaultWidth: CGFloat = 760
    /// Default main window height
    static let mainDefaultHeight: CGFloat = 700
    /// Minimum main window width — fits the 200pt sidebar rail beside a 240pt
    /// Team Board or Watchtower pane without clipping (and 440pt full detail
    /// when the sidebar is collapsed, allowing Chat + Graph side by side).
    static let mainMinWidth: CGFloat = 440
    /// Minimum main window height
    static let mainMinHeight: CGFloat = 360

    /// Minimum sidebar width when the window narrows while the rail stays visible.
    static let sidebarMinWidth: CGFloat = 200
    /// Ideal sidebar width — compact Phosphor Tiling rail (256pt).
    static let sidebarIdealWidth: CGFloat = 256
    /// Minimum width for the activity panel in HSplitView (also pins narrow approval-card layout tests).
    static let teamBoardActivityMinWidth: CGFloat = 200
    /// Minimum width for the graph / inspector rail in HSplitView.
    static let teamBoardGraphMinWidth: CGFloat = 160
    /// Minimum Team Board pane width required to render Chat + Graph/Inspector side by side.
    static let teamBoardSplitMinWidth: CGFloat = teamBoardActivityMinWidth + teamBoardGraphMinWidth
}
