import SwiftUI

// MARK: - Watchtower Notification Banner

/// Flat Phosphor Tiling triage row for notifications that require Supervisor attention.
/// Supports inline response for Supervisor questions.
/// Content views are in WatchtowerNotificationBanner+Content.swift.
struct WatchtowerNotificationBanner: View {
    let notification: WatchtowerNotificationType
    var taskTitle: String? = nil
    var isChatMode: Bool = false
    var roleDefinition: TeamRoleDefinition? = nil
    let onDismiss: () -> Void
    let onViewDetails: () -> Void
    let onAcceptRole: (String) async -> Bool
    let onAcceptTask: (Int) async -> Bool
    let onSubmitAnswer: (String, String, [StagedAttachment], [String]) async -> Bool
    /// Step id and the note already typed in the answer field.
    let onRequestQuestionnaire: (String, String) async -> Bool
    let onStageAttachment: (String, URL) -> StagedAttachment?
    let onRemoveAttachment: (StagedAttachment) -> Void

    /// Work-folder root for the composer's "/" skills picker (nil → global only).
    var skillsProjectRoot: URL? = nil

    @Environment(\.accessibilityReduceMotion) var reduceMotion
    @State var answerText = ""
    @State var answerAttachments: [StagedAttachment] = []
    @State var answerClippedTexts: [Clip] = []
    @State var isSubmitting = false
    @State var isComposerExpanded = false

    /// Triage row styling: terminal glyph + short kind label + semantic accent color.
    private var inboxStyle: (glyph: String, label: String, color: Color) {
        let color = notification.color(isChatMode: isChatMode)
        switch notification {
        case .supervisorInput: return (TerminalGlyph.prompt, "input", color)
        case .acceptance:      return (TerminalGlyph.review, "review", color)
        case .failed:          return (TerminalGlyph.failed, "failed", color)
        case .taskDone:        return (TerminalGlyph.done, "done", color)
        case .timedOut:        return (TerminalGlyph.paused, "timeout", color)
        case .bashApprovalNeeded: return (TerminalGlyph.prompt, "bash", color)
        case .mcpApprovalNeeded:  return (TerminalGlyph.prompt, "mcp", color)
        case .macOSApprovalNeeded: return (TerminalGlyph.prompt, "macos", color)
        case .computerUseApprovalNeeded: return (TerminalGlyph.prompt, "screen", color)
        }
    }

    private var notificationRole: Role? {
        switch notification {
        case .supervisorInput(_, _, let role, _, _): return role
        case .acceptance(_, let roleID, _): return Role.fromID(roleID)
        case .failed(_, let role, _): return role
        case .bashApprovalNeeded(_, _, _, let role, _): return role
        case .mcpApprovalNeeded(_, _, _, _, let role, _): return role
        case .macOSApprovalNeeded(_, _, _, _, let role, _): return role
        case .computerUseApprovalNeeded(_, _, _, _, let role, _): return role
        case .taskDone, .timedOut: return nil
        }
    }

    private var roleDisplayName: String? {
        if let name = roleDefinition?.name, !name.isEmpty { return name }
        if case .acceptance(_, _, let roleName) = notification { return roleName }
        return notificationRole?.displayName
    }

    @ViewBuilder
    private func roleAvatar(for role: Role) -> some View {
        if roleDefinition != nil {
            ActivityFeedRoleAvatar(
                role: role,
                roleDefinition: roleDefinition,
                size: 14
            )
            .accessibilityHidden(true)
        } else {
            Image(systemName: SystemTemplates.roles[role.baseID]?.icon ?? "person")
                .font(Typography.termXs.weight(.semibold))
                .foregroundStyle(role.tintColor)
                .frame(width: 14, height: 14)
                .fixedSize()
                .accessibilityHidden(true)
        }
    }

