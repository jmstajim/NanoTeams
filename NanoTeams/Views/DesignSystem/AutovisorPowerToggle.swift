import SwiftUI

/// Flat square on/off control for the Autovisor. Crisp tiling tile with a
/// power glyph when on, dim outlined tile when off — zero glow or scale bounce.
struct AutovisorPowerToggle: View {
    let isOn: Bool
    let isRunning: Bool
    let action: () -> Void

    private let size: CGFloat = 46
    @State private var isHovered = false

    private struct Chrome {
        let fill: Color
        let border: Color
        let icon: Color
    }

    private var chrome: Chrome {
        if isOn {
            return Chrome(fill: Colors.success, border: Colors.success, icon: Colors.textOnAccent)
        }
        if isHovered {
            return Chrome(fill: Colors.surfaceHover, border: Colors.borderStrong, icon: Colors.textPrimary)
        }
        return Chrome(
            fill: Colors.surfaceElevated,
            border: Colors.borderSubtle.opacity(0.55),
            icon: Colors.textSecondary
        )
    }

    var body: some View {
        let palette = chrome
        Button(action: action) {
            ZStack {
                RoundedRectangle.squircle(CornerRadius.small)
                    .fill(palette.fill)
                    .overlay(
                        RoundedRectangle.squircle(CornerRadius.small)
                            .strokeBorder(palette.border, lineWidth: Spacing.hairline)
                    )
                Image(systemName: "power")
                    .font(Typography.termXl.weight(.bold))
                    .foregroundStyle(palette.icon)
            }
            .frame(width: size, height: size)
            .opacity(isOn && isHovered ? 0.90 : 1)
            .animationWithReduceMotion(Animations.quick, value: isOn)
            .animationWithReduceMotion(Animations.quick, value: isHovered)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .trackHover($isHovered)
        .accessibilityLabel(isOn ? "Autovisor is on" : "Autovisor is off")
        .accessibilityHint("Turns the per-folder automated supervisor on or off")
    }
}
