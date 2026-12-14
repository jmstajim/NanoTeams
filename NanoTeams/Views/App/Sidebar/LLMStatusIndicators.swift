import SwiftUI

// MARK: - LLM Status Indicators
//
// Status pills that report LLM reachability and exploratory-search index
// build progress. Hosted by `TerminalStatusBar`; tapping either jumps to
// the relevant Settings tab.

/// Exploratory-search index rebuild indicator. Visible only while the coordinator
/// is rebuilding the token index or the vocab vector index. Tapping opens
/// Settings → Exploratory Search.
struct ExploratorySearchStatusIndicator: View {
    var compact: Bool = false

    @Environment(\.openWindow) private var openWindow
    @Environment(NTMSOrchestrator.self) private var store
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var isBuilding: Bool {
        guard let coordinator = store.searchIndexCoordinator else { return false }
        return coordinator.isBuilding || coordinator.isBuildingVectorIndex
    }

    var body: some View {
        // The `.transition` on the pill only animates inside an animation
        // transaction — without `.animation(value:)` driving the appear/disappear
        // it pops in/out instantly.
        ZStack {
            if isBuilding { pill }
        }
        .animation(reduceMotion ? nil : Animations.quick, value: isBuilding)
    }

    private var pill: some View {
        Button {
            SettingsNavigation.open(tab: .exploratorySearch, using: openWindow)
        } label: {
            HStack(spacing: Spacing.xs) {
                NTMSLoader(font: Typography.term2xs, color: Colors.accent, allowGlitch: false)
                Text(compact ? "IDX" : "INDEXING")
                    .font(Typography.term2xs)
                    .lineLimit(1)
                    .tracking(Typography.labelTracking)
                    .foregroundStyle(Colors.textPrimary)
            }
            .padding(.horizontal, Spacing.xsPlus)
            .padding(.vertical, Spacing.xxs)
            .background(Colors.accentTint, ignoresSafeAreaEdges: [])
            .overlay(
                Rectangle()
                    .strokeBorder(Colors.accentBorder, lineWidth: Spacing.hairline)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .help("Rebuilding exploratory-search index — click to open settings")
        .accessibilityLabel("Exploratory search index rebuilding")
        .transition(.opacity)
    }
}

/// LLM reachability indicator. Tapping opens Settings at the LLM tab.
struct LLMStatusIndicator: View {
    var compact: Bool = false

    @Environment(\.openWindow) private var openWindow
    @Environment(LLMStatusMonitor.self) private var monitor
    @State private var isHovered = false

    var body: some View {
        let isReachable = monitor.isReachable
        Button {
            SettingsNavigation.open(tab: .llm, using: openWindow)
        } label: {
            HStack(spacing: Spacing.xs) {
                if !compact {
                    Text("LLM")
                        .font(Typography.term2xs)
                        .lineLimit(1)
                        .tracking(Typography.labelTracking)
                        .foregroundStyle(Colors.textSecondary)
                }
                StatusGlyph(
                    glyph: TerminalGlyph.bullet,
                    color: isReachable ? Colors.success : Colors.error,
                    font: Typography.term2xs
                )
                Text(isReachable ? "READY" : "OFFLINE")
                    .font(Typography.term2xs.weight(.medium))
                    .lineLimit(1)
                    .tracking(Typography.labelTracking)
                    .foregroundStyle(isReachable ? Colors.success : Colors.error)
            }
            .padding(.horizontal, Spacing.xs)
            .padding(.vertical, Spacing.xxs)
            .background(isHovered ? Colors.surfaceHover : Color.clear, ignoresSafeAreaEdges: [])
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .onHover { isHovered = $0 }
        .help(Self.tooltip(isReachable: isReachable, lastCheckedAt: monitor.lastCheckedAt))
        .accessibilityLabel("LLM status: \(isReachable ? "Online" : "Offline")")
    }

    /// Carries `lastCheckedAt`, which had no reader at all. Without it a re-probe
    /// that finds the server still down changes nothing on screen, so the user
    /// cannot tell the check ran — which is exactly the case they are staring at.
    ///
    /// ABSOLUTE time, not "N seconds ago", and that is forced rather than chosen.
    /// `.help(...)` takes a `String` computed during `body`, and this view's only
    /// observation dependencies are the two monitor properties `publish()` writes
    /// together — so a self-driven render always sees ~0 elapsed. A relative clause
    /// would therefore be baked as "just now" and keep saying it minutes later,
    /// i.e. state something false about the world. A wall-clock stamp stays true no
    /// matter when the body last ran, and still moves visibly when a probe lands.
    nonisolated static func tooltip(isReachable: Bool, lastCheckedAt: Date?) -> String {
        let base = isReachable ? "LLM is online" : "LLM is offline — click to configure"
        guard let lastCheckedAt else { return base }
        return "\(base) — checked \(lastCheckedAt.formatted(date: .omitted, time: .standard))"
    }
}
