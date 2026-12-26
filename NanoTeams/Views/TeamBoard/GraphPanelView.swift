import SwiftUI

// MARK: - Graph Panel View

/// Right-rail graph panel containing the live team DAG and delegated child layers.
struct GraphPanelView: View {
    let task: NTMSTask
    let workFolder: WorkFolderProjection?
    let roleStatuses: [String: RoleExecutionStatus]
    let roleDefinitions: [TeamRoleDefinition]
    let producedArtifacts: Set<String>
    @Binding var selectedRoleID: String?
    var onRestartRole: ((String) -> Void)? = nil
    var onFinishRole: ((String) -> Void)? = nil
    var onCorrectRole: ((String) -> Void)? = nil
    var onRetryGeneration: (() -> Void)? = nil
    var isChatMode: Bool = false
    var isPaused: Bool = false
    var isEngineRunning: Bool = true
    var meetingParticipants: Set<String> = []
    var queuedRoles: Set<String> = []
    var isTaskInReview: Bool = false

    @Environment(NTMSOrchestrator.self) private var store
    @Environment(OrchestratorEngineState.self) private var engineState

    @State private var hasHydrated = false

    private var activeTeam: Team? {
        if let generated = task.generatedTeam {
            return generated
        }
        if let preferredTeamID = task.preferredTeamID,
           let team = workFolder?.teams.first(where: { $0.id == preferredTeamID }) {
            return team
        }
        return workFolder?.activeTeam
    }

    private var isGenerationPending: Bool {
        guard task.generatedTeam == nil else { return false }
        guard let preferredID = task.preferredTeamID,
              let template = workFolder?.teams.first(where: { $0.id == preferredID })
        else { return false }
        return template.isGeneratedPlaceholder
    }

    private var generationToolCall: StepToolCall? {
        guard let run = task.runs.last else { return nil }
        for step in run.steps.reversed() {
            if let call = step.toolCalls.last(where: { $0.name == ToolNames.createTeam }) {
                return call
            }
        }
        return nil
    }

    private var generationStep: StepExecution? {
        task.runs.last?.steps.last {
            $0.isTeamGenerationStep
        }
    }

    private var generationFailed: Bool {
        guard isGenerationPending else { return false }
        return GeneratedTeamPanelState.failed(
            isPending: isGenerationPending,
            toolCallIsError: generationToolCall?.isError == true,
            stepStatus: generationStep?.status,
            hasRun: task.runs.last != nil,
            isGenerationInFlight: store.isGeneratingTeam(taskID: task.id)
        )
    }

    private var isGeneratingTeam: Bool {
        isGenerationPending && !generationFailed
    }

    private var generationErrorMessage: String? {
        guard generationFailed else { return nil }
        return GeneratedTeamPanelState.failureMessage(
            recorded: generationToolCall?.errorMessage,
            stepStatus: generationStep?.status
        )
    }

    private var activeTeamMembers: Set<String> {
        Set(activeTeam?.roles.map(\.id) ?? Team.default.roles.map(\.id))
    }

    private var nodePositions: [TeamNodePosition] {
        activeTeam?.graphLayout.nodePositions ?? TeamGraphLayout.default.nodePositions
    }

    // MARK: - Delegation layers

    private struct DelegationLayer: Identifiable {
        let id: Int                        // child task ID
        let parentRoleName: String
        let childTeam: Team
        let childStatuses: [String: RoleExecutionStatus]
        let producedArtifacts: Set<String>
        let isPaused: Bool
    }

    private func resolveDelegationLayers() -> [DelegationLayer] {
        var layers: [DelegationLayer] = []
        var currentTask: NTMSTask? = task
        var safety = 0
        while let parent = currentTask, safety < DelegationConstants.maxDelegationDepth {
            guard let parentRun = parent.runs.last else { break }
            let delegatingStep = parentRun.steps.first { $0.activeDelegationChildID != nil }
            guard let step = delegatingStep,
                  let childID = step.activeDelegationChildID
            else { break }
            guard let childTask = store.loadedTask(childID),
                  let childRun = childTask.runs.last
            else { break }

            let parentTeam = store.resolvedTeam(for: parent)
            let parentRoleName = parentTeam.roles.roleName(for: step.id)
            let childTeam = store.resolvedTeam(for: childTask)

            layers.append(DelegationLayer(
                id: childID,
                parentRoleName: parentRoleName,
                childTeam: childTeam,
                childStatuses: childRun.roleStatuses,
                producedArtifacts: Set(childRun.producedArtifactsByName().keys),
                isPaused: engineState.taskEngineStates[childID] == .paused
            ))

            currentTask = childTask
            safety += 1
        }
        return layers
    }

