import SwiftUI

// MARK: - Watchtower View

/// Supervisor's watchtower - observe team activity, take quick actions, review stats
struct WatchtowerView: View {
    @Environment(NTMSOrchestrator.self) var store
    @Environment(OrchestratorEngineState.self) var engineState
    @Environment(StoreConfiguration.self) var config
    @Environment(AppUpdateState.self) var appUpdateState
    var taskState: TaskManagementState
    @Binding var navigationSelection: MainLayoutView.NavigationItem?
    @Binding var clearedUpToDate: Date?

    @State private var isShowingFinalReviewSheet = false
    @State private var cachedNotifications: [WatchtowerNotification] = []
    @State private var cachedRoleDefinitions: [String: TeamRoleDefinition] = [:]
    @State private var inboxContentHeight: CGFloat = 0

    /// Caps the `NEEDS YOU` scroll viewport so 4+ notifications scroll smoothly
    /// while `RECENT ACTIVITY` remains visible below.
    private static let maxInboxScrollHeight: CGFloat = 340

    var body: some View {
        let needsYouCount = WatchtowerNotification.needsYouCount(cachedNotifications)

        VStack(spacing: 0) {
            WatchtowerHeader(
                onNewTask: { QuickCaptureController.shared.showNewTask() }
            )

            if let release = appUpdateState.availableRelease {
                WatchtowerAppUpdateCard(
                    release: release,
                    onUpdate: {
                        URLOpener.open(release.htmlURL) { store.lastErrorMessage = $0 }
                    },
                    onSkip: {
                        appUpdateState.skip(release.tag)
                    }
                )
            }

            WatchtowerAutovisorCard()

            WatchtowerSetupSection()

            needsYouSection(needsYouCount: needsYouCount)

            WatchtowerTimeline(
                onTaskSelect: { taskID in openTask(taskID) },
                fillsAvailableHeight: true,
                clearedUpToDate: $clearedUpToDate
            )
        }
        .clipped()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(NTMSBackground())
        .navigationTitle("")
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        .sheet(isPresented: $isShowingFinalReviewSheet) {
            if let task = store.activeTask {
                let team = store.resolvedTeam(for: task)
                SupervisorFinalReviewView(
                    task: task,
                    run: task.runs.last,
                    roleDefinitions: team.roles,
                    requiredArtifactNames: store.resolvedTeam(for: task).supervisorRequiredArtifacts,
                    workFolderURL: store.workFolderURL,
                    onAcceptTask: {
                        let success = await store.closeTask(taskID: task.id)
                        if success { refreshNotifications() }
                        return success
                    },
                    onClose: {
                        isShowingFinalReviewSheet = false
                    }
                )
            } else {
                VStack(spacing: Spacing.small) {
                    Image(systemName: "doc.text.magnifyingglass")
                        .font(Typography.termXl)
                        .foregroundStyle(Colors.textSecondary)
                        .accessibilityHidden(true)
                    Text("No active task to review")
                        .font(Typography.termBase)
                        .foregroundStyle(Colors.textSecondary)
                    Button("Close") {
                        isShowingFinalReviewSheet = false
                    }
                    .buttonStyle(.terminalSecondary)
                    .keyboardShortcut(.cancelAction)
                }
                .padding(Spacing.medium)
                .frame(minWidth: 480, minHeight: 220)
                .background(Colors.surfacePrimary)
                .fontDesign(.monospaced)
            }
        }
        .onAppear { refreshNotifications() }
        .onChange(of: engineState.taskEngineStates) { _, _ in refreshNotifications() }
        .onChange(of: store.activeTaskID) { _, _ in refreshNotifications() }
        .onChange(of: config.dismissedNotificationKeys) { _, _ in refreshNotifications() }
        // A held bash command keeps the step `.running`, so the engine-state watcher
        // above never fires for it — observe the approval map directly so the banner
        // surfaces (and clears) as commands are held/resolved across any task.
        .onChange(of: store.bashApprovalRequests) { _, _ in refreshNotifications() }
        .onChange(of: store.mcpApprovalRequests) { _, _ in refreshNotifications() }
        .onChange(of: store.macOSApprovalRequests) { _, _ in refreshNotifications() }
        .onChange(of: store.computerUseApprovalRequests) { _, _ in refreshNotifications() }
    }

