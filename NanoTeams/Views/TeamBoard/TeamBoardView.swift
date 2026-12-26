import SwiftUI

// MARK: - Right Rail Mode

nonisolated enum TeamBoardRightRailMode: String, CaseIterable, Hashable {
    case graph
    case inspector
}

// MARK: - Team Board View

/// Main view for task execution with activity feed on the left and graph/inspector on the right.
/// Uses HSplitView with layout wrappers so content does not dictate split widths.
///
/// Split across extension files:
/// - `TeamBoardToolbar.swift` — toolbar components (run history, team selector, control buttons)
/// - `TeamBoardView+Actions.swift` — acceptance, revision, restart, review artifact lookup handlers
/// - `TeamBoardView+Previews.swift` — `#Preview` blocks + fixtures
struct TeamBoardView: View {
    let workFolder: WorkFolderProjection?

    @Environment(NTMSOrchestrator.self) var store
    @Environment(OrchestratorEngineState.self) var engineState
    @Environment(\.accessibilityReduceMotion) var reduceMotion

    /// Reactive task from store - ensures UI updates when task changes
    var task: NTMSTask? {
        store.activeTask
    }
    // Note: selectedRoleID, isShowingFinalReviewSheet, isGraphPanelVisible, boardWidth accessed from TeamBoardToolbar/TeamBoardView+Actions extensions
    @AppStorage(UserDefaultsKeys.graphPanelVisible) var isGraphPanelVisible: Bool = true
    @State var boardWidth: CGFloat? = nil
    @State private var rightRailMode: TeamBoardRightRailMode = .graph
    @State var selectedRoleID: String?
    @State private var resizeMonitor = WindowResizeMonitor()
    @State private var restartRoleID: String?
    @State private var isShowingRestartSheet: Bool = false
    @State var isShowingFinalReviewSheet: Bool = false
    @State private var restartComment: String = ""
    @State private var correctRoleID: String?
    @State private var isShowingCorrectSheet: Bool = false
    @State private var correctComment: String = ""
    // Accessed from TeamBoardToolbar's `automationButton` / `moreActionsMenu` (extension, separate file) — keep internal.
    @State var isShowingAutomationSheet: Bool = false
    @State var isShowingMoreActions: Bool = false

    @State var runLogAvailability = RunLogAvailability()

    private struct RunLogProbeKey: Equatable {
        var taskID: Int?
        var runID: Int?
        var engineState: TeamEngineState?
    }

    nonisolated struct BoardContext {
        let run: Run?
        let team: Team
        let isHistorical: Bool
        let roleStatuses: [String: RoleExecutionStatus]
        let producedArtifacts: Set<String>
        let reviewArtifacts: [String]
        let isFinalReviewStage: Bool
    }

    /// Pure predicate behind `BoardContext.isHistorical`.
    nonisolated static func isHistoricalRun(displayedRunID: Int?, activeRunID: Int?) -> Bool {
        guard let displayedRunID, let activeRunID else { return false }
        return displayedRunID != activeRunID
    }

    /// True when this board is showing the hidden Autovisor manager task.
    /// Drives the Autovisor-only "Run now" toolbar button and hides "New Run".
    var isAutovisorBoard: Bool {
        Self.isAutovisorBoard(taskID: task?.id, autovisorTaskID: store.autovisorTaskID)
    }

    /// Pure predicate behind `isAutovisorBoard` — `WorkFolderState.autovisorTaskID`
    /// is the single source of truth for "which task is the manager".
    nonisolated static func isAutovisorBoard(taskID: Int?, autovisorTaskID: Int?) -> Bool {
        guard let taskID, let autovisorTaskID else { return false }
        return taskID == autovisorTaskID
    }

    /// Whether the task is ready for final acceptance (all roles individually accepted).
    nonisolated static func isFinalReviewStage(task: NTMSTask?, isHistoricalRun: Bool) -> Bool {
        guard let task, !isHistoricalRun else { return false }
        return task.isReadyForFinalAcceptance
    }

    /// Whether the right rail (`HSplitView` + Graph/Inspector) can mount right now without
    /// forcing `NSSplitView` overflow. Suppresses the rail while the board is narrower than
    /// `WindowLayout.teamBoardSplitMinWidth` (e.g. a 440pt window with the 200pt sidebar open)
    /// without mutating `@AppStorage`, so widening or collapsing the sidebar restores it.
    nonisolated static func shouldRenderRightRail(
        isGraphPanelVisible: Bool,
        availableWidth: CGFloat?
    ) -> Bool {
        guard isGraphPanelVisible, let availableWidth, availableWidth.isFinite else { return false }
        return availableWidth >= WindowLayout.teamBoardSplitMinWidth
    }

