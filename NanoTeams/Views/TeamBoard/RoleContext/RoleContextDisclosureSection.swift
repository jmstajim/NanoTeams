import SwiftUI

/// Expandable disclosure section used inside `RoleContextBanner` for consultations and scratchpad.
struct RoleContextDisclosureSection<Content: View>: View {
    let title: String
    let count: Int?
    let icon: String
    let color: Color
    @Binding var isExpanded: Bool
    @ViewBuilder let content: () -> Content

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(reduceMotion ? nil : Animations.quick) {
                    isExpanded.toggle()
                }
            } label: {
                HStack(spacing: Spacing.xs) {
                    DisclosureChevron(isExpanded: isExpanded)
                    Image(systemName: icon)
                        .font(Typography.termXs)
                        .foregroundStyle(color)
                    Text(title)
                        .font(Typography.termXs.weight(.medium))
                        .foregroundStyle(Colors.textPrimary)
                    if let count {
                        Text("(\(count))")
                            .font(Typography.term2xs)
                            .monospacedDigit()
                            .lineLimit(1)
                            .foregroundStyle(Colors.textSecondary)
                    }
                    Spacer()
                }
                .padding(.horizontal, Spacing.small)
                .padding(.vertical, Spacing.xs)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isExpanded {
                content()
            }
        }
    }
}
