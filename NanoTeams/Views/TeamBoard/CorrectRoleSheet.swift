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

    var body: some View {
        RoleFeedbackSheet(
            title: "Correct Role",
            subtitle: "\(roleName) will resume with your guidance applied",
            systemImage: "arrow.uturn.backward",
            fieldLabel: "Guidance",
            editorAccessibilityLabel: "Correction text",
            submitTitle: "Apply & Resume",
            comment: $comment,
            isPresented: $isPresented,
            onSubmit: onSubmit
        )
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