    // MARK: - Needs You Section

    @ViewBuilder
    private func needsYouSection(needsYouCount: Int) -> some View {
        if cachedNotifications.isEmpty {
            HStack(spacing: Spacing.xsPlus) {
                StatusGlyph(
                    glyph: TerminalGlyph.done,
                    color: Colors.textSecondary,
                    font: Typography.termSm
                )
                Text("All clear — no items awaiting Supervisor action")
                    .font(Typography.termSm)
                    .foregroundStyle(Colors.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, Spacing.medium)
            .frame(height: 32)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Colors.surfacePrimary)
            .overlay(alignment: .bottom) {
                TerminalDivider()
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("All clear — no items awaiting Supervisor action")
        } else {
            VStack(spacing: 0) {
                HStack(spacing: Spacing.small) {
                    Text("NEEDS YOU")
                        .font(Typography.termXs.weight(.semibold))
                        .tracking(Typography.labelTracking)
                        .foregroundStyle(Colors.textSecondary)
                        .lineLimit(1)
                        .accessibilityLabel("Needs You")
                        .accessibilityAddTraits(.isHeader)

                    Text("\(needsYouCount)")
                        .font(Typography.termXs.weight(.semibold))
                        .foregroundStyle(needsYouCount > 0 ? Colors.warning : Colors.textSecondary)
                        .monospacedDigit()
                        .lineLimit(1)

                    Spacer(minLength: 0)
                }
                .padding(.horizontal, Spacing.medium)
                .frame(height: Spacing.paneHeaderHeight)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Colors.surfacePrimary)
                .overlay(alignment: .bottom) {
                    TerminalDivider()
                }

                let resolvedInboxHeight = inboxContentHeight > 0
                    ? min(inboxContentHeight, Self.maxInboxScrollHeight)
                    : Self.maxInboxScrollHeight

                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(cachedNotifications) { notification in
                            WatchtowerNotificationBanner(
                                notification: notification.type,
                                taskTitle: notification.taskTitle,
                                isChatMode: notification.isChatMode,
                                roleDefinition: cachedRoleDefinition(for: notification),
                                onDismiss: { dismissNotification(notification) },
                                onViewDetails: { navigateToNotificationSource(notification) },
                                onAcceptRole: { roleID in
                                    let success = await store.acceptRole(taskID: notification.taskID, roleID: roleID)
                                    if success { refreshNotifications() }
                                    return success
                                },
                                onAcceptTask: { taskID in
                                    let success = await store.closeTask(taskID: taskID)
                                    if success { refreshNotifications() }
                                    return success
                                },
                                onSubmitAnswer: { stepID, answer, attachments, clips in
                                    let embedFiles = config.embedFilesInPrompt
                                    let built = AnswerTextBuilder.build(
                                        text: answer,
                                        clips: clips,
                                        attachments: attachments,
                                        embedFiles: embedFiles
                                    )
                                    if !built.failedFiles.isEmpty {
                                        store.lastErrorMessage = "Could not embed \(built.failedFiles.count) file(s) as text: \(built.failedFiles.joined(separator: ", ")). They may be binary files."
                                    }
                                    let success = await store.answerSupervisorQuestion(
                                        stepID: stepID, taskID: notification.taskID,
                                        answer: built.answer, attachments: attachments
                                    )
                                    if success { refreshNotifications() }
                                    return success
                                },
                                onRequestQuestionnaire: { stepID, note in
                                    let success = await store.requestQuestionnaire(
                                        stepID: stepID, taskID: notification.taskID, note: note)
                                    if success { refreshNotifications() }
                                    return success
                                },
                                onStageAttachment: { _, url in
                                    let draftUUID = UUID()
                                    return store.stageAttachment(url: url, draftID: draftUUID)
                                },
                                onRemoveAttachment: { attachment in
                                    store.removeStagedAttachment(attachment)
                                },
                                skillsProjectRoot: store.hasRealWorkFolder ? store.workFolderURL : nil
                            )
                        }
                    }
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { newHeight in
                        guard newHeight.isFinite, newHeight > 0 else { return }
                        let rounded = ceil(newHeight)
                        if abs(rounded - inboxContentHeight) > 0.5 {
                            inboxContentHeight = rounded
                        }
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(minHeight: min(resolvedInboxHeight, 96), maxHeight: resolvedInboxHeight)
                .background(Colors.surfacePrimary)
            }
            .frame(maxWidth: .infinity)
            .layoutPriority(1)
            .overlay(alignment: .bottom) {
                TerminalDivider()
            }
        }
    }