    /// VoiceOver summary — the state word + task.
    private var accessibilitySummary: String {
        if let taskTitle { return "\(inboxStyle.label): \(taskTitle)" }
        return inboxStyle.label
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xsPlus) {
            // Single-line triage header: status glyph + kind tag + preserved role icon & name + task + dismiss
            HStack(spacing: Spacing.xsPlus) {
                StatusGlyph(glyph: inboxStyle.glyph, color: inboxStyle.color, font: Typography.termSm)

                Text(inboxStyle.label.uppercased())
                    .font(Typography.term2xs.weight(.semibold))
                    .tracking(Typography.labelTracking)
                    .foregroundStyle(inboxStyle.color)
                    .lineLimit(1)
                    .fixedSize()

                if let role = notificationRole, let roleDisplayName {
                    HStack(spacing: Spacing.xs) {
                        roleAvatar(for: role)
                        Text(roleDisplayName)
                            .font(Typography.termSm.weight(.medium))
                            .foregroundStyle(Colors.textPrimary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    .layoutPriority(1)
                }

                if let taskTitle {
                    Text("·")
                        .font(Typography.termXs)
                        .foregroundStyle(Colors.textSecondary)
                        .lineLimit(1)
                        .fixedSize()
                    Text(taskTitle)
                        .font(Typography.termXs)
                        .foregroundStyle(Colors.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .help(taskTitle)
                }

                Spacer(minLength: Spacing.xs)

                DismissButton(onDismiss: onDismiss)
            }

            // Content — compact answer field / accept buttons / pointer / error
            notificationContent
        }
        .padding(.horizontal, Spacing.m)
        .padding(.vertical, Spacing.s)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Colors.surfaceCard)
        .overlay(alignment: .bottom) {
            TerminalDivider()
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(accessibilitySummary)
    }
}

// MARK: - Dismiss Button

private struct DismissButton: View {
    let onDismiss: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button {
            onDismiss()
        } label: {
            Image(systemName: "xmark")
                .font(Typography.term2xs.weight(.semibold))
                .foregroundStyle(isHovered ? Colors.textPrimary : Colors.textSecondary)
                .frame(width: 22, height: 22)
                .background(isHovered ? Colors.surfaceHover : Color.clear)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .accessibilityLabel("Dismiss notification")
        .trackHover($isHovered)
    }
}

// MARK: - Preview

#Preview("Notification Types") {
    @Previewable @State var config = PreviewStore.configuration()
    @Previewable @State var dictation = DictationService()
    VStack(spacing: Spacing.s) {
        WatchtowerNotificationBanner(
            notification: .supervisorInput(
                stepID: "preview",
                question: "What should be the priority for this feature? Should we focus on performance or user experience first?",
                role: .tpm,
                toolCallID: nil
            ),
            onDismiss: {},
            onViewDetails: {},
            onAcceptRole: { _ in true },
            onAcceptTask: { _ in true },
            onSubmitAnswer: { _, _, _, _ in true },
            onRequestQuestionnaire: { _, _ in true },
            onStageAttachment: { _, _ in nil },
            onRemoveAttachment: { _ in }
        )

        WatchtowerNotificationBanner(
            notification: .acceptance(
                stepID: "preview",
                roleID: "softwareEngineer",
                roleName: "Software Engineer"
            ),
            onDismiss: {},
            onViewDetails: {},
            onAcceptRole: { _ in true },
            onAcceptTask: { _ in true },
            onSubmitAnswer: { _, _, _, _ in true },
            onRequestQuestionnaire: { _, _ in true },
            onStageAttachment: { _, _ in nil },
            onRemoveAttachment: { _ in }
        )

        WatchtowerNotificationBanner(
            notification: .failed(
                stepID: "preview",
                role: .softwareEngineer,
                errorMessage: "Build failed with 3 errors in AuthenticationService.swift"
            ),
            onDismiss: {},
            onViewDetails: {},
            onAcceptRole: { _ in true },
            onAcceptTask: { _ in true },
            onSubmitAnswer: { _, _, _, _ in true },
            onRequestQuestionnaire: { _, _ in true },
            onStageAttachment: { _, _ in nil },
            onRemoveAttachment: { _ in }
        )

        WatchtowerNotificationBanner(
            notification: .taskDone(
                taskID: Int(),
                taskTitle: "Implement user authentication"
            ),
            onDismiss: {},
            onViewDetails: {},
            onAcceptRole: { _ in true },
            onAcceptTask: { _ in true },
            onSubmitAnswer: { _, _, _, _ in true },
            onRequestQuestionnaire: { _, _ in true },
            onStageAttachment: { _, _ in nil },
            onRemoveAttachment: { _ in }
        )
    }
    .padding(Spacing.m)
    .frame(width: 500)
    .background(NTMSBackground())
    .fontDesign(.monospaced)
    .environment(config)
    .environment(dictation)
}
