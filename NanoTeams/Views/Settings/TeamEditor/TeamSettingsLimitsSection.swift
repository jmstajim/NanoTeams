import SwiftUI

/// Limits settings section extracted from TeamSettingsDetailView (SRP).
/// Configures consultation, meeting, and change request limits.
struct TeamSettingsLimitsSection: View {
    @Binding var limits: TeamLimits

    @State private var consultationExpanded = false
    @State private var changeRequestsExpanded = false

    var body: some View {
        SettingsCard(
            header: "Limits",
            info: "Limits prevent runaway collaboration costs. Adjust based on team complexity. "
                + "How many roles of a task may run at the same time is not a team limit — it is a "
                + "property of the server they share, and lives in Settings \u{2192} LLM \u{2192} Parallel Roles."
        ) {
            VStack(alignment: .leading, spacing: Spacing.small) {
                SettingsDisclosureRow(
                    title: "Consultation & Meetings",
                    icon: "bubble.left.and.bubble.right",
                    isExpanded: $consultationExpanded
                ) {
                    VStack(alignment: .leading, spacing: Spacing.xs) {
                        limitsRow("Consultations per step", subtitle: "How many times a role can ask teammates",
                                  value: $limits.maxConsultationsPerStep, range: 1...20)
                        limitsRow("Same teammate asks", subtitle: "Maximum questions to one teammate per step",
                                  value: $limits.maxSameTeammateAsks, range: 1...10)
                        limitsRow("Meetings per run", subtitle: "Maximum team meetings in a single task run",
                                  value: $limits.maxMeetingsPerRun, range: 1...20)
                        limitsRow("Meeting turns", subtitle: "Maximum discussion turns per meeting",
                                  value: $limits.maxMeetingTurns, range: 5...50)
                        limitsRow("Meeting tool iterations", subtitle: "Tool calls per meeting turn",
                                  value: $limits.maxMeetingToolIterationsPerTurn, range: 1...10)
                    }
                    .padding(.top, Spacing.xs)
                }

                SettingsDisclosureRow(
                    title: "Change Requests",
                    icon: "arrow.triangle.2.circlepath",
                    isExpanded: $changeRequestsExpanded
                ) {
                    VStack(alignment: .leading, spacing: Spacing.xs) {
                        limitsRow("Change requests per run",
                                  subtitle: limits.maxChangeRequestsPerRun == 0 ? "Disabled" : "Peer revision requests per task run",
                                  value: $limits.maxChangeRequestsPerRun, range: 0...10,
                                  zeroLabel: "Off")
                        limitsRow("Amendments per step",
                                  subtitle: limits.maxAmendmentsPerStep == 0 ? "Disabled" : "Maximum revisions a step can receive",
                                  value: $limits.maxAmendmentsPerStep, range: 0...10,
                                  zeroLabel: "Off")
                    }
                    .padding(.top, Spacing.xs)
                }
            }
        }
    }

    // MARK: - Helper

    @ViewBuilder
    private func limitsRow(_ title: String, subtitle: String, value: Binding<Int>, range: ClosedRange<Int>, zeroLabel: String? = nil) -> some View {
        HStack(spacing: Spacing.xs) {
            Text(title)
            InfoTip(subtitle, accessibilityLabel: "About \(title)")
            Spacer()
            HStack(spacing: Spacing.xs) {
                if let zeroLabel, value.wrappedValue == 0 {
                    Text(zeroLabel).monospacedDigit()
                } else {
                    Text("\(value.wrappedValue)").monospacedDigit()
                }
                TerminalStepperButtons(value: value, range: range)
            }
        }
        .infoTipHoverScope()
    }
}

#Preview("Team Limits") {
    @Previewable @State var limits = TeamLimits.default

    ScrollView {
        VStack {
            TeamSettingsLimitsSection(limits: $limits)
        }
        .padding(Spacing.medium)
    }
    .frame(width: 480)
    .background(Colors.surfacePrimary)
}
