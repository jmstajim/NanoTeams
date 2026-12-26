import CoreGraphics

// MARK: - Quick Capture Form Layout

extension QuickCaptureFormLogic {

    /// Pixel cap for the QuickCapture message field, derived from the panel's
    /// measured height. Kept in `Views/QuickCapture/` so `Services/Platform/QuickCaptureFormLogic.swift`
    /// never references view-layer `MessageComposerLayout` tokens.
    static func taskFieldMaxHeight(measuredFormHeight: CGFloat) -> CGFloat {
        let panelHeight: CGFloat = (measuredFormHeight.isFinite && measuredFormHeight > 0)
            ? measuredFormHeight
            : QuickCapturePanel.panelMinSize.height
        let halfPanel = panelHeight * 0.5
        return max(
            MessageComposerLayout.minPaneAnchoredFieldHeight,
            halfPanel - MessageComposerLayout.paneAnchoredFieldChrome
        )
    }
}
