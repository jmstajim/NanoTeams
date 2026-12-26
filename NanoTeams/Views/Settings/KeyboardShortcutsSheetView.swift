import SwiftUI

// MARK: - Keyboard Shortcuts Sheet View

/// Keyboard shortcuts reference sheet
struct KeyboardShortcutsSheetView: View {
    @Environment(\.dismiss) var dismiss
    var embedInSettings: Bool = false

    var body: some View {
        VStack(spacing: 0) {
            if !embedInSettings {
                HStack {
                    Text("Keyboard Shortcuts")
                        .font(Typography.termLg)
                        .foregroundStyle(Colors.textPrimary)
                    Spacer()
                    Button("Done") { dismiss() }
                        .buttonStyle(TerminalButtonStyle(variant: .secondary, size: .compact))
                }
                .padding(.horizontal, Spacing.medium)
                .padding(.vertical, Spacing.small)
                .background(Colors.surfacePrimary)
                .overlay(alignment: .bottom) { TerminalDivider() }
            }

            if embedInSettings {
                shortcutsContent
            } else {
                ScrollView {
                    shortcutsContent
                        .padding(Spacing.medium)
                }
            }
        }
        .frame(width: embedInSettings ? nil : 400, height: embedInSettings ? nil : 500)
        .background {
            if !embedInSettings {
                Rectangle().fill(Colors.surfacePrimary)
            }
        }
        .fontDesign(.monospaced)
    }

    private var shortcutsContent: some View {
        VStack(spacing: Spacing.small) {
            shortcutSection(title: "General", shortcuts: [
                ("Command Palette", "⌘K"),
                ("New Task or Chat", "⌘N"),
                ("Quick Task", "⌃⌥⌘0"),
                ("Context Capture", "⌃⌥⌘K"),
                ("Settings", "⌘,"),
                ("Close Window", "⌘W")
            ])

            shortcutSection(title: "Navigation", shortcuts: [
                ("Watchtower", "⌘1"),
                ("Autovisor", "⌘2"),
                ("Active Task", "⌘3")
            ])

            shortcutSection(title: "Task Board", shortcuts: [
                ("Run Step", "⌘R"),
                ("Stop/Pause", "⌘."),
                ("Approve Step", "⌘Return")
            ])

            shortcutSection(
                title: "Text Input",
                info: "When \"Enter sends message\" is enabled in Settings, Enter sends and Shift+Return or Cmd+Return inserts a new line.",
                shortcuts: [
                    ("Send message", "⌘Return"),
                    ("New line", "Return"),
                ]
            )
        }
    }

    private func shortcutSection(
        title: String,
        info: String? = nil,
        shortcuts: [(String, String)]
    ) -> some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            HStack(spacing: Spacing.xs) {
                Text(title.uppercased())
                    .font(Typography.termXs.weight(.semibold))
                    .tracking(Typography.labelTracking)
                    .foregroundStyle(Colors.textSecondary)
                    .lineLimit(1)
                    .fixedSize()
                    .accessibilityLabel(title)
                    .accessibilityAddTraits(.isHeader)
                if let info, !info.isEmpty {
                    InfoTip(info, accessibilityLabel: "About \(title)")
                }
                Spacer(minLength: 0)
            }
            .infoTipHoverScope()

            VStack(spacing: Spacing.xxs) {
                ForEach(shortcuts, id: \.0) { (label, key) in
                    HStack {
                        Text(label)
                            .font(Typography.termSm)
                            .foregroundStyle(Colors.textPrimary)
                        Spacer()
                        KeyboardKeysView(shortcut: key)
                    }
                    .padding(.vertical, Spacing.xs)
                    .padding(.horizontal, Spacing.small)
                }
            }
            .padding(.vertical, Spacing.xxs)
            .background(Colors.surfaceCard)
            .overlay(
                Rectangle()
                    .strokeBorder(Colors.borderSubtle.opacity(0.55), lineWidth: Spacing.hairline)
            )
        }
    }
}

/// Splits a shortcut string like "⌃⌥⌘K" into individual key caps.
struct KeyboardKeysView: View {
    let shortcut: String

    var body: some View {
        HStack(spacing: Spacing.xs) {
            ForEach(splitKeys, id: \.self) { key in
                KeyboardKeyView(key: key)
            }
        }
    }

    private var splitKeys: [String] {
        let modifiers: Set<Character> = ["⌘", "⌥", "⌃", "⇧"]
        var keys: [String] = []
        var remainder = ""
        for char in shortcut {
            if modifiers.contains(char) {
                keys.append(String(char))
            } else {
                remainder.append(char)
            }
        }
        if !remainder.isEmpty {
            keys.append(remainder)
        }
        return keys
    }
}

struct KeyboardKeyView: View {
    let key: String

    var body: some View {
        Text(key)
            .font(Typography.termXs)
            .monospacedDigit()
            .lineLimit(1)
            .foregroundStyle(Colors.textSecondary)
            .padding(.horizontal, Spacing.xsPlus)
            .padding(.vertical, Spacing.xxs)
            .background(Colors.surfacePrimary)
            .overlay(
                Rectangle()
                    .strokeBorder(Colors.borderSubtle, lineWidth: Spacing.hairline)
            )
    }
}

#Preview("Standalone") {
    KeyboardShortcutsSheetView()
        .fontDesign(.monospaced)
}

#Preview("Embedded") {
    KeyboardShortcutsSheetView(embedInSettings: true)
        .padding(Spacing.medium)
        .frame(width: 400, height: 500)
        .background(Colors.surfacePrimary)
        .fontDesign(.monospaced)
}