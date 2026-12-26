import SwiftUI

// MARK: - Native macOS integration approval card list

/// Held native macOS integration tool calls for `taskID` (Autovisor only).
/// Rendered in `TeamActivityFeedView` and `QuickCaptureFormView` (including `.running`).
struct MacOSApprovalCardList: View {
    let taskID: Int
    var roleDefinitions: [TeamRoleDefinition] = []

    @Environment(NTMSOrchestrator.self) private var store

    var body: some View {
        ApprovalCardListView(
            taskID: taskID,
            requests: store.macOSApprovalRequests,
            roleDefinitions: roleDefinitions,
            defaultRoleName: "Autovisor"
        ) { request, roleName in
            MacOSApprovalCard(taskID: taskID, request: request, roleName: roleName)
        }
    }
}

// MARK: - What the card says

nonisolated enum MacOSApprovalCardText {

    static let argumentsMaxHeight: CGFloat = 180
    static let unmeasuredArgumentsHeight: CGFloat = .infinity
    static let allowOnceLabel = "Allow Once"

    static func argumentsHeight(measured: CGFloat) -> CGFloat {
        min(measured, argumentsMaxHeight)
    }

    static func allowInLabel(for request: MacOSApprovalRequest) -> String {
        "Allow in \(request.grantTargetName)"
    }

    static func grant(for request: MacOSApprovalRequest) -> ApprovalGrant {
        let label = allowInLabel(for: request)
        let help: String
        if let container = request.targetContainer, !container.isEmpty, request.integration.supportsAllowlist {
            help = "Always allow \(request.integration.displayName) \(request.actionKind.displayName) in \(container)"
        } else {
            help = "Always allow \(request.integration.displayName) \(request.actionKind.displayName)"
        }
        return ApprovalGrant(label: label, help: help)
    }

    static func headline(roleName: String, request: MacOSApprovalRequest) -> String {
        if let container = request.targetContainer, !container.isEmpty {
            return "\(roleName) wants to run \(request.action) in \(container)"
        }
        return "\(roleName) wants to run \(request.action) on \(request.integration.displayName)"
    }
}

// MARK: - Approval card

private struct MacOSApprovalCard: View {
    let taskID: Int
    let request: MacOSApprovalRequest
    let roleName: String

    @Environment(NTMSOrchestrator.self) private var store
    @State private var argumentsHeight: CGFloat = MacOSApprovalCardText.unmeasuredArgumentsHeight

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            header

            if request.actionKind == .delete {
                destructiveTag
            }

            if !request.reason.isEmpty {
                Text(request.reason)
                    .font(Typography.caption)
                    .foregroundStyle(Colors.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            let shown = request.argumentsDisplay
            ApprovalArgumentsBlock(
                hasNoArguments: request.hasNoArguments,
                display: shown.display,
                hadHidden: shown.hadHidden,
                hiddenWarningText: "These arguments contain invisible or direction-changing characters. "
                    + "They are shown below as \\u{…} and will be used as written.",
                maxHeight: MacOSApprovalCardText.argumentsMaxHeight,
                measuredHeight: argumentsHeight,
                onMeasuredHeightChange: { argumentsHeight = $0 },
                hasLeadingAccentWarning: true
            )

            SingleDecisionApprovalAdviceView(
                grant: MacOSApprovalCardText.grant(for: request),
                allowLabel: MacOSApprovalCardText.allowOnceLabel,
                onAllow: { resolve(.allowOnce) },
                onDeny: { resolve(.deny) },
                onAlways: { resolve(.allowInContainer) },
                fetchDecision: {
                    let decision = await store.requestMacOSJudgeAdvice(
                        taskID: taskID, stepID: request.stepID, callKey: request.callKey)
                    return decision.map { (allowed: $0.allowed, reason: $0.reason) }
                }
            )
            .id(request.createdAt)
        }
        .modifier(ApprovalCardSurface())
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.xxs) {
            Image(systemName: request.integration.icon)
                .foregroundStyle(Colors.warning)
                .accessibilityHidden(true)
            Text(MacOSApprovalCardText.headline(roleName: roleName, request: request))
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(Typography.termSm.weight(.semibold))
        .foregroundStyle(Colors.textPrimary)
        .help(request.toolName)
    }

    private var destructiveTag: some View {
        Text("DESTRUCTIVE")
            .font(Typography.term2xs.weight(.semibold))
            .tracking(Typography.labelTracking)
            .foregroundStyle(Colors.error)
            .lineLimit(1)
            .padding(.horizontal, Spacing.xs)
            .padding(.vertical, Spacing.xxs)
            .background(
                RoundedRectangle.squircle(CornerRadius.micro)
                    .fill(Colors.errorTint)
            )
            .overlay(
                RoundedRectangle.squircle(CornerRadius.micro)
                    .strokeBorder(Colors.error.opacity(DynamicTintOpacity.stroke), lineWidth: Spacing.hairline)
            )
            .fixedSize()
    }

    private func resolve(_ choice: MacOSApprovalChoice) {
        store.resolveMacOSApproval(
            taskID: taskID, stepID: request.stepID, callKey: request.callKey, choice: choice)
    }
}

#Preview("macOS Approval — Calendar Create") {
    @Previewable @State var store = PreviewStore.make()
    let previewDate = Calendar.current.date(
        from: DateComponents(year: 2026, month: 12, day: 7, hour: 22, minute: 30)
    ) ?? Date()
    let request = MacOSApprovalRequest(
        taskID: 1,
        stepID: "software_engineer",
        callKey: "preview-macos-1",
        integration: .calendar,
        toolName: ToolNames.macOSCalendar,
        action: "create_event",
        actionKind: .create,
        targetContainer: "Work",
        argumentsJSON: """
        {
          "calendar": "Work",
          "end": "2026-12-08T22:45:00Z",
          "notes": "Review release checklist before tagging v1.4.",
          "start": "2026-12-08T22:30:00Z",
          "title": "Release readiness sync"
        }
        """,
        reason: "Creates a new event in the Work calendar.",
        createdAt: previewDate
    )
    MacOSApprovalCard(taskID: 1, request: request, roleName: "Software Engineer")
        .environment(store)
        .padding(Spacing.medium)
        .frame(width: 480)
        .background(Colors.surfacePrimary)
        .fontDesign(.monospaced)
}
