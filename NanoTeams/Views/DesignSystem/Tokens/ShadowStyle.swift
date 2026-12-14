import SwiftUI

/// Composite shadow token — bundles (color, radius, x, y) together so call sites
/// can't mix-and-match components from different shadow styles.
nonisolated struct ShadowStyle {
    let color: Color
    let radius: CGFloat
    let x: CGFloat
    let y: CGFloat

    // Flat terminal: depth comes from borders + the surface ladder, not blur.
    // Only modals/popovers keep a real drop shadow.

    /// Flat hairline — default resting card/pane (depth is the 1pt border, zero shadow)
    static let card = ShadowStyle(color: .clear, radius: 0, x: 0, y: 0)
    /// Elevated — modals, popovers, dragging
    static let elevated = ShadowStyle(color: .black.opacity(0.45), radius: 12, x: 0, y: 8)
}

extension View {
    /// Apply a shadow style token.
    func shadow(_ style: ShadowStyle) -> some View {
        shadow(color: style.color, radius: style.radius, x: style.x, y: style.y)
    }
}
