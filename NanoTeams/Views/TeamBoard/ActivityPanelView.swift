import SwiftUI

// MARK: - Activity Panel View

/// Left/main panel containing the 1-line pipeline strip, optional selected-role context drawer,
/// and unified hairline activity feed.
struct ActivityPanelView: View {
    let run: Run?
    let roleDefinitions: [TeamRoleDefinition]
    @Binding var selectedRoleID: String?
    let supervisorReviewArtifacts: [String]
    let producedArtifacts: Set<String>
    let isFinalReviewStage: Bool
    var isChatMode: Bool = false
    let isReadOnly: Bool
    var onReviewTask: (() -> Void)? = nil
    let onRequestChanges: (String, String) -> Void
    var onRestartRole: ((String, String) -> Void)? = nil
    var onCorrectRole: ((String, String) -> Void)? = nil
    var isPaused: Bool = false
    var meetingParticipants: Set<String> = []
    var queuedRoles: Set<String> = []
    var isGraphPanelVisible: Bool = false
    var rightRailMode: TeamBoardRightRailMode = .graph

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let nonSupervisorCount = roleDefinitions.count(where: { !$0.isSupervisor })
        let showsPipelineStrip = !isGraphPanelVisible && nonSupervisorCount > 1
        let inspectorMirrorsSelection = isGraphPanelVisible && rightRailMode == .inspector

        VStack(spacing: 0) {
            if showsPipelineStrip {
                RolePipelineStrip(
                    roleDefinitions: roleDefinitions,
                    roleStatuses: run?.roleStatuses ?? [:],
                    selectedRoleID: $selectedRoleID,
                    isPaused: isPaused,
                    meetingParticipants: meetingParticipants,
                    queuedRoles: queuedRoles
                )
            }

            if let roleID = selectedRoleID {
                if inspectorMirrorsSelection {
                    RoleFeedFilterBar(
                        roleID: roleID,
                        roleDefinitions: roleDefinitions,
                        onClear: {
                            withAnimation(reduceMotion ? nil : Animations.quick) {
                                selectedRoleID = nil
                            }
                        }
                    )
                } else {
                    RoleContextBanner(
                        roleID: roleID,
                        run: run,
                        roleDefinitions: roleDefinitions,
                        isInMeeting: meetingParticipants.contains(roleID),
                        isQueued: queuedRoles.contains(roleID),
                        isPaused: isPaused,
                        onDeselect: {
                            selectedRoleID = nil
                        },
                        onRestart: isReadOnly ? nil : onRestartRole,
                        onCorrect: isReadOnly ? nil : onCorrectRole,
                        isReadOnly: isReadOnly
                    )
                }
                TerminalDivider()
            }

            TeamActivityFeedView(
                run: run,
                roleDefinitions: roleDefinitions,
                supervisorReviewArtifacts: supervisorReviewArtifacts,
                producedArtifacts: producedArtifacts,
                isFinalReviewStage: isFinalReviewStage,
                isChatMode: isChatMode,
                isReadOnly: isReadOnly,
                filterRoleID: selectedRoleID,
                onSelectRole: { roleID in
                    selectedRoleID = roleID
                },
                onReviewTask: onReviewTask,
                onRequestChanges: onRequestChanges
            )
        }
        .clipped()
    }
}

// MARK: - Role Feed Filter Bar

/// Minimal 26pt 1-line filter bar shown when `RoleInspectorPanel` already displays the
/// selected role's full context, so the feed still shows why it is filtered and offers
/// a 1-click reset.
private struct RoleFeedFilterBar: View {
    let roleID: String
    let roleDefinitions: [TeamRoleDefinition]
    let onClear: () -> Void

    @State private var isClearHovered = false

    var body: some View {
        let roleDef = roleDefinitions.first { $0.id == roleID }
        let roleName = roleDefinitions.roleName(for: roleID)
        let resolvedRole: Role = roleDef.map(Role.fromDefinition) ?? .custom(id: roleID)

        HStack(spacing: Spacing.xs) {
            Text("Filtering:")
                .font(Typography.termXs)
                .foregroundStyle(Colors.textSecondary)
                .lineLimit(1)

            ActivityFeedRoleAvatar(role: resolvedRole, roleDefinition: roleDef, size: 14)

            Text(roleName)
                .font(Typography.termXs.weight(.semibold))
                .foregroundStyle(Colors.textPrimary)
                .lineLimit(1)
                .truncationMode(.tail)

            Spacer(minLength: Spacing.xs)

            Button(action: onClear) {
                HStack(spacing: Spacing.xxs) {
                    Text("Clear")
                    Image(systemName: "xmark")
                        .font(Typography.term2xs.weight(.medium))
                }
                .font(Typography.termXs.weight(.medium))
                .foregroundStyle(isClearHovered ? Colors.textPrimary : Colors.textSecondary)
                .padding(.horizontal, Spacing.xs)
                .frame(height: 20)
                .background(isClearHovered ? Colors.surfaceHover : .clear)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .trackHover($isClearHovered)
            .animationWithReduceMotion(Animations.quick, value: isClearHovered)
            .help("Clear role filter")
            .accessibilityLabel("Clear filter for \(roleName)")
        }
        .padding(.horizontal, Spacing.small)
        .frame(height: Spacing.barHeight)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Colors.surfaceCard)
        .overlay(alignment: .leading) {
            Rectangle()
                .fill(Colors.accent)
                .frame(width: 2)
        }
        .accessibilityElement(children: .contain)
    }
}

// MARK: - Previews

#Preview("Activity Panel — No Role Selected") {
    @Previewable @State var store = PreviewStore.make()
    @Previewable @State var dictation = DictationService()
    @Previewable @State var selectedRoleID: String? = nil
    ActivityPanelView(
        run: nil,
        roleDefinitions: Team.default.roles,
        selectedRoleID: $selectedRoleID,
        supervisorReviewArtifacts: [],
        producedArtifacts: [],
        isFinalReviewStage: false,
        isReadOnly: false,
        onRequestChanges: { _, _ in }
    )
    .environment(store)
    .environment(store.contextFill)
    .environment(store.engineState)
    .environment(store.configuration)
    .environment(store.streamingPreviewManager)
    .environment(dictation)
    .frame(width: 500, height: 600)
}

#Preview("Activity Panel — Role Selected") {
    @Previewable @State var store = PreviewStore.make()
    @Previewable @State var dictation = DictationService()
    @Previewable @State var selectedRoleID: String? = Team.default.roles.first(where: { !$0.isSupervisor })?.id
    let team = Team.default
    ActivityPanelView(
        run: Run(id: 0, roleStatuses: [team.roles[1].id: .working]),
        roleDefinitions: team.roles,
        selectedRoleID: $selectedRoleID,
        supervisorReviewArtifacts: [],
        producedArtifacts: ["Supervisor Task"],
        isFinalReviewStage: false,
        isReadOnly: false,
        onRequestChanges: { _, _ in }
    )
    .environment(store)
    .environment(store.contextFill)
    .environment(store.engineState)
    .environment(store.configuration)
    .environment(store.streamingPreviewManager)
    .environment(dictation)
    .frame(width: 500, height: 600)
}
