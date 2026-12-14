import AppKit
import SwiftUI

// MARK: - Watchtower App Update Card

/// Watchtower inline announcement strip surfaced when `AppUpdateState.availableRelease` is non-nil.
/// Shows the release title (when distinct from `tag`) and up to 4 formatted release-notes lines
/// upfront with an inline expand toggle for longer releases. Update → opens the GitHub release
/// page (no auto-install). X → records the tag in `StoreConfiguration.skippedAppUpdateTags`.
struct WatchtowerAppUpdateCard: View {
    let release: AppUpdateChecker.Release
    let onUpdate: () -> Void
    let onSkip: () -> Void

    @Environment(NTMSOrchestrator.self) private var store
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isStarHovered = false
    @State private var isNotesExpanded: Bool

    private static let defaultVisibleLineCount = 4
    private static let scrollableLineThreshold = 12

    init(
        release: AppUpdateChecker.Release,
        onUpdate: @escaping () -> Void,
        onSkip: @escaping () -> Void,
        initialNotesExpanded: Bool = false
    ) {
        self.release = release
        self.onUpdate = onUpdate
        self.onSkip = onSkip
        self._isNotesExpanded = State(initialValue: initialNotesExpanded)
    }

    /// Pure — exposed for testing the CRLF / whitespace handling.
    static func trimmedBodyLines(_ body: String) -> [String] {
        body
            .split(whereSeparator: \.isNewline)
            .map { String($0).trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    /// Cleans raw Markdown heading (`# `, `## `, `### `) and bullet (`- `, `* `)
    /// prefixes from `trimmedBodyLines(_:)` for plain-text release notes rendering.
    static func displayBodyLines(_ body: String) -> [String] {
        trimmedBodyLines(body).compactMap { line in
            for headingPrefix in ["### ", "## ", "# "] {
                if line.hasPrefix(headingPrefix) {
                    let cleaned = String(line.dropFirst(headingPrefix.count))
                        .trimmingCharacters(in: .whitespaces)
                    return cleaned.isEmpty ? nil : cleaned
                }
            }
            for bulletPrefix in ["- ", "* "] {
                if line.hasPrefix(bulletPrefix) {
                    let cleaned = String(line.dropFirst(bulletPrefix.count))
                        .trimmingCharacters(in: .whitespaces)
                    return cleaned.isEmpty ? nil : "• \(cleaned)"
                }
            }
            return line
        }
    }

    var body: some View {
        let lines = Self.displayBodyLines(release.body)
        VStack(alignment: .leading, spacing: Spacing.xs) {
            headerRow
            bodySection(lines: lines)
            footerRow(totalLineCount: lines.count)
        }
        .padding(.horizontal, Spacing.m)
        .padding(.vertical, Spacing.s)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Colors.accentTint)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Colors.accentBorder)
                .frame(height: Spacing.hairline)
        }
    }

    // MARK: - Header

    private var headerRow: some View {
        HStack(alignment: .top, spacing: Spacing.s) {
            if let title = release.displayTitle {
                VStack(alignment: .leading, spacing: Spacing.xxs) {
                    HStack(spacing: Spacing.xs) {
                        Image(systemName: "arrow.up")
                            .font(Typography.termXs.weight(.semibold))
                            .foregroundStyle(Colors.accent)
                            .accessibilityHidden(true)

                        Text("NanoTeams \(release.tag) available")
                            .font(Typography.termXs.weight(.semibold))
                            .monospacedDigit()
                            .foregroundStyle(Colors.accent)
                            .lineLimit(1)
                    }

                    Text(title)
                        .font(Typography.termBase.weight(.semibold))
                        .foregroundStyle(Colors.textPrimary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                HStack(alignment: .firstTextBaseline, spacing: Spacing.xs) {
                    Image(systemName: "arrow.up")
                        .font(Typography.termSm.weight(.semibold))
                        .foregroundStyle(Colors.accent)
                        .accessibilityHidden(true)

                    Text("NanoTeams \(release.tag) is available")
                        .font(Typography.termBase.weight(.semibold))
                        .monospacedDigit()
                        .foregroundStyle(Colors.textPrimary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            HStack(spacing: Spacing.xs) {
                Button(action: onUpdate) {
                    HStack(spacing: Spacing.xs) {
                        Image(systemName: "arrow.up.right")
                            .accessibilityHidden(true)
                        Text("Open on GitHub")
                    }
                }
                .buttonStyle(TerminalButtonStyle(variant: .primary, size: .compact))
                .fixedSize(horizontal: true, vertical: false)

                SkipButton(onSkip: onSkip)
            }
        }
    }

    // MARK: - Release Notes Body

    private struct NoteLine: Identifiable {
        let id: String
        let text: String
    }

    @ViewBuilder
    private func bodySection(lines: [String]) -> some View {
        if lines.isEmpty {
            Text("Release notes and downloads are available on GitHub.")
                .font(Typography.termXs)
                .foregroundStyle(Colors.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        } else {
            let visibleLines = (isNotesExpanded
                ? lines
                : Array(lines.prefix(Self.defaultVisibleLineCount)))
                .enumerated()
                .map { NoteLine(id: "\($0.offset):\($0.element)", text: $0.element) }
            let notesStack = VStack(alignment: .leading, spacing: Spacing.xxs) {
                ForEach(visibleLines) { line in
                    Text(line.text)
                        .font(Typography.termSm)
                        .foregroundStyle(Colors.textSecondary)
                        .lineLimit(isNotesExpanded ? nil : 2)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }

            if isNotesExpanded && lines.count > Self.scrollableLineThreshold {
                ScrollView {
                    notesStack
                }
                .frame(maxHeight: 220)
            } else {
                notesStack
            }
        }
    }

    // MARK: - Footer

    private func footerRow(totalLineCount: Int) -> some View {
        HStack(spacing: Spacing.s) {
            if totalLineCount > Self.defaultVisibleLineCount {
                Button {
                    withAnimation(reduceMotion ? nil : Animations.quick) {
                        isNotesExpanded.toggle()
                    }
                } label: {
                    Text(isNotesExpanded ? "Show less ▴" : "Show all \(totalLineCount) lines ▾")
                        .font(Typography.termXs.weight(.medium))
                        .monospacedDigit()
                        .foregroundStyle(Colors.accent)
                        .lineLimit(1)
                        .fixedSize()
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }

            Spacer(minLength: Spacing.s)

            Button {
                URLOpener.open(AppURLs.githubRepository) { store.lastErrorMessage = $0 }
            } label: {
                HStack(spacing: Spacing.xs) {
                    Image(systemName: "star")
                        .font(Typography.termXs)
                        .accessibilityHidden(true)
                    Text("Star on GitHub →")
                        .font(Typography.termXs)
                        .lineLimit(1)
                }
                .foregroundStyle(isStarHovered ? Colors.accent : Colors.textSecondary)
                .fixedSize()
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .trackHover($isStarHovered)
            .animationWithReduceMotion(Animations.quick, value: isStarHovered)
            .help("Open NanoTeams on GitHub")
        }
        .padding(.top, Spacing.xxs)
    }
}

// MARK: - Skip Button

private struct SkipButton: View {
    let onSkip: () -> Void
    @State private var isHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button {
            onSkip()
        } label: {
            Image(systemName: "xmark")
                .font(Typography.term2xs.weight(.semibold))
                .foregroundStyle(isHovered ? Colors.textPrimary : Colors.textSecondary)
                .frame(width: 22, height: 22)
                .background(isHovered ? Colors.surfaceHover : Color.clear)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .accessibilityLabel("Skip this version")
        .help("Skip this version")
        .trackHover($isHovered)
        .animation(reduceMotion ? nil : Animations.quick, value: isHovered)
    }
}

// MARK: - Previews

// periphery:ignore - used in #Preview macros
private struct UpdateCardPreviewHost<Content: View>: View {
    let theme: Theme
    let width: CGFloat
    @ViewBuilder let content: () -> Content

    @State private var store: NTMSOrchestrator
    private let appStorage: UserDefaults

    init(theme: Theme, width: CGFloat, @ViewBuilder content: @escaping () -> Content) {
        PreviewFixtures.applyTheme(theme)
        self.theme = theme
        self.width = width
        self.content = content
        self.appStorage = PreviewFixtures.makeAppStorage(theme: theme)
        self._store = State(initialValue: PreviewStore.make())
    }

    private var effectiveColorScheme: ColorScheme {
        theme.preferredColorScheme ?? .dark
    }

    var body: some View {
        let _ = PreviewFixtures.applyTheme(theme)
        VStack(spacing: Spacing.m) {
            content()
        }
        .padding(Spacing.m)
        .frame(width: width)
        .background(Colors.surfacePrimary)
        .id(theme.rawValue)
        .environment(store)
        .defaultAppStorage(appStorage)
        .fontDesign(.monospaced)
        .tint(Colors.accent)
        .environment(\.colorScheme, effectiveColorScheme)
        .preferredColorScheme(effectiveColorScheme)
        .background(UpdateCardAppearancePin(isDark: effectiveColorScheme == .dark))
    }
}

// periphery:ignore - used in #Preview macros
private struct UpdateCardAppearancePin: NSViewRepresentable {
    let isDark: Bool

    func makeNSView(context: Context) -> NSView {
        let view = PinView()
        view.isDark = isDark
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        guard let view = nsView as? PinView else { return }
        view.isDark = isDark
        view.apply()
    }

    private final class PinView: NSView {
        var isDark = true

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            apply()
        }

        func apply() {
            let name: NSAppearance.Name = isDark ? .darkAqua : .aqua
            window?.appearance = NSAppearance(named: name)
        }
    }
}

// periphery:ignore - used in #Preview macros
@MainActor
private enum UpdateCardPreviewData {
    static let releaseURL = URL(string: "https://github.com/jmstajim/NanoTeams/releases/tag/v1.3.0")!

    static let namedThreeLines = AppUpdateChecker.Release(
        tag: "v1.2.0",
        name: "Template Sync & Watchtower Polish",
        htmlURL: URL(string: "https://github.com/jmstajim/NanoTeams/releases/tag/v1.2.0")!,
        body: """
        ### Highlights
        - Added hash-based reconciliation of system templates.
        - Fixed a bug with deleted teams re-appearing on launch.
        """
    )

    static let prefixedTenLines = AppUpdateChecker.Release(
        tag: "v1.3.0",
        name: "v1.3.0 — Phosphor Terminal & Faster Search",
        htmlURL: releaseURL,
        body: """
        ## Highlights
        - Rebuilt Watchtower as a single-column triage feed with expanded activity history.
        - Upgraded exploratory search indexing for 3x faster incremental updates.
        * Added compact inline Autovisor controls without raw prompt leaks.
        ### Fixes
        - Fixed narrow-window button wrapping inside notification banners.
        - Fixed double-chevron menus on model and embedding selectors.
        - Preserved draft answers across Quick Capture mode switches.
        - Improved secondary label contrast across dark and paper themes.
        - Reduced startup memory overhead for archived task folders.
        """
    )

    static let tagOnlyEmpty = AppUpdateChecker.Release(
        tag: "v1.3.1",
        name: "v1.3.1",
        htmlURL: URL(string: "https://github.com/jmstajim/NanoTeams/releases/tag/v1.3.1")!,
        body: ""
    )

    static let longFourteenLines = AppUpdateChecker.Release(
        tag: "v1.4.0",
        name: "NanoTeams v1.4.0: Workspace Scaling & Approval Gates",
        htmlURL: URL(string: "https://github.com/jmstajim/NanoTeams/releases/tag/v1.4.0")!,
        body: """
        # Major Release
        - Unified MCP, macOS, and bash approval card chrome with clean left rails.
        - Added native per-container calendar and reminder allowlists.
        - Streamlined Final Review headers and artifact readiness badges.
        - Introduced flat underlined target tabs in Quick Capture.
        ### Performance
        - Eliminated redundant timeline version folds per SwiftUI body pass.
        - Cached resolved team rosters across run execution steps.
        - Batched tool-call log flushes during concurrent agent bursts.
        ### Bug Fixes
        - Fixed Supervisor graph node top clipping under the board top bar.
        - Resolved scrollbar overlap on single-choice inquiry cards.
        - Restored Escape-to-close in standalone detail windows.
        - Fixed stale empty-state validation badge in Team Editor.
        - Ensured disabled Autovisor stays visible for spatial permanence.
        """
    )
}

#Preview("Dark — Showcase (640pt)") {
    UpdateCardPreviewHost(theme: .terminal, width: 640) {
        WatchtowerAppUpdateCard(release: UpdateCardPreviewData.namedThreeLines, onUpdate: {}, onSkip: {})
        WatchtowerAppUpdateCard(release: UpdateCardPreviewData.prefixedTenLines, onUpdate: {}, onSkip: {})
        WatchtowerAppUpdateCard(
            release: UpdateCardPreviewData.prefixedTenLines,
            onUpdate: {},
            onSkip: {},
            initialNotesExpanded: true
        )
        WatchtowerAppUpdateCard(release: UpdateCardPreviewData.tagOnlyEmpty, onUpdate: {}, onSkip: {})
    }
}

#Preview("Blush — Narrow (520pt)") {
    UpdateCardPreviewHost(theme: .blush, width: 520) {
        WatchtowerAppUpdateCard(release: UpdateCardPreviewData.namedThreeLines, onUpdate: {}, onSkip: {})
        WatchtowerAppUpdateCard(release: UpdateCardPreviewData.prefixedTenLines, onUpdate: {}, onSkip: {})
        WatchtowerAppUpdateCard(release: UpdateCardPreviewData.tagOnlyEmpty, onUpdate: {}, onSkip: {})
    }
}

#Preview("Dark — Wide & Scrollable (820pt)") {
    UpdateCardPreviewHost(theme: .terminal, width: 820) {
        WatchtowerAppUpdateCard(release: UpdateCardPreviewData.namedThreeLines, onUpdate: {}, onSkip: {})
        WatchtowerAppUpdateCard(
            release: UpdateCardPreviewData.longFourteenLines,
            onUpdate: {},
            onSkip: {},
            initialNotesExpanded: true
        )
    }
}
