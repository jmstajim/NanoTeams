import SwiftUI

// MARK: - Role Pipeline Strip

/// Crisp 1-line horizontal pipeline bar along the top of the Team Board feed:
/// `ALL | [role.icon + name · status] -> [role.icon + name · status]`
/// Clicking a role focuses/inspects it; clicking `ALL` or the active role clears the filter.
struct RolePipelineStrip: View {
    let roleDefinitions: [TeamRoleDefinition]
    let roleStatuses: [String: RoleExecutionStatus]
    @Binding var selectedRoleID: String?
    var isPaused: Bool = false
    var meetingParticipants: Set<String> = []
    var queuedRoles: Set<String> = []

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let pipelineRoles = roleDefinitions.filter { !$0.isSupervisor }
        let displayedRoles = pipelineRoles.isEmpty ? roleDefinitions : pipelineRoles

        ScrollView(.horizontal) {
            HStack(spacing: 0) {
                allButton

                Rectangle()
                    .fill(Colors.borderSubtle)
                    .frame(width: Spacing.hairline, height: 14)
                    .padding(.horizontal, Spacing.xs)

                ForEach(Array(displayedRoles.enumerated()), id: \.element.id) { index, roleDef in
                    if index > 0 {
                        Text("->")
                            .font(Typography.term2xs)
                            .foregroundStyle(Colors.textSecondary)
                            .lineLimit(1)
                            .padding(.horizontal, Spacing.xxs)
                            .accessibilityHidden(true)
                    }

                    pipelineNode(for: roleDef)
                }
            }
            .padding(.horizontal, Spacing.small)
            .padding(.vertical, Spacing.xs)
        }
        .scrollIndicators(.never)
        .background(Colors.surfaceBackground)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Colors.borderSubtle)
                .frame(height: Spacing.hairline)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Role pipeline")
    }

    private var allButton: some View {
        let isSelected = selectedRoleID == nil
        return Button {
            withAnimation(reduceMotion ? nil : Animations.quick) {
                selectedRoleID = nil
            }
        } label: {
            Text("ALL")
                .font(Typography.term2xs.weight(isSelected ? .semibold : .medium))
                .tracking(Typography.labelTracking)
                .lineLimit(1)
                .foregroundStyle(isSelected ? Colors.textPrimary : Colors.textSecondary)
                .padding(.horizontal, Spacing.xsPlus)
                .padding(.vertical, 2)
                .background(isSelected ? Colors.surfaceCard : .clear)
                .overlay(
                    Rectangle()
                        .strokeBorder(isSelected ? Colors.accent : .clear, lineWidth: Spacing.hairline)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }

    private func pipelineNode(for roleDef: TeamRoleDefinition) -> some View {
        let isSelected = selectedRoleID == roleDef.id
        let status = roleStatuses[roleDef.id] ?? .idle
        let inMeeting = meetingParticipants.contains(roleDef.id)
        let isQueued = queuedRoles.contains(roleDef.id)
        let statusColor = isQueued ? Colors.neutral : status.displayColor(isInMeeting: inMeeting, isPaused: isPaused)
        let statusGlyph = isQueued ? TerminalGlyph.queued : status.glyph(isInMeeting: inMeeting, isPaused: isPaused)

        return Button {
            withAnimation(reduceMotion ? nil : Animations.quick) {
                selectedRoleID = isSelected ? nil : roleDef.id
            }
        } label: {
            HStack(spacing: Spacing.xs) {
                Image(systemName: roleDef.icon)
                    .font(Typography.term2xs.weight(.semibold))
                    .foregroundStyle(roleDef.resolvedTintColor)
                Text(roleDef.name)
                    .font(Typography.termXs.weight(isSelected ? .semibold : .medium))
                    .foregroundStyle(isSelected ? Colors.textPrimary : Colors.textSecondary)
                    .lineLimit(1)
                StatusGlyph(
                    glyph: statusGlyph,
                    color: statusColor,
                    animatesWork: !isPaused && !inMeeting && !isQueued && status == .working,
                    font: Typography.term2xs
                )
            }
            .padding(.horizontal, Spacing.xsPlus)
            .padding(.vertical, 2)
            .background(isSelected ? Colors.surfaceCard : .clear)
            .overlay(
                Rectangle()
                    .strokeBorder(isSelected ? Colors.accent : .clear, lineWidth: Spacing.hairline)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(roleDef.name), \(isQueued ? "Queued" : status.displayName(isInMeeting: inMeeting, isPaused: isPaused))")
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }
}

// MARK: - Role Context Banner

/// Compact inline context drawer shown below the pipeline strip when a role is selected.
/// Preserves the role's SF Symbol icon, status pill, collapsible context (artifacts, consultations, scratchpad),
/// and Correct / Restart / Deselect controls.
struct RoleContextBanner: View {
    let roleID: String
    let run: Run?
    let roleDefinitions: [TeamRoleDefinition]
    var isInMeeting: Bool = false
    /// Ready to run, but waiting for a concurrency slot — kept in step with the graph node
    /// so the two surfaces never describe the same role differently.
    var isQueued: Bool = false
    var isPaused: Bool = false
    let onDeselect: () -> Void
    var onRestart: ((String, String) -> Void)? = nil
    var onCorrect: ((String, String) -> Void)? = nil
    let isReadOnly: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showDetails = false
    @State private var showConsultations = false
    @State private var showScratchpad = false
    @State private var isShowingRestartSheet = false
    @State private var restartComment = ""
    @State private var isShowingCorrectSheet = false
    @State private var correctComment = ""
    @State private var bannerWidth: CGFloat = 0

    /// Below these thresholds the status pill + context summary break onto a clean
    /// second line instead of clipping `PRODUCING ● WORKING` or `1 art · 2 ask`.
    private static let wideWithSecondaryMinWidth: CGFloat = 490
    private static let wideWithoutSecondaryMinWidth: CGFloat = 360

    // MARK: - Derived State

    nonisolated static func resolveStatus(
        roleID: String,
        run: Run?,
        roleDefinitions: [TeamRoleDefinition],
        roleDef: TeamRoleDefinition?
    ) -> RoleExecutionStatus {
        if let status = run?.roleStatuses[roleID] { return status }
        guard let sysID = roleDef?.systemRoleID, let statuses = run?.roleStatuses else {
            return .idle
        }
        for candidate in roleDefinitions where candidate.systemRoleID == sysID {
            if let status = statuses[candidate.id] { return status }
        }
        return .idle
    }

    nonisolated static func resolveStep(
        roleID: String,
        run: Run?,
        roleDef: TeamRoleDefinition?
    ) -> StepExecution? {
        if let step = run?.steps.last(where: { $0.effectiveRoleID == roleID }) {
            return step
        }
        guard let sysID = roleDef?.systemRoleID else { return nil }
        return run?.steps.last(where: { $0.role.baseID == sysID })
    }

    nonisolated static func hasSecondaryContent(
        artifacts: [Artifact],
        consultations: [TeammateConsultation],
        scratchpad: String?
    ) -> Bool {
        !artifacts.isEmpty || !consultations.isEmpty || (scratchpad.map { !$0.isEmpty } ?? false)
    }

    // MARK: - Body

    var body: some View {
        let roleDef = roleDefinitions.first { $0.id == roleID }
        let status = Self.resolveStatus(
            roleID: roleID, run: run, roleDefinitions: roleDefinitions, roleDef: roleDef)
        let step = Self.resolveStep(roleID: roleID, run: run, roleDef: roleDef)
        let roleName = roleDefinitions.roleName(for: roleID)
        let consultations = step?.consultations ?? []
        let scratchpad = step?.scratchpad
        let artifacts = step?.artifacts ?? []
        let hasSecondary = Self.hasSecondaryContent(
            artifacts: artifacts, consultations: consultations, scratchpad: scratchpad)

        VStack(alignment: .leading, spacing: 0) {
            primaryRow(
                roleDef: roleDef,
                roleName: roleName,
                status: status,
                step: step,
                hasSecondary: hasSecondary,
                artifactCount: artifacts.count,
                consultationCount: consultations.count,
                hasScratchpad: !(scratchpad ?? "").isEmpty
            )
            .padding(.horizontal, Spacing.small)
            .padding(.vertical, Spacing.xs)

            if hasSecondary && showDetails {
                TerminalDivider()

                if !artifacts.isEmpty {
                    RoleArtifactBadges(artifacts: artifacts)
                        .padding(.horizontal, Spacing.small)
                        .padding(.vertical, Spacing.xs)
                }

                if !consultations.isEmpty {
                    TerminalDivider()
                    RoleConsultationsPanel(consultations: consultations, isExpanded: $showConsultations)
                }

                if let pad = scratchpad, !pad.isEmpty {
                    TerminalDivider()
                    RoleScratchpadPanel(content: pad, isExpanded: $showScratchpad)
                }
            }
        }
        .background(Colors.surfaceElevatedSubtle)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { newWidth in
            guard newWidth.isFinite, newWidth > 0 else { return }
            if abs(newWidth - bannerWidth) > 1 {
                bannerWidth = newWidth
            }
        }
        .sheet(isPresented: $isShowingRestartSheet) {
            RestartRoleSheet(
                roleName: roleDefinitions.roleName(for: roleID),
                comment: $restartComment,
                isPresented: $isShowingRestartSheet
            ) {
                onRestart?(roleID, restartComment)
            }
        }
        .sheet(isPresented: $isShowingCorrectSheet) {
            CorrectRoleSheet(
                roleName: roleDefinitions.roleName(for: roleID),
                comment: $correctComment,
                isPresented: $isShowingCorrectSheet
            ) {
                onCorrect?(roleID, correctComment)
            }
        }
    }

    // MARK: - Primary Row

    private func primaryRow(
        roleDef: TeamRoleDefinition?,
        roleName: String,
        status: RoleExecutionStatus,
        step: StepExecution?,
        hasSecondary: Bool,
        artifactCount: Int,
        consultationCount: Int,
        hasScratchpad: Bool
    ) -> some View {
        let canCorrect = isPaused && step?.status == .paused
        let resolvedRole: Role = step?.role ?? roleDef.map(Role.fromDefinition) ?? .custom(id: roleID)
        let threshold = hasSecondary
            ? Self.wideWithSecondaryMinWidth
            : Self.wideWithoutSecondaryMinWidth
        let stacksMetadata = bannerWidth > 0 && bannerWidth < threshold
        let statusPill = RoleStatusPill(
            roleDefinition: roleDef,
            statusName: isQueued
                ? "Queued"
                : status.displayName(isInMeeting: isInMeeting, isPaused: isPaused),
            statusColor: isQueued
                ? Colors.neutral
                : status.displayColor(isInMeeting: isInMeeting, isPaused: isPaused)
        )

        return VStack(alignment: .leading, spacing: Spacing.xs) {
            HStack(spacing: Spacing.small) {
                ActivityFeedRoleAvatar(role: resolvedRole, roleDefinition: roleDef, size: 16)

                Text(roleName)
                    .font(Typography.termSm.weight(.semibold))
                    .foregroundStyle(Colors.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(1)

                if !stacksMetadata {
                    statusPill
                        .fixedSize(horizontal: true, vertical: false)

                    if hasSecondary {
                        contextSummaryButton(
                            artifactCount: artifactCount,
                            consultationCount: consultationCount,
                            hasScratchpad: hasScratchpad
                        )
                    }
                }

                Spacer(minLength: Spacing.xs)

                actionButtons(canCorrect: canCorrect, canRestart: status.canRestart)
            }

            if stacksMetadata {
                HStack(spacing: Spacing.small) {
                    statusPill
                        .fixedSize(horizontal: bannerWidth >= 330, vertical: false)

                    if hasSecondary {
                        Spacer(minLength: Spacing.xs)
                        contextSummaryButton(
                            artifactCount: artifactCount,
                            consultationCount: consultationCount,
                            hasScratchpad: hasScratchpad
                        )
                    } else {
                        Spacer(minLength: 0)
                    }
                }
                .padding(.leading, bannerWidth >= 360 ? 16 + Spacing.small : 0)
            }
        }
        .accessibilityElement(children: .contain)
    }

    private func contextSummaryButton(
        artifactCount: Int,
        consultationCount: Int,
        hasScratchpad: Bool
    ) -> some View {
        Button {
            withAnimation(reduceMotion ? nil : Animations.quick) {
                showDetails.toggle()
            }
        } label: {
            HStack(spacing: Spacing.xxs) {
                DisclosureChevron(isExpanded: showDetails)
                Text(contextSummaryLabel(
                    artifactCount: artifactCount,
                    consultationCount: consultationCount,
                    hasScratchpad: hasScratchpad
                ))
                .font(Typography.term2xs)
                .monospacedDigit()
                .lineLimit(1)
                .foregroundStyle(Colors.textSecondary)
            }
            .padding(.horizontal, Spacing.xs)
            .padding(.vertical, 1)
            .background(Colors.surfaceCard)
            .overlay(
                Rectangle()
                    .strokeBorder(Colors.borderSubtle.opacity(0.55), lineWidth: Spacing.hairline)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize(horizontal: true, vertical: false)
        .help(showDetails ? "Collapse role context" : "Expand role artifacts, consultations, and scratchpad")
    }

    private func actionButtons(canCorrect: Bool, canRestart: Bool) -> some View {
        HStack(spacing: Spacing.small) {
            if !isReadOnly, onCorrect != nil, canCorrect {
                Button {
                    isShowingCorrectSheet = true
                } label: {
                    Image(systemName: "arrow.uturn.backward")
                        .font(Typography.termXs)
                        .foregroundStyle(Colors.textSecondary)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Correct role")
                .accessibilityLabel("Correct role")
            }

            if !isReadOnly, onRestart != nil, canRestart {
                Button {
                    isShowingRestartSheet = true
                } label: {
                    Image(systemName: "arrow.counterclockwise")
                        .font(Typography.termXs)
                        .foregroundStyle(Colors.textSecondary)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Restart role")
                .accessibilityLabel("Restart role")
            }

            Button {
                withAnimation(reduceMotion ? nil : Animations.quick) {
                    onDeselect()
                }
            } label: {
                Image(systemName: "xmark")
                    .font(Typography.termXs)
                    .foregroundStyle(Colors.textSecondary)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Deselect role (Escape)")
            .accessibilityLabel("Deselect role")
        }
    }

    private func contextSummaryLabel(
        artifactCount: Int,
        consultationCount: Int,
        hasScratchpad: Bool
    ) -> String {
        var parts: [String] = []
        if artifactCount > 0 { parts.append("\(artifactCount) art") }
        if consultationCount > 0 { parts.append("\(consultationCount) ask") }
        if hasScratchpad { parts.append("notes") }
        return parts.joined(separator: " · ")
    }
}

// MARK: - Previews

#Preview("Pipeline + Banner") {
    @Previewable @State var selectedRoleID: String? = Team.default.roles[1].id
    let team = Team.default
    VStack(spacing: 0) {
        RolePipelineStrip(
            roleDefinitions: team.roles,
            roleStatuses: [
                team.roles[1].id: .done,
                team.roles[2].id: .working,
            ],
            selectedRoleID: $selectedRoleID
        )
        if let selectedRoleID {
            RoleContextBanner(
                roleID: selectedRoleID,
                run: Run(id: 0, roleStatuses: [team.roles[1].id: .working]),
                roleDefinitions: team.roles,
                onDeselect: {},
                isReadOnly: false
            )
        }
    }
    .frame(width: 560)
    .background(Colors.surfacePrimary)
    .fontDesign(.monospaced)
}
