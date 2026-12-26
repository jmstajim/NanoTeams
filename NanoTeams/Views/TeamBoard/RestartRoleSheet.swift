import SwiftUI

/// Sheet for restarting a role with optional instructions.
/// Used in both `TeamBoardView` (graph node context menu) and `ChatPanelView` (role detail panel).
struct RestartRoleSheet: View {
    let roleName: String
    @Binding var comment: String
    @Binding var isPresented: Bool
    let onRestart: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.small) {
            SheetHeader(
                title: "Restart Role",
                subtitle: "This will reset \(roleName) and all downstream roles back to idle",
                systemImage: "arrow.counterclockwise"
            )

            VStack(alignment: .leading, spacing: Spacing.small) {
                // Sibling of MonoLabel, never inside it — MonoLabel combines its
                // subtree for accessibility, which would drop the button's action.
                HStack(spacing: Spacing.xs) {
                    MonoLabel(text: "Instructions (optional)")
                    InfoTip(
                        "Provide instructions for the role on restart.",
                        accessibilityLabel: "About instructions"
                    )
                    Spacer(minLength: 0)
                }
                .infoTipHoverScope()

                TextEditor(text: $comment)
                    .frame(height: SheetLayout.textEditorHeight)
                    .inputSurface(.editor)
                    .accessibilityLabel("Instructions for restart")
            }

            HStack {
                Button("Cancel") {
                    comment = ""
                    isPresented = false
                }
                .buttonStyle(.terminalSecondary)
                .keyboardShortcut(.cancelAction)

                Spacer()

                Button("Restart") {
                    onRestart()
                    comment = ""
                    isPresented = false
                }
                .buttonStyle(.terminalDanger) // cascading reset of role + downstream — cautionary
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(Spacing.medium)
        .frame(width: SheetLayout.standardWidth)
        .background(Colors.surfacePrimary)
        .fontDesign(.monospaced)
    }
}

#Preview("Empty") {
    @Previewable @State var comment = ""
    @Previewable @State var isPresented = true
    RestartRoleSheet(
        roleName: "Software Engineer",
        comment: $comment,
        isPresented: $isPresented,
        onRestart: {}
    )
}

#Preview("With Instructions") {
    @Previewable @State var comment = "Please focus on error handling this time. The previous implementation was missing try/catch blocks around the network calls."
    @Previewable @State var isPresented = true
    RestartRoleSheet(
        roleName: "Software Engineer",
        comment: $comment,
        isPresented: $isPresented,
        onRestart: {}
    )
}

#Preview("Long Role Name") {
    @Previewable @State var comment = ""
    @Previewable @State var isPresented = true
    RestartRoleSheet(
        roleName: "Senior Principal Staff Software Engineer",
        comment: $comment,
        isPresented: $isPresented,
        onRestart: {}
    )
}
