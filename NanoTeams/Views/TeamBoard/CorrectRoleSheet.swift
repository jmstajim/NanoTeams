import SwiftUI

/// Sheet for correcting an active role mid-pause. The role resumes with the
/// Supervisor's guidance applied — prior conversation, artifacts, and session
/// are preserved. Used from `RoleContextBanner` and graph node context menus
/// when the task is paused.
struct CorrectRoleSheet: View {
    let roleName: String
    @Binding var comment: String
    @Binding var isPresented: Bool
    let onSubmit: () -> Void

    @Environment(DictationService.self) private var dictation

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            SheetHeader(
                title: "Correct Role",
                subtitle: "\(roleName) will resume with your guidance applied",
                systemImage: "arrow.uturn.backward"
            )

            VStack(alignment: .leading, spacing: Spacing.s) {
                MonoLabel(text: "Guidance")

                TextEditor(text: $comment)
                    .frame(height: SheetLayout.textEditorHeight)
                    .inputSurface(.editor)
                    .accessibilityLabel("Correction text")
            }

            HStack {
                Button("Cancel") {
                    dictation.stop()
                    comment = ""
                    isPresented = false
                }
                .buttonStyle(.terminalSecondary)
                .keyboardShortcut(.cancelAction)

                Spacer()

                DictationMicButton(text: $comment)

                Button("Apply & Resume") {
                    dictation.flushAndThen {
                        onSubmit()
                        comment = ""
                        isPresented = false
                    }
                }
                .buttonStyle(.terminalPrimary)
                .keyboardShortcut(.defaultAction)
                .disabled(comment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(Spacing.m)
        .frame(width: SheetLayout.standardWidth)
        .background(Colors.surfacePrimary)
        .fontDesign(.monospaced)
    }
}

#Preview("Empty") {
    @Previewable @State var comment = ""
    @Previewable @State var isPresented = true
    CorrectRoleSheet(
        roleName: "Product Manager",
        comment: $comment,
        isPresented: $isPresented,
        onSubmit: {}
    )
    .environment(DictationService())
}
