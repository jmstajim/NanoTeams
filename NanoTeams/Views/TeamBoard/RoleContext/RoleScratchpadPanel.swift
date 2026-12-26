import SwiftUI

/// Expandable disclosure panel displaying the selected role's scratchpad text.
struct RoleScratchpadPanel: View {
    let content: String
    @Binding var isExpanded: Bool

    var body: some View {
        RoleContextDisclosureSection(
            title: "Scratchpad",
            count: nil,
            icon: "note.text",
            color: Colors.yellow,
            isExpanded: $isExpanded
        ) {
            Text(content)
                .font(Typography.termXs)
                .foregroundStyle(Colors.textPrimary)
                .textSelection(.enabled)
                .padding(Spacing.xsPlus)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Colors.yellowTint)
                .overlay(alignment: .leading) {
                    Rectangle()
                        .fill(Colors.yellow)
                        .frame(width: 2)
                }
                .padding(.horizontal, Spacing.small)
                .padding(.bottom, Spacing.xs)
        }
    }
}
