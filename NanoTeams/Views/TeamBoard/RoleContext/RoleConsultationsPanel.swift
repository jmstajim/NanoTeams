import SwiftUI

/// Expandable disclosure panel listing teammate consultations for the selected role.
struct RoleConsultationsPanel: View {
    let consultations: [TeammateConsultation]
    @Binding var isExpanded: Bool

    var body: some View {
        RoleContextDisclosureSection(
            title: "Consultations",
            count: consultations.count,
            icon: "bubble.left.and.bubble.right",
            color: Colors.info,
            isExpanded: $isExpanded
        ) {
            VStack(alignment: .leading, spacing: Spacing.xs) {
                ForEach(consultations, id: \.id) { consultation in
                    consultationRow(consultation)
                }
            }
            .padding(.horizontal, Spacing.small)
            .padding(.bottom, Spacing.xs)
        }
    }

    private func consultationRow(_ consultation: TeammateConsultation) -> some View {
        VStack(alignment: .leading, spacing: Spacing.xxs) {
            HStack(spacing: Spacing.xs) {
                Image(systemName: "bubble.left.and.bubble.right")
                    .foregroundStyle(Colors.info)
                    .font(Typography.termXs)
                Text("Asked \(consultation.consultedRole.displayName)")
                    .font(Typography.termXs.weight(.semibold))
                    .foregroundStyle(Colors.textPrimary)
                Spacer()
                StatusGlyph(
                    glyph: Self.statusGlyph(for: consultation.status),
                    color: Self.iconTint(for: consultation.status),
                    font: Typography.termSm
                )
            }
            Text(consultation.question)
                .font(Typography.termXs)
                .foregroundStyle(Colors.textSecondary)
                .lineLimit(2)
            if let response = consultation.response {
                Text(response)
                    .font(Typography.termXs)
                    .foregroundStyle(Colors.textPrimary)
                    .lineLimit(3)
                    .padding(Spacing.xsPlus)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Self.responseTint(for: consultation.status))
                    .overlay(alignment: .leading) {
                        Rectangle()
                            .fill(Self.iconTint(for: consultation.status))
                            .frame(width: 2)
                    }
            }
        }
        .padding(.vertical, Spacing.xs)
    }

    private static func statusPresentation(
        for status: ConsultationStatus
    ) -> (responseTint: Color, iconTint: Color, glyph: String) {
        switch status {
        case .completed: (Colors.successTint, Colors.success, TerminalGlyph.done)
        case .failed: (Colors.errorTint, Colors.error, TerminalGlyph.failed)
        default: (Colors.neutralTint, Colors.warning, TerminalGlyph.working)
        }
    }

    static func responseTint(for status: ConsultationStatus) -> Color {
        statusPresentation(for: status).responseTint
    }

    static func iconTint(for status: ConsultationStatus) -> Color {
        statusPresentation(for: status).iconTint
    }

    static func statusGlyph(for status: ConsultationStatus) -> String {
        statusPresentation(for: status).glyph
    }
}
