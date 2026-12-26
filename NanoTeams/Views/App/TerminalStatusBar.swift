import SwiftUI

// MARK: - Terminal Status Bar
//
// tmux-style single-line status strip docked at the bottom of the main window.
// Settings gear + LLM reachability + endpoint on the left, model quick-picker in
// the middle, cache/search indicators + ⌘K command palette on the right. All data
// is read straight from environment so the bar is a self-contained surface.

struct TerminalStatusBar: View {
    var onOpenCommandPalette: (() -> Void)? = nil

    @Environment(\.openWindow) private var openWindow
    @Environment(StoreConfiguration.self) private var config
    @State private var isPaletteHovered = false
    @State private var isSettingsHovered = false
    @State private var isSidebarHovered = false
    @State private var barWidth: CGFloat? = nil

    /// Below this width (e.g. `WindowLayout.mainMinWidth` = 440pt), hide the endpoint
    /// host/port segment and switch badges to compact labels so pills never crush and
    /// `ModelQuickPicker` keeps comfortable horizontal room.
    nonisolated static let compactBreakpoint: CGFloat = 580

    nonisolated static func isCompact(forWidth width: CGFloat?) -> Bool {
        guard let width, width.isFinite else { return false }
        return width < compactBreakpoint
    }

    // Read straight from this leaf's own `config` environment rather than as
    // parameters from `MainLayoutView`. Passing them down made `MainLayoutView.body`
    // an observer of these two properties, so every model/URL change re-evaluated
    // the whole layout (sidebar + detail), not just this status strip.
    private var baseURL: String { config.llmBaseURLString }

    /// Strip scheme + trailing slash for the tmux-style `host:port` reading. The rule itself lives
    /// on `String` — the benchmark's target label and its leaderboard rows shorten endpoints the
    /// same way, and three copies of it drifted apart on the fallback branch.
    private var hostAndPort: String { baseURL.endpointHostLabel }

    var body: some View {
        VStack(spacing: 0) {
            TerminalDivider()
            statusRow
        }
        .background(Colors.surfaceBackground.ignoresSafeArea(edges: .bottom))
    }

    private var statusRow: some View {
        let compact = Self.isCompact(forWidth: barWidth)
        return HStack(spacing: compact ? Spacing.xs : Spacing.small) {
            HStack(spacing: Spacing.xxs) {
                sidebarToggleButton
                settingsButton
            }
            .fixedSize()
            separator
            LLMStatusIndicator(compact: compact)
            separator
            if !compact {
                statusLabel(hostAndPort)
                    .truncationMode(.middle)
                    .help(baseURL.isEmpty ? hostAndPort : baseURL)
                separator
            }
            ModelQuickPicker()
                .layoutPriority(0.5)

            Spacer(minLength: compact ? Spacing.xs : Spacing.small)

            PrefixCacheStatusIndicator(compact: compact)
            ExploratorySearchStatusIndicator(compact: compact)
            paletteHintButton
                .fixedSize()
        }
        .padding(.horizontal, Spacing.small)
        .frame(minWidth: 0, maxWidth: .infinity)
        .frame(height: Spacing.statusBarHeight + Spacing.xxs)
        .clipped()
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { newWidth in
            guard newWidth.isFinite, newWidth > 0 else { return }
            if abs((barWidth ?? 0) - newWidth) > 0.5 {
                barWidth = newWidth
            }
        }
    }

    private var paletteHintButton: some View {
        let isPaletteEnabled = onOpenCommandPalette != nil
        let showPaletteHover = isPaletteEnabled && isPaletteHovered
        return Button {
            onOpenCommandPalette?()
        } label: {
            Text("⌘K")
                .font(Typography.termXs)
                .foregroundStyle(showPaletteHover ? Colors.textPrimary : Colors.textSecondary)
                .monospacedDigit()
                .lineLimit(1)
                .padding(.horizontal, Spacing.xs)
                .padding(.vertical, Spacing.xxs)
                .background(showPaletteHover ? Colors.surfaceHover : Color.clear, ignoresSafeAreaEdges: [])
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!isPaletteEnabled)
        .onHover { isPaletteHovered = isPaletteEnabled && $0 }
        .help("Command Palette (⌘K)")
        .accessibilityLabel("Command Palette")
    }

