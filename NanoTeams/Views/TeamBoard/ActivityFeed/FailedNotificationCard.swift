import SwiftUI

/// Card body for `ActivityNotificationType.failed` — shows the error message and a
/// "check role details" hint.
struct FailedNotificationCard: View {
    let errorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.small) {
            if let error = errorMessage, !error.isEmpty {
                HStack(alignment: .firstTextBaseline, spacing: Spacing.xs) {
                    StatusGlyph(glyph: TerminalGlyph.failed, color: Colors.error)
                    Text(error)
                        .font(Typography.caption)
                        .foregroundStyle(Colors.textSecondary)
                        .lineLimit(3)
                }
            }
            Text("Check role details for more information.")
                .font(Typography.caption)
                .foregroundStyle(Colors.textSecondary)
        }
    }
}

#Preview("Failed Notification Card") {
    VStack(alignment: .leading, spacing: Spacing.medium) {
        FailedNotificationCard(
            errorMessage: "Model request timed out after 120s while waiting for tool response."
        )
        TerminalDivider()
        FailedNotificationCard(errorMessage: nil)
    }
    .padding(Spacing.medium)
    .frame(width: 420)
    .background(Colors.surfacePrimary)
    .fontDesign(.monospaced)
}