    private func openTask(_ taskID: Int) {
        Task {
            await store.switchTask(to: taskID)
            navigationSelection = .task(taskID)
        }
    }

    private func cachedRoleDefinition(for notification: WatchtowerNotification) -> TeamRoleDefinition? {
        let baseID: String?
        switch notification.type {
        case .supervisorInput(_, _, let role, _, _): baseID = role.baseID
        case .acceptance(_, let roleID, _): baseID = roleID
        case .failed(_, let role, _): baseID = role.baseID
        case .bashApprovalNeeded(_, _, _, let role, _): baseID = role.baseID
        case .mcpApprovalNeeded(_, _, _, _, let role, _): baseID = role.baseID
        case .macOSApprovalNeeded(_, _, _, _, let role, _): baseID = role.baseID
        case .computerUseApprovalNeeded(_, _, _, _, let role, _): baseID = role.baseID
        case .taskDone, .timedOut: baseID = nil
        }
        guard let baseID else { return nil }
        return cachedRoleDefinitions["\(notification.taskID)::\(baseID)"]
    }

    // MARK: - Notifications

    /// Rebuilds the cached notification list. Called from lifecycle/onChange handlers
    /// rather than from `body`, so accessing `store.allLoadedTasks` here does NOT register
    /// observation on `activeTask`/`snapshot` — avoiding body re-evaluation on every
    /// `mutateTask` call. Notification-relevant state changes are tracked via
    /// `engineState.taskEngineStates`, which transitions precisely when a role needs
    /// acceptance, fails, asks the Supervisor, or the task becomes ready for acceptance.
    private func refreshNotifications() {
        guard let workFolderID = store.snapshot?.projection.id else {
            cachedNotifications = []
            cachedRoleDefinitions = [:]
            inboxContentHeight = 0
            return
        }
        let loaded = store.allLoadedTasks
        var roleDefsByKey: [String: TeamRoleDefinition] = [:]
        var inputs: [WatchtowerInboxBuilder.TaskInput] = []
        inputs.reserveCapacity(loaded.count)
        for task in loaded {
            let roles = store.resolvedTeam(for: task).roles
            inputs.append(WatchtowerInboxBuilder.TaskInput(task: task, teamRoles: roles))
            for role in roles {
                roleDefsByKey["\(task.id)::\(role.id)"] = role
                if let sysID = role.systemRoleID, roleDefsByKey["\(task.id)::\(sysID)"] == nil {
                    roleDefsByKey["\(task.id)::\(sysID)"] = role
                }
            }
        }
        cachedRoleDefinitions = roleDefsByKey

        let all = WatchtowerInboxBuilder.build(
            inputs,
            bashApprovals: Array(store.bashApprovalRequests.values),
            mcpApprovals: Array(store.mcpApprovalRequests.values),
            macOSApprovals: Array(store.macOSApprovalRequests.values),
            computerUseApprovals: Array(store.computerUseApprovalRequests.values)
        )

        // Expire dismissals whose notification is genuinely gone (the step was
        // answered, the role accepted) — but ONLY for tasks we can actually see.
        // `loadedTasks` is populated lazily and the startup sweep evicts each task
        // right after recovering it, so scoping this to "is anything loaded" deleted
        // every non-resident task's dismissals on every launch.
        let dismissed = config.dismissedKeys(forWorkFolder: workFolderID)
        let stale = WatchtowerInboxBuilder.staleDismissals(
            dismissed: dismissed,
            active: Set(all.map(\.dismissKey)),
            loadedTaskIDs: Set(loaded.map(\.id)),
            knownTaskIDs: Set(store.snapshot?.tasksIndex.tasks.map(\.id) ?? [])
        )
        config.undismissNotifications(workFolderID: workFolderID, keys: stale)

        cachedNotifications = WatchtowerInboxBuilder.visible(all, dismissed: dismissed.subtracting(stale))
        if cachedNotifications.isEmpty {
            inboxContentHeight = 0
        }
    }