    private func statusBarIconButton(
        systemImage: String,
        isHovered: Bool,
        onHoverChange: @escaping (Bool) -> Void,
        help: String,
        accessibilityLabel: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(Typography.termSm)
                .foregroundStyle(isHovered ? Colors.textPrimary : Colors.textSecondary)
                .frame(width: 24, height: 22)
                .background(isHovered ? Colors.surfaceHover : Color.clear, ignoresSafeAreaEdges: [])
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover(perform: onHoverChange)
        .help(help)
        .accessibilityLabel(accessibilityLabel)
    }

    private var sidebarToggleButton: some View {
        statusBarIconButton(
            systemImage: "sidebar.leading",
            isHovered: isSidebarHovered,
            onHoverChange: { isSidebarHovered = $0 },
            help: "Toggle sidebar (⌃⌘S)",
            accessibilityLabel: "Toggle sidebar",
            action: { NotificationCenter.default.post(name: .toggleSidebar, object: nil) }
        )
    }

    private var settingsButton: some View {
        statusBarIconButton(
            systemImage: "gearshape",
            isHovered: isSettingsHovered,
            onHoverChange: { isSettingsHovered = $0 },
            help: "Settings (⌘,)",
            accessibilityLabel: "Settings",
            action: { SettingsNavigation.open(using: openWindow) }
        )
        .keyboardShortcut(",", modifiers: .command)
    }

    private func statusLabel(_ text: String) -> some View {
        Text(text)
            .font(Typography.termXs)
            .foregroundStyle(Colors.textSecondary)
            .monospacedDigit()
            .lineLimit(1)
    }

    private var separator: some View {
        TerminalGlyphSeparator(glyph: "│", font: Typography.term2xs, color: Colors.borderSubtle)
    }
}

// MARK: - Previews

#Preview("Status Bar") {
    @Previewable @State var monitor = LLMStatusMonitor()
    @Previewable @State var store = PreviewStore.make()
    @Previewable @State var catalog = PreviewStore.catalog()
    VStack {
        Spacer()
        TerminalStatusBar()
    }
    .frame(width: 1000, height: 240)
    .background(Colors.surfacePrimary)
    .fontDesign(.monospaced)
    .environment(monitor)
    .environment(store)
    .environment(store.engineState)
    .environment(store.configuration)
    .environment(catalog)
}

#Preview("Status Bar — Min Width 440pt (Blush)") {
    @Previewable @State var monitor = PreviewFixtures.makeReadyMonitor()
    @Previewable @State var store = PreviewFixtures.makeStore(for: .teamBoardSplit)
    @Previewable @State var config = PreviewFixtures.makeConfiguration()
    @Previewable @State var catalog = PreviewStore.catalog(serving: PreviewStore.servedSplashModel)
    let _ = PreviewFixtures.applyTheme(.blush)
    VStack {
        Spacer()
        TerminalStatusBar(onOpenCommandPalette: {})
    }
    .frame(width: WindowLayout.mainMinWidth, height: 120)
    .background(Colors.surfacePrimary)
    .fontDesign(.monospaced)
    .preferredColorScheme(.light)
    .environment(monitor)
    .environment(store)
    .environment(store.engineState)
    .environment(config)
    .environment(catalog)
}

#Preview("Status Bar — Min Width 440pt (Dark)") {
    @Previewable @State var monitor = PreviewFixtures.makeReadyMonitor()
    @Previewable @State var store = PreviewFixtures.makeStore(for: .teamBoardSplit)
    @Previewable @State var config = PreviewFixtures.makeConfiguration()
    @Previewable @State var catalog = PreviewStore.catalog(serving: PreviewStore.servedSplashModel)
    let _ = PreviewFixtures.applyTheme(.terminal)
    VStack {
        Spacer()
        TerminalStatusBar(onOpenCommandPalette: {})
    }
    .frame(width: WindowLayout.mainMinWidth, height: 120)
    .background(Colors.surfacePrimary)
    .fontDesign(.monospaced)
    .preferredColorScheme(.dark)
    .environment(monitor)
    .environment(store)
    .environment(store.engineState)
    .environment(config)
    .environment(catalog)
}
