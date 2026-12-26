import SwiftUI

// MARK: - Theme Settings View

/// Dedicated Settings tab that owns the single unified theme picker.
///
/// The grid is `ForEach(Theme.allCases)` and each tile's swatch is drawn from the
/// theme's own palette, so a theme added to the enum appears here with no edit.
/// This comment therefore does NOT list them: the list it used to carry was four
/// themes out of date by the time anyone read it.
///
/// Selecting a theme writes to `UserDefaultsKeys.activeTheme`; the
/// `@AppStorage(activeTheme)` at the app root forces a tree rebuild so
/// `Colors.*` returns fresh palette values everywhere — and
/// `Theme.preferredColorScheme` swings the system color scheme through the
/// `.preferredColorScheme(_:)` modifier in `NanoTeamsApp`.
struct ThemeSettingsView: View {
    @AppStorage(UserDefaultsKeys.activeTheme) private var activeThemeRaw: String = Theme.defaultTheme.rawValue
    @AppStorage(UserDefaultsKeys.spinnerGlitchEnabled) private var spinnerGlitchEnabled: Bool = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Drives the Effects-card preview spinner's ticker on/off as the card
    /// scrolls in/out of the viewport (it sits below the tall theme grid, so
    /// it's usually off-screen). Starts `true` so an on-screen card animates
    /// immediately and an off-screen one never shows a blank frame — it only
    /// flips `false` once the scroll viewport reports the card hidden.
    @State private var isPreviewVisible = true

    private var activeTheme: Theme {
        Theme(rawValue: activeThemeRaw) ?? Theme.defaultTheme
    }

    var body: some View {
        SettingsPageScrollContainer {
            pickerCard
            effectsCard
        }
    }

    // MARK: - Picker Card

    private var pickerCard: some View {
        SettingsCard(
            header: "Theme",
            info: "System follows your macOS appearance setting."
        ) {
            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: 110, maximum: 160), spacing: Spacing.small)],
                alignment: .leading,
                spacing: Spacing.small
            ) {
                ForEach(Theme.allCases) { theme in
                    ThemeTile(
                        theme: theme,
                        isSelected: activeTheme == theme
                    ) {
                        withAnimation(reduceMotion ? nil : Animations.quick) {
                            activeThemeRaw = theme.rawValue
                        }
                    }
                }
            }
        }
    }

    // MARK: - Effects Card

    private var effectsCard: some View {
        SettingsCard(
            header: "Effects"
        ) {
            HStack(spacing: Spacing.small) {
                SettingsToggleRow(
                    title: "Spinner glitch effect",
                    icon: "waveform.path",
                    isOn: $spinnerGlitchEnabled,
                    info: "Occasional hacker-style glitch bursts on the loading spinner. The spinner keeps rotating either way."
                )
                // Live preview so the user sees the effect while toggling.
                // Gated on scroll visibility so its 80ms ticker doesn't run
                // while the card is scrolled out of view below the grid.
                NTMSLoader(.small, isVisible: isPreviewVisible)
                    .padding(.trailing, Spacing.small)
                    .onScrollVisibilityChange(threshold: 0.1) { isPreviewVisible = $0 }
            }
        }
    }
}

// MARK: - Theme Tile

/// Live preview of a `Theme` showing its surfaces + accent stripe. `.system`
/// gets a split swatch (paper-left / Terminal-dark-right) so the user sees
/// what "follow the OS" means visually. Every other tile renders the theme's
/// concrete dark palette (or paper, for `.light`).
private struct ThemeTile: View {
    let theme: Theme
    let isSelected: Bool
    let action: () -> Void

    @State private var isHovered = false
    @ScaledMetric(relativeTo: .body) private var tileHeight: CGFloat = 64

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: Spacing.xs) {
                preview
                Text(theme.displayName)
                    .font(Typography.termXs)
                    .foregroundStyle(isSelected ? Colors.textPrimary : Colors.textSecondary)
                    .lineLimit(1)
            }
        }
        .buttonStyle(.plain)
        .trackHover($isHovered)
        .animationWithReduceMotion(Animations.quick, value: isSelected)
        .animationWithReduceMotion(Animations.quick, value: isHovered)
    }

    @ViewBuilder
    private var preview: some View {
        ZStack {
            previewSurface
                .frame(height: tileHeight)
                .clipped()

            Rectangle()
                .strokeBorder(
                    previewBorderColor,
                    lineWidth: isSelected ? 2 : 1
                )
                .frame(height: tileHeight)
        }
    }

    private var previewBorderColor: Color {
        InteractiveRowColors.selectionColor(
            isSelected: isSelected, isHovered: isHovered,
            selected: Colors.accent, hovered: Colors.borderStrong, idle: Colors.borderSubtle
        )
    }

    @ViewBuilder
    private var previewSurface: some View {
        switch theme.preferredColorScheme {
        case .none:
            // System — split preview: left = paper light (Terminal light
            // accent), right = Terminal dark.
            HStack(spacing: 0) {
                paletteStripe(theme.palette(isDark: false))
                paletteStripe(theme.palette(isDark: true))
            }
        case .some(.light):
            // Every light theme (paper, parchment, mist, sand, dawn, cream,
            // daylight, blush) renders its own light palette.
            paletteStripe(theme.palette(isDark: false))
        default:
            // Every dark theme — render its dark palette.
            paletteStripe(theme.palette(isDark: true))
        }
    }

    /// Renders a palette's surfaces ramp + text/accent stripe inside the flat tile.
    private func paletteStripe(_ palette: ThemePalette) -> some View {
        ZStack {
            hexColor(palette.surfacePrimary)

            VStack(spacing: Spacing.xxs) {
                HStack(spacing: Spacing.hairline) {
                    hexColor(palette.surfaceCard)
                    hexColor(palette.surfaceElevated)
                    hexColor(palette.accent)
                }
                .overlay(
                    Rectangle()
                        .strokeBorder(hexColor(palette.borderSubtle), lineWidth: Spacing.hairline)
                )

                HStack(spacing: Spacing.hairline) {
                    hexColor(palette.textPrimary)
                    hexColor(palette.textTertiary)
                    hexColor(palette.accent)
                }
                .frame(height: 3)
            }
            .padding(Spacing.small)
        }
    }

    private func hexColor(_ hex: UInt64) -> Color {
        Color(
            red: Double((hex >> 16) & 0xFF) / 255.0,
            green: Double((hex >> 8) & 0xFF) / 255.0,
            blue: Double(hex & 0xFF) / 255.0
        )
    }
}

// MARK: - Previews

#Preview("Theme Settings") {
    @Previewable @State var previewDefaults: UserDefaults = {
        let suiteName = "com.nanoteams.preview.theme"
        let storage = UserDefaults(suiteName: suiteName) ?? UserDefaults()
        storage.removePersistentDomain(forName: suiteName)
        return storage
    }()
    ThemeSettingsView()
        .defaultAppStorage(previewDefaults)
        .fontDesign(.monospaced)
        .tint(Colors.accent)
        .background(Colors.surfacePrimary)
        .frame(width: 720, height: 660)
}
