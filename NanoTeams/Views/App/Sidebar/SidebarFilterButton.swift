import SwiftUI

/// Filter tab — compact flat underline segmented tab with mono `NAME COUNT`
/// (or an icon for the Recurring filter).
struct SidebarFilterButton: View {
    let title: String
    let icon: String
    let count: Int
    let isSelected: Bool
    /// When true, the tab shows `icon` instead of `title` (e.g. the Recurring filter).
    var iconOnly: Bool = false
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            chipLabel
                .lineLimit(1)
                .padding(.horizontal, iconOnly ? Spacing.xsPlus : Spacing.xs)
                .frame(height: 26)
                .background(
                    isHovered && !isSelected ? Colors.surfaceHover : Color.clear,
                    ignoresSafeAreaEdges: []
                )
                .overlay(alignment: .bottom) {
                    Rectangle()
                        .fill(isSelected ? Colors.accent : Color.clear)
                        .frame(height: 2)
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .accessibilityLabel("\(title), \(count) tasks")
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }

    @ViewBuilder
    private var chipLabel: some View {
        if iconOnly {
            Image(systemName: icon)
                .font(Typography.termXs.weight(isSelected ? .semibold : .medium))
                .foregroundStyle(isSelected || isHovered ? Colors.textPrimary : Colors.textSecondary)
        } else {
            HStack(spacing: Spacing.xxs) {
                Text(title.uppercased())
                    .font(Typography.termXs.weight(isSelected ? .semibold : .medium))
                    .lineLimit(1)
                    .fixedSize()
                    .foregroundStyle(isSelected || isHovered ? Colors.textPrimary : Colors.textSecondary)
                Text("\(count)")
                    .font(Typography.termXs)
                    .lineLimit(1)
                    .fixedSize()
                    .monospacedDigit()
                    .foregroundStyle(isSelected ? Colors.textPrimary : Colors.textSecondary)
            }
        }
    }
}

// MARK: - Previews

#Preview("Filter Buttons — All Selected") {
    HStack(spacing: Spacing.xxs) {
        SidebarFilterButton(title: "All", icon: "tray.full", count: 12, isSelected: true, action: {})
        SidebarFilterButton(title: "Active", icon: "circle.inset.filled", count: 12, isSelected: false, action: {})
        SidebarFilterButton(title: "Done", icon: "checkmark.circle", count: 12, isSelected: false, action: {})
        SidebarFilterButton(title: "Recurring", icon: "repeat", count: 3, isSelected: false, iconOnly: true, action: {})
    }
    .padding(.horizontal, Spacing.small)
    .padding(.vertical, Spacing.xs)
    .frame(width: WindowLayout.sidebarIdealWidth)
    .background(Colors.surfaceBackground)
}

#Preview("Filter Buttons — Active Selected") {
    HStack(spacing: Spacing.xxs) {
        SidebarFilterButton(title: "All", icon: "tray.full", count: 24, isSelected: false, action: {})
        SidebarFilterButton(title: "Active", icon: "circle.inset.filled", count: 12, isSelected: true, action: {})
        SidebarFilterButton(title: "Done", icon: "checkmark.circle", count: 12, isSelected: false, action: {})
        SidebarFilterButton(title: "Recurring", icon: "repeat", count: 4, isSelected: false, iconOnly: true, action: {})
    }
    .padding(.horizontal, Spacing.small)
    .padding(.vertical, Spacing.xs)
    .frame(width: WindowLayout.sidebarIdealWidth)
    .background(Colors.surfaceBackground)
}
