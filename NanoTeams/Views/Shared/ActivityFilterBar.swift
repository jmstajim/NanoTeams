import SwiftUI

/// The header row of an activity list: what the list shows (a filter menu) on the left, and the
/// control that hides everything shown so far on the right.
///
/// One component for the Watchtower's Recent Activity and the External Autovisor pane's log, so
/// the two lists read and behave alike (Alex, 2026-11-08: «сделай чтобы активити можно было
/// очистить, синхронизируй с главным экраном»). Hiding deletes nothing: the caller moves the one
/// cutoff both lists read, `StoreConfiguration.timelineClearedUpToDate`, and every row at or
/// before it stops being shown — on both screens at once.
struct ActivityFilterBar: View {
    struct Option: Identifiable, Hashable {
        let id: Int
        let title: String
    }

    static let allLabel = "All tasks & chats"

    let options: [Option]
    let selection: Int?
    let onSelect: @MainActor (Int?) -> Void
    let isHideDisabled: Bool
    let onHide: @MainActor () -> Void
    var compact: Bool = false
    @State private var isMenuHovered = false

    var body: some View {
        let activeLabel = Self.label(for: selection, in: options)
        HStack(spacing: Spacing.xs) {
            Menu {
                Button(Self.allLabel) {
                    onSelect(nil)
                }

                if !options.isEmpty {
                    Divider()
                    ForEach(options) { option in
                        Button(option.title) {
                            onSelect(option.id)
                        }
                    }
                }
            } label: {
                HStack(spacing: compact ? Spacing.xxs : Spacing.xs) {
                    Image(systemName: "line.3.horizontal.decrease.circle")
                        .font(Typography.termXs)
                        .foregroundStyle(
                            compact && selection != nil ? Colors.accent : Colors.textSecondary
                        )

                    if !compact {
                        Text(activeLabel)
                            .font(Typography.termXs)
                            .foregroundStyle(Colors.textPrimary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }

                    Image(systemName: "chevron.down")
                        .font(Typography.term2xs)
                        .foregroundStyle(Colors.textSecondary)
                }
                .padding(.horizontal, Spacing.xs)
                .padding(.vertical, Spacing.xxs)
                .background(
                    isMenuHovered ? Colors.surfaceHover : Colors.surfaceCard,
                    ignoresSafeAreaEdges: []
                )
                .overlay(
                    Rectangle()
                        .strokeBorder(
                            isMenuHovered ? Colors.borderStrong : Colors.borderSubtle.opacity(0.55),
                            lineWidth: Spacing.hairline
                        )
                )
                .contentShape(Rectangle())
                .fixedSize(horizontal: compact, vertical: false)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .onHover { isMenuHovered = $0 }
            .help("Filter activity: \(activeLabel)")
            .accessibilityLabel("Filter activity: \(activeLabel)")

            Spacer(minLength: Spacing.xs)

            HideActivityButton(isDisabled: isHideDisabled, action: onHide)
        }
    }

    /// The menu's title: the selected option's, or the "all" label when nothing is selected or
    /// the selection is no longer offered (its task was deleted).
    static func label(for selection: Int?, in options: [Option]) -> String {
        guard let selection, let option = options.first(where: { $0.id == selection }) else {
            return allLabel
        }
        return option.title
    }
}

// MARK: - Hide button

/// Hides the rows shown so far without deleting them.
private struct HideActivityButton: View {
    let isDisabled: Bool
    let action: @MainActor () -> Void
    @State private var isHovered = false

    private func iconColor(activeHover: Bool) -> Color {
        if isDisabled { return Colors.textQuaternary }
        if activeHover { return Colors.textPrimary }
        return Colors.textSecondary
    }

    var body: some View {
        let isEnabled = isDisabled == false
        let activeHover = isEnabled && isHovered
        Button(action: action) {
            Image(systemName: "eye.slash")
                .font(Typography.termXs)
                .foregroundStyle(iconColor(activeHover: activeHover))
                .frame(minWidth: 22, minHeight: 20)
                .background(activeHover ? Colors.surfaceHover : Color.clear, ignoresSafeAreaEdges: [])
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Hide timeline events")
        .accessibilityLabel("Hide timeline events")
        .disabled(isDisabled)
        .trackHover($isHovered)
    }
}