    var body: some View {
        let layers = resolveDelegationLayers()
        ZStack {
            if hasHydrated {
                if layers.isEmpty {
                    singleLayerGraph
                } else {
                    stackedLayersGraph(layers: layers)
                }
            } else {
                Color.clear
            }

            if isGeneratingTeam {
                VStack(spacing: Spacing.medium) {
                    NTMSLoader(.large)
                    Text("Generating team…")
                        .font(Typography.termSm.weight(.semibold))
                        .foregroundStyle(Colors.textSecondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Colors.surfaceOverlayStrong)
            } else if generationFailed {
                generationFailureOverlay
            }
        }
        .background {
            Colors.surfacePrimary
            DotGridBackground()
        }
        .task {
            hasHydrated = true
        }
    }

    private var singleLayerGraph: some View {
        TeamGraphView(
            roleStatuses: roleStatuses,
            roleDefinitions: roleDefinitions,
            nodePositions: nodePositions,
            teamMembers: activeTeamMembers,
            selectedRoleID: $selectedRoleID,
            producedArtifacts: producedArtifacts,
            team: activeTeam,
            onRestartRole: onRestartRole,
            onFinishRole: onFinishRole,
            onCorrectRole: onCorrectRole,
            isChatMode: isChatMode,
            isPaused: isPaused,
            isEngineRunning: isEngineRunning,
            meetingParticipants: meetingParticipants,
            queuedRoles: queuedRoles,
            isTaskInReview: isTaskInReview
        )
        .clipped()
    }

    private func stackedLayersGraph(layers: [DelegationLayer]) -> some View {
        VStack(spacing: 0) {
            singleLayerGraph
                .frame(maxHeight: .infinity)

            ForEach(layers) { layer in
                delegationBandView(for: layer)
                TeamGraphView(
                    roleStatuses: layer.childStatuses,
                    roleDefinitions: layer.childTeam.roles,
                    nodePositions: layer.childTeam.graphLayout.nodePositions,
                    teamMembers: Set(layer.childTeam.roles.map(\.id)),
                    selectedRoleID: .constant(nil),
                    producedArtifacts: layer.producedArtifacts,
                    team: layer.childTeam,
                    isChatMode: layer.childTeam.isChatMode,
                    isPaused: layer.isPaused,
                    isEngineRunning: !layer.isPaused,
                    meetingParticipants: engineState.activeMeetingParticipants[layer.id] ?? [],
                    queuedRoles: engineState.queuedRoleIDs[layer.id] ?? [],
                    isTaskInReview: false,
                    teamLabelSuffix: nil
                )
                .frame(maxHeight: .infinity)
                .clipped()
            }
        }
    }

    private func delegationBandView(for layer: DelegationLayer) -> some View {
        HStack(spacing: Spacing.xs) {
            Image(systemName: "arrow.turn.down.right")
                .font(Typography.termXs)
                .foregroundStyle(Colors.purple)
                .accessibilityHidden(true)
            Text("Delegated to \(layer.childTeam.name)")
                .font(Typography.termXs.weight(.semibold))
                .foregroundStyle(Colors.textPrimary)
            Text(verbatim: "by \(layer.parentRoleName)")
                .font(Typography.termXs)
                .foregroundStyle(Colors.textSecondary)
            Spacer()
            statusPill(for: layer)
        }
        .padding(.horizontal, Spacing.small)
        .padding(.vertical, Spacing.xs)
        .background(Colors.purpleTint)
        .overlay(alignment: .top) {
            Rectangle().fill(Colors.borderSubtle.opacity(0.55)).frame(height: Spacing.hairline)
        }
        .overlay(alignment: .bottom) {
            Rectangle().fill(Colors.borderSubtle.opacity(0.55)).frame(height: Spacing.hairline)
        }
    }

    @ViewBuilder
    private func statusPill(for layer: DelegationLayer) -> some View {
        let (label, foreground, background, glyph) = pillContent(for: layer)
        HStack(spacing: Spacing.xxs) {
            StatusGlyph(
                glyph: glyph,
                color: foreground,
                animatesWork: engineState.taskEngineStates[layer.id] == .running,
                font: Typography.term2xs
            )
            Text(label.uppercased())
                .font(Typography.term2xs.weight(.medium))
                .lineLimit(1)
                .tracking(Typography.labelTracking)
                .foregroundStyle(foreground)
        }
        .padding(.horizontal, Spacing.xs)
        .padding(.vertical, 2)
        .background(background)
        .overlay(
            Rectangle()
                .strokeBorder(Colors.borderSubtle.opacity(0.55), lineWidth: Spacing.hairline)
        )
    }

    private func pillContent(for layer: DelegationLayer) -> (String, Color, Color, String) {
        let d = TeamEngineState.display(for: engineState.taskEngineStates[layer.id])
        return (d.label, d.color, d.tint, d.glyph)
    }

    private var generationFailureOverlay: some View {
        VStack(spacing: Spacing.medium) {
            Image(systemName: "exclamationmark.triangle")
                .font(Typography.term3xl)
                .foregroundStyle(Colors.error)
            Text(GeneratedTeamPanelState.failureTitle(stepStatus: generationStep?.status))
                .font(Typography.termSm.weight(.semibold))
                .foregroundStyle(Colors.textPrimary)
            if let message = generationErrorMessage {
                Text(message)
                    .font(Typography.termXs)
                    .foregroundStyle(Colors.textSecondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, Spacing.medium)
            }
            if let onRetryGeneration {
                Button("Retry", action: onRetryGeneration)
                    .buttonStyle(.terminalPrimary)
                    .padding(.top, Spacing.xs)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Colors.surfaceOverlayStrong)
    }
}

// MARK: - Role Inspector Panel

/// Right-rail role inspector view (`[i] Inspector` mode).
/// Displays role icon, execution state, context fill, produced artifacts, consultations,
/// scratchpad, and role control actions in crisp Phosphor Tiling sections.
struct RoleInspectorPanel: View {
    let taskID: Int
    let run: Run?
    let roleDefinitions: [TeamRoleDefinition]
    @Binding var selectedRoleID: String?
    var isPaused: Bool = false
    var meetingParticipants: Set<String> = []
    var queuedRoles: Set<String> = []
    let isReadOnly: Bool
    var onRestartRole: ((String) -> Void)? = nil
    var onCorrectRole: ((String) -> Void)? = nil

    @Environment(ContextFillProjection.self) private var contextFill

    private var inspectedRoleDef: TeamRoleDefinition? {
        if let selectedRoleID, let explicit = roleDefinitions.first(where: { $0.id == selectedRoleID }) {
            return explicit
        }
        let nonSup = roleDefinitions.filter { !$0.isSupervisor }
        if let working = nonSup.first(where: { run?.roleStatuses[$0.id] == .working }) {
            return working
        }
        return nonSup.first ?? roleDefinitions.first
    }

    var body: some View {
        if let roleDef = inspectedRoleDef {
            let status = RoleContextBanner.resolveStatus(
                roleID: roleDef.id, run: run, roleDefinitions: roleDefinitions, roleDef: roleDef)
            let step = RoleContextBanner.resolveStep(
                roleID: roleDef.id, run: run, roleDef: roleDef)
            let inMeeting = meetingParticipants.contains(roleDef.id)
            let isQueued = queuedRoles.contains(roleDef.id)
            let statusColor = isQueued
                ? Colors.neutral
                : status.displayColor(isInMeeting: inMeeting, isPaused: isPaused)
            let statusLabel = isQueued
                ? "Queued"
                : status.displayName(isInMeeting: inMeeting, isPaused: isPaused)
            let fillState = ContextFillPresentation.state(
                fill: contextFill.fill(stepID: roleDef.id, taskID: taskID),
                isCompacting: contextFill.isCompacting(stepID: roleDef.id, taskID: taskID))
            let artifacts = step?.artifacts ?? []
            let consultations = step?.consultations ?? []
            let scratchpad = step?.scratchpad ?? ""
            let canCorrect = isPaused && step?.status == .paused

            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    // Role picker strip when inspecting a multi-role team
                    if roleDefinitions.count(where: { !$0.isSupervisor }) > 1 {
                        inspectorRoleSelector(currentID: roleDef.id)
                        TerminalDivider()
                    }

                    // Role Status section
                    VStack(alignment: .leading, spacing: Spacing.xs) {
                        inspectorHeader("ROLE STATUS")
                        HStack(spacing: Spacing.small) {
                            Image(systemName: roleDef.icon)
                                .font(Typography.termBase.weight(.semibold))
                                .foregroundStyle(roleDef.resolvedTintColor)
                            Text(roleDef.name)
                                .font(Typography.termBase.weight(.semibold))
                                .foregroundStyle(Colors.textPrimary)
                                .lineLimit(1)
                            Spacer()
                            StatusGlyph(
                                glyph: isQueued ? TerminalGlyph.queued : status.glyph(isInMeeting: inMeeting, isPaused: isPaused),
                                color: statusColor,
                                animatesWork: !isPaused && !inMeeting && !isQueued && status == .working,
                                font: Typography.termXs
                            )
                            Text(statusLabel.uppercased())
                                .font(Typography.term2xs.weight(.medium))
                                .tracking(Typography.labelTracking)
                                .lineLimit(1)
                                .foregroundStyle(statusColor)
                        }

                        if !roleDef.isSupervisor {
                            HStack(spacing: Spacing.xs) {
                                Text("type:")
                                    .font(Typography.termXs)
                                    .foregroundStyle(Colors.textSecondary)
                                Text(roleDef.completionTypeDisplayLabel)
                                    .font(Typography.termXs.weight(.medium))
                                    .foregroundStyle(roleDef.completionTypeDisplayColor)
                            }
                        }

                        HStack(spacing: Spacing.small) {
                            Text("ctx:")
                                .font(Typography.termXs)
                                .foregroundStyle(Colors.textSecondary)
                            TerminalProgressBar(
                                value: ContextFillPresentation.barValue(fillState),
                                cells: 12,
                                showsValue: true,
                                tint: contextTint(for: fillState),
                                font: Typography.termXs,
                                trackTint: Colors.textTertiary
                            )
                            .monospacedDigit()
                        }
                        .help(ContextFillPresentation.tooltip(fillState))
                    }
                    .padding(Spacing.small)

                    TerminalDivider()

                    // Artifacts section
                    VStack(alignment: .leading, spacing: Spacing.xs) {
                        inspectorHeader("ARTIFACTS (\(artifacts.count))")
                        if artifacts.isEmpty {
                            Text("none produced yet")
                                .font(Typography.termXs)
                                .foregroundStyle(Colors.textSecondary)
                        } else {
                            ForEach(artifacts, id: \.id) { artifact in
                                HStack(spacing: Spacing.xs) {
                                    StatusGlyph(glyph: TerminalGlyph.done, color: Colors.success, font: Typography.termXs)
                                    Image(systemName: artifact.icon)
                                        .font(Typography.termXs)
                                        .foregroundStyle(Colors.artifact)
                                    Text(artifact.name)
                                        .font(Typography.termXs)
                                        .foregroundStyle(Colors.textPrimary)
                                        .lineLimit(1)
                                    Spacer()
                                    Text(artifact.mimeType)
                                        .font(Typography.term2xs)
                                        .lineLimit(1)
                                        .foregroundStyle(Colors.textSecondary)
                                }
                            }
                        }
                    }
                    .padding(Spacing.small)

                    TerminalDivider()

                    // Consultations section
                    if !consultations.isEmpty {
                        VStack(alignment: .leading, spacing: Spacing.xs) {
                            inspectorHeader("CONSULTATIONS (\(consultations.count))")
                            ForEach(consultations) { c in
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: Spacing.xs) {
                                        StatusGlyph(
                                            glyph: RoleConsultationsPanel.statusGlyph(for: c.status),
                                            color: RoleConsultationsPanel.iconTint(for: c.status),
                                            font: Typography.termXs
                                        )
                                        Text(c.consultedRole.displayName)
                                            .font(Typography.termXs.weight(.medium))
                                            .foregroundStyle(Colors.textPrimary)
                                    }
                                    Text(c.question)
                                        .font(Typography.termXs)
                                        .foregroundStyle(Colors.textSecondary)
                                        .lineLimit(2)
                                }
                            }
                        }
                        .padding(Spacing.small)

                        TerminalDivider()
                    }

                    // Scratchpad section
                    VStack(alignment: .leading, spacing: Spacing.xs) {
                        inspectorHeader("SCRATCHPAD")
                        if scratchpad.isEmpty {
                            Text("empty")
                                .font(Typography.termXs)
                                .foregroundStyle(Colors.textSecondary)
                        } else {
                            Text(scratchpad)
                                .font(Typography.termXs)
                                .foregroundStyle(Colors.textSecondary)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(Spacing.small)

                    TerminalDivider()

                    // Actions section
                    VStack(alignment: .leading, spacing: Spacing.xs) {
                        inspectorHeader("ACTIONS")
                        TerminalFlowLayout(spacing: Spacing.xs, lineSpacing: Spacing.xs) {
                            if selectedRoleID != nil {
                                Button("Clear Filter") {
                                    selectedRoleID = nil
                                }
                                .buttonStyle(TerminalButtonStyle(variant: .secondary, size: .compact))
                                .fixedSize(horizontal: true, vertical: false)
                            } else {
                                Button("Filter Feed") {
                                    selectedRoleID = roleDef.id
                                }
                                .buttonStyle(TerminalButtonStyle(variant: .secondary, size: .compact))
                                .fixedSize(horizontal: true, vertical: false)
                            }

                            if !isReadOnly, let onCorrectRole, canCorrect {
                                Button("Correct…") {
                                    onCorrectRole(roleDef.id)
                                }
                                .buttonStyle(TerminalButtonStyle(variant: .secondary, size: .compact))
                                .fixedSize(horizontal: true, vertical: false)
                            }

                            if !isReadOnly, let onRestartRole, status.canRestart {
                                Button("Restart") {
                                    onRestartRole(roleDef.id)
                                }
                                .buttonStyle(TerminalButtonStyle(variant: .danger, size: .compact))
                                .fixedSize(horizontal: true, vertical: false)
                            }
                        }
                    }
                    .padding(Spacing.small)
                }
            }
            .background(Colors.surfacePrimary)
        } else {
            NTMSEmptyState(
                title: "No Role Selected",
                message: "Select a role from the pipeline or graph to inspect its state.",
                systemImage: "person.crop.rectangle"
            )
            .background(Colors.surfacePrimary)
        }
    }

