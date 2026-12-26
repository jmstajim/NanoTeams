import SwiftUI

nonisolated enum WatchtowerLayout {
    static func isWidthBelow(_ width: CGFloat?, breakpoint: CGFloat) -> Bool {
        guard let width, width.isFinite else { return false }
        return width < breakpoint
    }
}

// MARK: - Watchtower Header

/// Watchtower screen anchor header — 40pt flat `surfacePrimary` bar with plain
/// `16pt` semibold `Watchtower` title, compact global Quick Capture shortcut hints
/// (`⌃⌥⌘0` / `⌃⌥⌘K`), and trailing `+ New Task` primary CTA (`⌘N`).
///
/// Static helpers `shouldBlink(reduceMotion:hasTasks:)` and `headlineParts(needsYouCount:)`
/// remain `nonisolated static` for `WatchtowerHeaderTests` compatibility.
struct WatchtowerHeader: View {
    /// Progressive label density selected by `ViewThatFits(in: .horizontal)` so the
    /// shortcut hints stay single-line on wide/default panes and yield space cleanly
    /// on narrow panes without squeezing the title or CTA.
    nonisolated enum ShortcutDensity: CaseIterable, Equatable, Sendable {
        case full
        case compact
        case keysOnly
    }

    /// Pure presentation metadata for a global Quick Capture hotkey shown in the header.
    nonisolated struct ShortcutHint: Equatable, Identifiable, Sendable {
        let id: String
        let title: String
        let fullLabel: String
        let compactLabel: String
        let keys: String
        let helpSummary: String
        let accessibilityHint: String

        var help: String {
            "\(title) (\(keys)) — \(helpSummary)"
        }

        var accessibilityLabel: String {
            "\(title), \(keys)"
        }

        func label(for density: ShortcutDensity) -> String? {
            switch density {
            case .full: return fullLabel
            case .compact: return compactLabel
            case .keysOnly: return nil
            }
        }
    }

    /// Global Quick Capture hotkeys registered in `QuickCaptureController+Hotkeys`.
    nonisolated static let quickCaptureShortcuts: [ShortcutHint] = [
        ShortcutHint(
            id: "quickCapture",
            title: "Quick Capture",
            fullLabel: "Quick Capture",
            compactLabel: "Quick",
            keys: "⌃⌥⌘0",
            helpSummary: "open floating panel from any app",
            accessibilityHint: "Opens the floating Quick Capture panel from any app"
        ),
        ShortcutHint(
            id: "contextCapture",
            title: "Context Capture",
            fullLabel: "Context",
            compactLabel: "Context",
            keys: "⌃⌥⌘K",
            // `ClipboardCaptureService` skips self-capture when NanoTeams is frontmost.
            helpSummary: "capture selected text or files from another app",
            accessibilityHint: "Captures selected text or files from another app"
        )
    ]

    /// "new task" primary button (opens the QuickCapture overlay).
    var onNewTask: () -> Void

    @State private var headerWidth: CGFloat? = nil

    /// Below this pane width (e.g. 240pt Watchtower beside a 200pt sidebar), use tighter
    /// horizontal padding so `Watchtower` and `[ + New Task ]` always clear with slack.
    nonisolated static let narrowBreakpoint: CGFloat = 280

    nonisolated static func isNarrow(forWidth width: CGFloat?) -> Bool {
        WatchtowerLayout.isWidthBelow(width, breakpoint: narrowBreakpoint)
    }

