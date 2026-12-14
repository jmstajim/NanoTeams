import SwiftUI

/// Reusable animation presets (respect Reduce Motion when applied via modifier).
/// Capped at 120ms with zero spring/bounce gimmicks per `DesignSystem/SKILL.md`.
nonisolated enum Animations {
    /// Quick animation for micro-interactions (<= 120ms mechanical responsiveness)
    static let quick = Animation.easeOut(duration: 0.12)
    /// Reduced motion alternative - simple fade
    static let reducedMotion = Animation.easeInOut(duration: 0.12)
}

// MARK: - Reduce Motion Animation Modifier

/// Animation modifier that respects the Reduce Motion accessibility setting
struct ReduceMotionAnimationModifier<V: Equatable>: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let animation: Animation
    let value: V

    func body(content: Content) -> some View {
        content
            .animation(
                reduceMotion ? Animations.reducedMotion : animation,
                value: value
            )
    }
}

extension View {
    /// Apply animation that respects Reduce Motion accessibility setting
    func animationWithReduceMotion<V: Equatable>(
        _ animation: Animation = Animations.quick,
        value: V
    ) -> some View {
        modifier(ReduceMotionAnimationModifier(animation: animation, value: value))
    }
}