    private func inspectorRoleSelector(currentID: String) -> some View {
        ScrollView(.horizontal) {
            HStack(spacing: Spacing.xs) {
                ForEach(roleDefinitions.filter { !$0.isSupervisor }) { def in
                    let active = def.id == currentID
                    Button {
                        selectedRoleID = def.id
                    } label: {
                        HStack(spacing: Spacing.xxs) {
                            Image(systemName: def.icon)
                                .font(Typography.term2xs)
                                .foregroundStyle(def.resolvedTintColor)
                            Text(def.name)
                                .font(Typography.term2xs.weight(active ? .semibold : .medium))
                                .lineLimit(1)
                                .foregroundStyle(active ? Colors.textPrimary : Colors.textSecondary)
                        }
                        .padding(.horizontal, Spacing.xsPlus)
                        .padding(.vertical, 2)
                        .background(active ? Colors.accentTint : Colors.surfaceCard)
                        .overlay(
                            Rectangle()
                                .strokeBorder(active ? Colors.accent : Colors.borderSubtle.opacity(0.55), lineWidth: Spacing.hairline)
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(active ? [.isSelected] : [])
                }
            }
            .padding(.horizontal, Spacing.small)
            .padding(.vertical, Spacing.xs)
        }
        .scrollIndicators(.never)
        .background(Colors.surfaceBackground)
    }

    private func inspectorHeader(_ title: String) -> some View {
        Text(title)
            .font(Typography.term2xs.weight(.medium))
            .tracking(Typography.labelTracking)
            .lineLimit(1)
            .foregroundStyle(Colors.textSecondary)
            .monospacedDigit()
    }

    private func contextTint(for state: ContextFillPresentation.State) -> Color {
        switch state {
        case .compacting: return Colors.textSecondary
        case .unmeasured: return Colors.textTertiary
        case .measured(let fill):
            switch ContextFillPresentation.tier(fill) {
            case .unknown: return Colors.textTertiary
            case .comfortable: return Colors.accent
            case .approaching: return Colors.gold
            case .atBudget: return Colors.error
            }
        }
    }
}

// MARK: - Previews

#Preview("Graph Panel — Idle") {
    @Previewable @State var store = PreviewStore.make()
    @Previewable @State var selectedRoleID: String? = nil
    let team = Team.default
    let wf = WorkFolderProjection(
        state: WorkFolderState(name: "Preview", activeTeamID: team.id),
        settings: .defaults,
        teams: [team]
    )
    GraphPanelView(
        task: NTMSTask(id: 0, title: "Implement sorting", supervisorTask: "Create sorting algorithms"),
        workFolder: wf,
        roleStatuses: [:],
        roleDefinitions: team.roles,
        producedArtifacts: [],
        selectedRoleID: $selectedRoleID
    )
    .environment(store)
    .environment(store.contextFill)
    .environment(store.engineState)
    .frame(width: 500, height: 400)
}

#Preview("Graph Panel — In Progress") {
    @Previewable @State var store = PreviewStore.make()
    @Previewable @State var selectedRoleID: String? = nil
    let team = Team.default
    let wf = WorkFolderProjection(
        state: WorkFolderState(name: "Preview", activeTeamID: team.id),
        settings: .defaults,
        teams: [team]
    )
    GraphPanelView(
        task: NTMSTask(id: 0, title: "Build notification system", supervisorTask: "Real-time alerts"),
        workFolder: wf,
        roleStatuses: [
            team.roles[0].id: .done,
            team.roles[1].id: .done,
            team.roles[2].id: .working,
            team.roles[3].id: .working,
        ],
        roleDefinitions: team.roles,
        producedArtifacts: ["Supervisor Task", "Product Requirements"],
        selectedRoleID: $selectedRoleID,
        isEngineRunning: true
    )
    .environment(store)
    .environment(store.contextFill)
    .environment(store.engineState)
    .frame(width: 500, height: 400)
}