    /// Outcome of tapping the top-bar right-panel toggle button.
    nonisolated struct RightPanelToggleResult: Equatable {
        let nextGraphPanelVisible: Bool
        let shouldCollapseSidebar: Bool
    }

    /// Hides the right rail when it is currently rendered; otherwise enables it — and when the
    /// board is too narrow for both panes, also requests collapsing the sidebar so a 440pt
    /// window immediately shows Chat + Graph side by side.
    nonisolated static func toggleRightPanel(
        isGraphPanelVisible: Bool,
        availableWidth: CGFloat?
    ) -> RightPanelToggleResult {
        if shouldRenderRightRail(
            isGraphPanelVisible: isGraphPanelVisible,
            availableWidth: availableWidth
        ) {
            return RightPanelToggleResult(
                nextGraphPanelVisible: false,
                shouldCollapseSidebar: false
            )
        }
        let needsSidebarCollapse: Bool
        if let availableWidth, availableWidth.isFinite {
            needsSidebarCollapse = availableWidth < WindowLayout.teamBoardSplitMinWidth
        } else {
            needsSidebarCollapse = false
        }
        return RightPanelToggleResult(
            nextGraphPanelVisible: true,
            shouldCollapseSidebar: needsSidebarCollapse
        )
    }

    var body: some View {
        if let task = task {
            content(for: task)
        } else {
            NTMSEmptyState(
                title: "No Active Task",
                message: "Select a task from the sidebar to view the team board.",
                systemImage: "hammer.circle"
            )
            .background(NTMSBackground())
        }
    }