    var body: some View {
        HStack(spacing: 0) {
            Text("Watchtower")
                .font(Typography.termLg)
                .foregroundStyle(Colors.textPrimary)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .truncationMode(.tail)
                .layoutPriority(1)
                .accessibilityAddTraits(.isHeader)

            ViewThatFits(in: .horizontal) {
                shortcutStrip(.full)
                shortcutStrip(.compact)
                shortcutStrip(.keysOnly)
                Color.clear
                    .frame(width: Spacing.small, height: 0)
                    .accessibilityHidden(true)
            }
            .frame(maxWidth: .infinity, alignment: .trailing)

            Button {
                onNewTask()
            } label: {
                Text("+ New Task")
                    .lineLimit(1)
            }
            .buttonStyle(TerminalButtonStyle(variant: .primary, size: .compact))
            .fixedSize(horizontal: true, vertical: false)
            .layoutPriority(1)
            .keyboardShortcut("n", modifiers: .command)
        }
        .padding(.horizontal, Self.isNarrow(forWidth: headerWidth) ? Spacing.small : Spacing.medium)
        .frame(height: 40)
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .clipped()
        .background(Colors.surfacePrimary)
        .overlay(alignment: .bottom) {
            TerminalDivider()
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { newWidth in
            guard newWidth.isFinite, newWidth > 0 else { return }
            if abs((headerWidth ?? 0) - newWidth) > 0.5 {
                headerWidth = newWidth
            }
        }
    }

    private func shortcutStrip(_ density: ShortcutDensity) -> some View {
        let hints = Self.quickCaptureShortcuts
        return HStack(spacing: Spacing.xs) {
            ForEach(hints) { hint in
                if hint.id != hints.first?.id {
                    Text("·")
                        .font(Typography.termXs)
                        .foregroundStyle(Colors.textSecondary)
                        .lineLimit(1)
                        .fixedSize()
                        .accessibilityHidden(true)
                }
                shortcutHintView(hint, density: density)
            }
        }
        .padding(.horizontal, Spacing.small)
    }

    private func shortcutHintView(_ hint: ShortcutHint, density: ShortcutDensity) -> some View {
        HStack(spacing: Spacing.xs) {
            if let label = hint.label(for: density) {
                Text(label)
                    .font(Typography.termXs)
                    .foregroundStyle(Colors.textSecondary)
                    .lineLimit(1)
                    .fixedSize()
            }

            Text(hint.keys)
                .font(Typography.termXs)
                .monospacedDigit()
                .foregroundStyle(Colors.textSecondary)
                .lineLimit(1)
                .padding(.horizontal, Spacing.xs)
                .padding(.vertical, Spacing.xxs)
                .background(Colors.surfaceCard)
                .overlay {
                    Rectangle()
                        .strokeBorder(Colors.neutralBorder, lineWidth: Spacing.hairline)
                }
                .fixedSize()
        }
        .contentShape(Rectangle())
        .help(hint.help)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(hint.accessibilityLabel)
        .accessibilityHint(hint.accessibilityHint)
    }

    /// Whether the cursor should blink — retained for `WatchtowerHeaderTests` compatibility.
    nonisolated static func shouldBlink(reduceMotion: Bool, hasTasks: Bool) -> Bool {
        !reduceMotion && hasTasks
    }

    /// Pure pluralization helper — retained for `WatchtowerHeaderTests` compatibility.
    nonisolated static func headlineParts(needsYouCount: Int) -> (prefix: String, accent: String) {
        guard needsYouCount > 0 else { return ("", "all clear") }
        let noun = needsYouCount == 1 ? "task" : "tasks"
        let verb = needsYouCount == 1 ? "needs you" : "need you"
        return ("\(needsYouCount) \(noun) ", verb)
    }
}

// MARK: - Preview

#Preview("Default (504pt)") {
    VStack(spacing: 0) {
        WatchtowerHeader(onNewTask: {})
        Spacer()
    }
    .frame(width: 504, height: 240)
    .background(Colors.surfacePrimary)
    .fontDesign(.monospaced)
}

#Preview("Responsive Widths") {
    VStack(alignment: .leading, spacing: Spacing.medium) {
        WatchtowerHeader(onNewTask: {}).frame(width: 640)
        WatchtowerHeader(onNewTask: {}).frame(width: 504)
        WatchtowerHeader(onNewTask: {}).frame(width: 450)
        WatchtowerHeader(onNewTask: {}).frame(width: 370)
        WatchtowerHeader(onNewTask: {}).frame(width: 300)
        WatchtowerHeader(onNewTask: {}).frame(width: 230)
    }
    .padding(Spacing.medium)
    .background(Colors.surfaceBackground)
    .fontDesign(.monospaced)
}