#Preview("Role Inspector — Working & Artifacts") {
    @Previewable @State var store = PreviewStore.make()
    @Previewable @State var selectedRoleID: String? = nil
    let team = Team.default
    let roleDef = team.roles.first(where: {
        !$0.isSupervisor && $0.name.localizedCaseInsensitiveContains("engineer")
    }) ?? team.roles.first(where: { !$0.isSupervisor }) ?? team.roles[0]
    let previewDate = Calendar.current.date(
        from: DateComponents(year: 2026, month: 12, day: 7, hour: 22, minute: 30)
    ) ?? Date()
    let step = StepExecution(
        id: roleDef.id,
        role: .softwareEngineer,
        title: roleDef.name,
        status: .running,
        createdAt: previewDate,
        updatedAt: previewDate,
        artifacts: [
            Artifact(
                name: "Approval Card Spec",
                icon: "doc.text",
                mimeType: "text/markdown",
                description: "Header hierarchy and scroll bounds for all four gates.",
                createdAt: previewDate,
                updatedAt: previewDate,
                relativePath: "artifacts/approval_card_spec.md"
            ),
            Artifact(
                name: "Contrast Audit",
                icon: "doc.plaintext",
                mimeType: "application/json",
                description: "Token ratios across dark and light surfaces.",
                createdAt: previewDate,
                updatedAt: previewDate,
                relativePath: "artifacts/contrast_audit.json"
            ),
        ],
        scratchpad: "Verified MCP and macOS headers match BashApprovalCard.\nRemaining: confirm narrow preview wrapping.",
        consultations: [
            TeammateConsultation(
                createdAt: previewDate,
                requestingRole: .softwareEngineer,
                consultedRole: .techLead,
                question: "Should BashApprovalCard cap its scrollable command box at 140pt?",
                response: "Yes — keeps short commands compact and long pipelines fully auditable.",
                status: .completed,
                responseTimeMs: 420
            ),
        ]
    )
    let run = Run(
        id: 0,
        createdAt: previewDate,
        updatedAt: previewDate,
        steps: [step],
        roleStatuses: [roleDef.id: .working],
        teamID: team.id
    )
    RoleInspectorPanel(
        taskID: 1,
        run: run,
        roleDefinitions: team.roles,
        selectedRoleID: $selectedRoleID,
        isReadOnly: false,
        onRestartRole: { _ in },
        onCorrectRole: { _ in }
    )
    .environment(store)
    .environment(store.contextFill)
    .environment(store.engineState)
    .frame(width: 320, height: 560)
    .background(Colors.surfacePrimary)
    .fontDesign(.monospaced)
}
