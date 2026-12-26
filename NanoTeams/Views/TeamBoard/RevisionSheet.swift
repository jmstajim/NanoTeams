import SwiftUI

struct RoleFeedbackSheet: View {
    let title: String
    let subtitle: String
    let systemImage: String
    let fieldLabel: String
    let editorAccessibilityLabel: String
    let submitTitle: String
    @Binding var comment: String
    @Binding var isPresented: Bool
    let onSubmit: () -> Void

    @Environment(DictationService.self) private var dictation

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.small) {
            SheetHeader(
                title: title,
                subtitle: subtitle,
                systemImage: systemImage
            )

            VStack(alignment: .leading, spacing: Spacing.small) {
                MonoLabel(text: fieldLabel)

                TextEditor(text: $comment)
                    .frame(height: SheetLayout.textEditorHeight)
                    .inputSurface(.editor)
                    .accessibilityLabel(editorAccessibilityLabel)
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

                Button(submitTitle) {
                    // Flush pending dictation so the final transcript lands
                    // in `comment` before `onSubmit` reads it upstream.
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
        .padding(Spacing.medium)
        .frame(width: SheetLayout.standardWidth)
        .background(Colors.surfacePrimary)
        .fontDesign(.monospaced)
    }
}

/// Sheet for requesting changes to a role's output with feedback text.
/// Used in `TeamActivityFeedView` when a role needs revision.
struct RevisionSheet: View {
    let roleName: String
    @Binding var comment: String
    @Binding var isPresented: Bool
    let onSubmit: () -> Void

    var body: some View {
        RoleFeedbackSheet(
            title: "Request Changes",
            subtitle: "Provide feedback for \(roleName) to address",
            systemImage: "exclamationmark.bubble",
            fieldLabel: "Feedback",
            editorAccessibilityLabel: "Feedback text",
            submitTitle: "Submit Feedback",
            comment: $comment,
            isPresented: $isPresented,
            onSubmit: onSubmit
        )
    }
}

#Preview("Empty") {
    @Previewable @State var comment = ""
    @Previewable @State var isPresented = true
    RevisionSheet(
        roleName: "Product Manager",
        comment: $comment,
        isPresented: $isPresented,
        onSubmit: {}
    )
    .environment(DictationService())
}

#Preview("With Feedback") {
    @Previewable @State var comment = "The requirements are missing non-functional requirements. Please add sections for:\n- Performance targets (response time, throughput)\n- Security requirements (authentication, authorization)\n- Scalability constraints"
    @Previewable @State var isPresented = true
    RevisionSheet(
        roleName: "Product Manager",
        comment: $comment,
        isPresented: $isPresented,
        onSubmit: {}
    )
    .environment(DictationService())
}

#Preview("Disabled Submit") {
    @Previewable @State var comment = "   "
    @Previewable @State var isPresented = true
    RevisionSheet(
        roleName: "UX Designer",
        comment: $comment,
        isPresented: $isPresented,
        onSubmit: {}
    )
    .environment(DictationService())
}
