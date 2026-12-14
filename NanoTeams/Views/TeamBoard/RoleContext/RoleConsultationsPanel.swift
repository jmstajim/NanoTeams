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
            .padding(.horizontal, Spacing.s)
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

    static func responseTint(for status: ConsultationStatus) -> Color {
        switch status {
        case .completed: return Colors.successTint
        case .failed: return Colors.errorTint
        default: return Colors.neutralTint
        }
    }

    static func iconTint(for status: ConsultationStatus) -> Color {
        switch status {
        case .completed: return Colors.success
        case .failed: return Colors.error
        default: return Colors.warning
        }
    }

    static func statusGlyph(for status: ConsultationStatus) -> String {
        switch status {
        case .completed: return TerminalGlyph.done
        case .failed: return TerminalGlyph.failed
        default: return TerminalGlyph.working
        }
    }
}
