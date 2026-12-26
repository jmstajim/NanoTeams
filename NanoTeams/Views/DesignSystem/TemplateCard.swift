import SwiftUI

// MARK: - Template Card

/// Selectable preset/template card: SF Symbol + name + 2-line description with
/// accent border/tint when selected and hover feedback. Shared by the team
/// template grid (`NewTeamSheet`) and the Autovisor goal preset picker
/// (`AutovisorGoalPresetPicker`).
struct TemplateCard: View {
    let name: String
    let icon: String
    let description: String
    let isSelected: Bool
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: Spacing.xxs) {
                HStack(alignment: .center, spacing: Spacing.xsPlus) {
                    Image(systemName: icon)
                        .font(Typography.termMd)
                        .foregroundStyle(isSelected ? Colors.accent : Colors.textSecondary)
                        .frame(width: 18)

                    Text(name)
                        .font(Typography.termSm.weight(.semibold))
                        .foregroundStyle(Colors.textPrimary)
                        .lineLimit(1)
                }

                Text(description)
                    .font(Typography.termXs)
                    .foregroundStyle(Colors.textSecondary)
                    .lineLimit(2)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .padding(.horizontal, Spacing.small)
            .padding(.vertical, Spacing.xsPlus)
            .background(cardBackground)
            .overlay(
                Rectangle()
                    .strokeBorder(
                        isSelected ? Colors.accentBorder : Colors.borderSubtle,
                        lineWidth: Spacing.hairline
                    )
            )
            .overlay(alignment: .leading) {
                Rectangle()
                    .fill(isSelected ? Colors.accent : .clear)
                    .frame(width: 2)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .trackHover($isHovered)
    }

    private var cardBackground: Color {
        if isSelected {
            return Colors.accentTint
        }
        return isHovered
            ? Colors.surfaceHover
            : Colors.surfaceCard
    }
}

#Preview("Template Cards") {
    LazyVGrid(columns: [
        GridItem(.flexible(), spacing: Spacing.small),
        GridItem(.flexible(), spacing: Spacing.small)
    ], spacing: Spacing.small) {
        TemplateCard(
            name: "FAANG",
            icon: "building.2",
            description: "Full product dev pipeline with PM, UX, Engineering, and QA",
            isSelected: true,
            action: {}
        )
        TemplateCard(
            name: "Startup",
            icon: "bolt",
            description: "Lean team with a single Software Engineer",
            isSelected: false,
            action: {}
        )
        TemplateCard(
            name: "Quest Party",
            icon: "shield",
            description: "Adventure module creation with specialized roles",
            isSelected: false,
            action: {}
        )
        TemplateCard(
            name: "Empty",
            icon: "plus.rectangle.on.rectangle",
            description: "Start from scratch",
            isSelected: false,
            action: {}
        )
    }
    .padding(Spacing.xl)
    .frame(width: 520)
    .background(Colors.surfacePrimary)
    .fontDesign(.monospaced)
}