    @ViewBuilder
    private func content(for task: NTMSTask) -> some View {
        // ONE `selectedRunSnapshot`, ONE `resolvedTeam(for:)`, ONE produced-artifact
        // recomputation per body pass — see `BoardContext`.
        let run = store.selectedRunSnapshot
        let team = store.resolvedTeam(for: task)
        let isHistorical = Self.isHistoricalRun(displayedRunID: run?.id,
                                                activeRunID: task.runs.last?.id)
        let context = BoardContext(
            run: run,
            team: team,
            isHistorical: isHistorical,
            roleStatuses: run?.roleStatuses ?? [:],
            producedArtifacts: run.map {
                TaskEngineStoreAdapter.computeProducedArtifactNames(task: task, run: $0)
            } ?? [],
            reviewArtifacts: team.supervisorRequiredArtifacts,
            isFinalReviewStage: Self.isFinalReviewStage(task: task, isHistoricalRun: isHistorical)
        )
        let probeKey = RunLogProbeKey(taskID: task.id,
                                      runID: run?.id,
                                      engineState: store.taskEngineStates[task.id])
        let isRightRailRendered = Self.shouldRenderRightRail(
            isGraphPanelVisible: isGraphPanelVisible,
            availableWidth: boardWidth
        )

        VStack(spacing: 0) {
            TeamBoardTopBar(
                taskTitle: task.title,
                teamName: context.team.name,
                engineState: engineState.taskEngineStates[task.id],
                isHistoricalRun: context.isHistorical,
                isChatMode: context.team.isChatMode,
                isInitializingRun: engineState.isInitializingRun(task.id),
                onPause: { Task { await store.pauseRun(taskID: task.id) } },
                onResume: { Task { await store.resumeRun(taskID: task.id) } },
                onStart: { Task { await store.startRun(taskID: task.id) } }
            ) {
                autovisorRunNowButton(context: context)
                acceptTaskButton(context: context)
                automationButton(context: context)
                moreActionsMenu(context: context)
                rightPanelToggleButton(isRendered: isRightRailRendered)
            }

            historicalRunBanner(isHistorical: context.isHistorical)

            Group {
                if isRightRailRendered {
                    HSplitView {
                        chatPanel(for: task, context: context, isRightRailRendered: true)
                            .frame(minWidth: WindowLayout.teamBoardActivityMinWidth)
                        rightRailPanel(for: task, context: context)
                            .frame(minWidth: WindowLayout.teamBoardGraphMinWidth)
                    }
                } else {
                    chatPanel(for: task, context: context, isRightRailRendered: false)
                        .frame(minWidth: WindowLayout.teamBoardActivityMinWidth)
                }
            }
            .frame(maxHeight: .infinity)
            .background(WindowResizeMonitorAccessor(monitor: resizeMonitor))
            .environment(\.windowResizeMonitor, resizeMonitor)
            .background(NTMSBackground())
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { newWidth in
            guard newWidth.isFinite, newWidth > 0 else { return }
            if abs((boardWidth ?? 0) - newWidth) > 0.5 {
                boardWidth = newWidth
            }
        }
        .navigationTitle("")
        .onAppear {
            if let roleID = store.pendingRoleSelection {
                selectedRoleID = roleID
                store.pendingRoleSelection = nil
            }
        }
        .task(id: probeKey) {
            guard let taskID = probeKey.taskID, let runID = probeKey.runID else {
                runLogAvailability = RunLogAvailability()
                return
            }
            runLogAvailability = store.runLogAvailability(taskID: taskID, runID: runID)
        }
        .onChange(of: context.roleStatuses) { _, newStatuses in
            autoSelectAttentionRole(statuses: newStatuses)
        }
        .sheet(isPresented: $isShowingRestartSheet) {
            let roleName = restartRoleID.flatMap { rid in
                context.team.roles.first(where: { $0.id == rid })?.name
            } ?? "Role"
            RestartRoleSheet(
                roleName: roleName,
                comment: $restartComment,
                isPresented: $isShowingRestartSheet
            ) {
                if let roleID = restartRoleID {
                    handleRestartRole(roleID: roleID, comment: restartComment)
                }
            }
        }
        .sheet(isPresented: $isShowingCorrectSheet) {
            let roleName = correctRoleID.flatMap { rid in
                context.team.roles.first(where: { $0.id == rid })?.name
            } ?? "Role"
            CorrectRoleSheet(
                roleName: roleName,
                comment: $correctComment,
                isPresented: $isShowingCorrectSheet
            ) {
                if let roleID = correctRoleID {
                    handleCorrectRole(roleID: roleID, comment: correctComment)
                }
            }
        }
        .sheet(isPresented: $isShowingFinalReviewSheet) {
            SupervisorFinalReviewView(
                task: task,
                run: context.run,
                roleDefinitions: context.team.roles,
                requiredArtifactNames: context.reviewArtifacts,
                workFolderURL: store.workFolderURL,
                onAcceptTask: {
                    await store.closeTask(taskID: task.id)
                },
                onClose: {
                    isShowingFinalReviewSheet = false
                }
            )
        }
        .sheet(isPresented: $isShowingAutomationSheet) {
            TaskAutomationSheet(
                currentRecurrence: task.recurrence,
                currentTimeoutSeconds: task.runTimeoutSeconds,
                isPresented: $isShowingAutomationSheet
            ) { recurrence, timeout in
                Task {
                    await store.setTaskRecurrence(taskID: task.id, recurrence: recurrence)
                    await store.setTaskRunTimeout(taskID: task.id, seconds: timeout)
                }
            }
        }
    }

    // MARK: - Historical Run Banner

    @ViewBuilder
    private func historicalRunBanner(isHistorical: Bool) -> some View {
        if isHistorical {
            HStack(spacing: Spacing.small) {
                Image(systemName: "clock.arrow.circlepath")
                    .font(Typography.termXs)
                    .foregroundStyle(Colors.warning)
                Text("Viewing historical run")
                    .font(Typography.termXs)
                    .foregroundStyle(Colors.textPrimary)
                    .lineLimit(1)
                Spacer()
                Button("Back to current") {
                    store.selectedRunID = nil
                }
                .buttonStyle(TerminalButtonStyle(variant: .secondary, size: .compact))
            }
            .padding(.horizontal, Spacing.small)
            .padding(.vertical, Spacing.xs)
            .background(Colors.warningTint)
            .overlay(alignment: .bottom) {
                Rectangle()
                    .fill(Colors.borderSubtle.opacity(0.55))
                    .frame(height: Spacing.hairline)
            }
        }
    }

    // MARK: - Panels

    private func rightRailPanel(for task: NTMSTask, context: BoardContext) -> some View {
        VStack(spacing: 0) {
            rightRailHeaderStrip
            Group {
                if rightRailMode == .graph {
                    graphPanel(for: task, context: context)
                } else {
                    RoleInspectorPanel(
                        taskID: task.id,
                        run: context.run,
                        roleDefinitions: context.team.roles,
                        selectedRoleID: $selectedRoleID,
                        isPaused: engineState.taskEngineStates[task.id] == .paused,
                        meetingParticipants: engineState.activeMeetingParticipants[task.id] ?? [],
                        queuedRoles: engineState.queuedRoleIDs[task.id] ?? [],
                        isReadOnly: context.isHistorical,
                        onRestartRole: context.isHistorical ? nil : { roleID in
                            restartRoleID = roleID
                            isShowingRestartSheet = true
                        },
                        onCorrectRole: context.isHistorical ? nil : { roleID in
                            correctRoleID = roleID
                            isShowingCorrectSheet = true
                        }
                    )
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Colors.surfacePrimary)
    }

    private var rightRailHeaderStrip: some View {
        TerminalSegmentedPicker(
            selection: $rightRailMode,
            options: [
                (.graph, "Graph"),
                (.inspector, "Inspector")
            ]
        )
        .padding(.horizontal, Spacing.small)
        .padding(.vertical, Spacing.xs)
        .background(Colors.surfacePrimary)
        .overlay(alignment: .bottom) {
            TerminalDivider()
        }
    }

    private func graphPanel(for task: NTMSTask, context: BoardContext) -> some View {
        let restartClosure: ((String) -> Void)? = context.isHistorical ? nil : { roleID in
            restartRoleID = roleID
            isShowingRestartSheet = true
        }
        let finishClosure: ((String) -> Void)? = context.isHistorical ? nil : { roleID in
            store.finishAdvisoryRole(taskID: task.id, roleID: roleID)
        }
        let correctClosure: ((String) -> Void)? = context.isHistorical ? nil : { roleID in
            correctRoleID = roleID
            isShowingCorrectSheet = true
        }
        let retryClosure: (() -> Void)? = context.isHistorical ? nil : {
            Task { await store.retryTeamGeneration(taskID: task.id) }
        }
        return GraphPanelView(
            task: task,
            workFolder: workFolder,
            roleStatuses: context.roleStatuses,
            roleDefinitions: context.team.roles,
            producedArtifacts: context.producedArtifacts,
            selectedRoleID: $selectedRoleID,
            onRestartRole: restartClosure,
            onFinishRole: finishClosure,
            onCorrectRole: correctClosure,
            onRetryGeneration: retryClosure,
            isChatMode: context.team.isChatMode,
            isPaused: engineState.taskEngineStates[task.id] == .paused,
            isEngineRunning: engineState.taskEngineStates[task.id] == .running,
            meetingParticipants: engineState.activeMeetingParticipants[task.id] ?? [],
            queuedRoles: engineState.queuedRoleIDs[task.id] ?? [],
            isTaskInReview: context.isFinalReviewStage
        )
    }

    private func chatPanel(
        for task: NTMSTask,
        context: BoardContext,
        isRightRailRendered: Bool
    ) -> some View {

        let restartClosure: ((String, String) -> Void)? = context.isHistorical ? nil : { roleID, comment in
            handleRestartRole(roleID: roleID, comment: comment)
        }
        let correctClosure: ((String, String) -> Void)? = context.isHistorical ? nil : { roleID, comment in
            handleCorrectRole(roleID: roleID, comment: comment)
        }
        return ActivityPanelView(
            run: context.run,
            roleDefinitions: context.team.roles,
            selectedRoleID: $selectedRoleID,
            supervisorReviewArtifacts: context.reviewArtifacts,
            producedArtifacts: context.producedArtifacts,
            isFinalReviewStage: context.isFinalReviewStage,
            isChatMode: context.team.isChatMode,
            isReadOnly: context.isHistorical,
            onReviewTask: { isShowingFinalReviewSheet = true },
            onRequestChanges: handleRevisionRequest,
            onRestartRole: restartClosure,
            onCorrectRole: correctClosure,
            isPaused: engineState.taskEngineStates[task.id] == .paused,
            meetingParticipants: engineState.activeMeetingParticipants[task.id] ?? [],
            queuedRoles: engineState.queuedRoleIDs[task.id] ?? [],
            isGraphPanelVisible: isRightRailRendered,
            rightRailMode: rightRailMode
        )
    }

    // Actions (handleRevisionRequest, handleRestartRole, handleCorrectRole,
    // autoSelectAttentionRole) live in TeamBoardView+Actions.swift.
}