    private func dismissNotification(_ notification: WatchtowerNotification) {
        guard let workFolderID = store.snapshot?.projection.id else { return }
        config.dismissNotification(workFolderID: workFolderID, key: notification.dismissKey)
        if case .supervisorInput = notification.type {
            taskState.markSupervisorInputSeen(taskID: notification.taskID)
        }
    }

    private func navigateToNotificationSource(_ notification: WatchtowerNotification) {
        let taskID = notification.taskID

        if case .taskDone = notification.type {
            if let task = store.loadedTask(taskID),
               store.resolvedTeam(for: task).requiresSupervisorFinalReview {
                if store.activeTaskID == taskID {
                    isShowingFinalReviewSheet = true
                } else {
                    Task {
                        await store.switchTask(to: taskID)
                        await MainActor.run {
                            isShowingFinalReviewSheet = true
                        }
                    }
                }
            } else {
                navigationSelection = .task(taskID)
            }
            return
        }

        // Dismiss supervisor input when navigating to chat — user will see the question there
        if case .supervisorInput = notification.type {
            dismissNotification(notification)
        }

        // Switch to the notification's task if needed, then select role
        if store.activeTaskID != taskID {
            Task {
                await store.switchTask(to: taskID)
                selectRoleFromNotification(notification.type, taskID: taskID)
                navigationSelection = .task(taskID)
            }
        } else {
            selectRoleFromNotification(notification.type, taskID: taskID)
            navigationSelection = .task(taskID)
        }
    }

    private func selectRoleFromNotification(_ notification: WatchtowerNotificationType, taskID: Int) {
        switch notification {
        case .acceptance(_, let roleID, _):
            store.selectRole(roleID: roleID)
        case .failed(let stepID, _, _):
            if let task = store.loadedTask(taskID), let run = task.runs.last,
               let step = run.steps.first(where: { $0.id == stepID }) {
                store.selectRole(roleID: step.effectiveRoleID)
            }
        default:
            break
        }
    }

}

// MARK: - Preview

#Preview {
    @Previewable @State var store = PreviewStore.make()
    @Previewable @State var appUpdateState = AppUpdateState(config: StoreConfiguration())
    @Previewable @State var llmStatusMonitor = LLMStatusMonitor()
    @Previewable @State var dictation = DictationService()
    WatchtowerView(taskState: TaskManagementState(), navigationSelection: .constant(.watchtower), clearedUpToDate: .constant(nil))
        .environment(store)
        .environment(store.engineState)
        .environment(store.configuration)
        .environment(appUpdateState)
        .environment(llmStatusMonitor)
        .environment(dictation)
        .frame(width: 600, height: 700)
        .fontDesign(.monospaced)
}
