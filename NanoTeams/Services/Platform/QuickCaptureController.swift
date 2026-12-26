import SwiftUI

// MARK: - Quick Capture Panel Content Request

/// Inputs passed to the injected view-layer content factory so
/// `QuickCaptureController` never names `QuickCaptureFormView` or
/// `QuickCapturePanelThemeHost`.
struct QuickCapturePanelContentRequest {
    let mode: QuickCaptureMode
    let formState: QuickCaptureFormState
    let selectedTarget: QuickCaptureTarget
    let targetTaskID: Int?
    let store: NTMSOrchestrator
    let dictation: DictationService
    let onSelectTarget: @MainActor @Sendable (QuickCaptureTarget) -> Void
    let onSubmit: @MainActor @Sendable () -> Void
    let onCancel: @MainActor @Sendable () -> Void
    let onSelectQuestion: @MainActor @Sendable (String) -> Void
    let onRequestQuestionnaire: @MainActor @Sendable () -> Void
}

typealias QuickCapturePanelContentBuilder = @MainActor (QuickCapturePanelContentRequest) -> AnyView

// MARK: - Quick Capture Controller

/// Coordinator for Quick Capture — owns the floating panel lifecycle and the
/// routing between new-task / supervisor-answer / working modes.
///
/// The controller is split across focused extension files (project idiom,
/// mirroring `NTMSOrchestrator` / `LLMExecutionService`):
/// - `+Hotkeys` — global hotkey registration (`setup`)
/// - `+TaskCreation` — `createTask` / `submitAnswer` / `cancelDraft`
/// - `+ClipboardHandling` — selection capture + attachment staging
/// - `+QueueManagement` — the Supervisor chat-message queue control plane
///
/// Form state (title, supervisorTask, attachments, clipped texts) lives in `QuickCaptureFormState`
/// and persists between open/close cycles (Drafts-app pattern). Mode resolution lives
/// in `QuickCaptureModeCoordinator`. Hotkey registration is abstracted via `HotkeyManager`.
///
/// When the active task has a pending Supervisor question, the overlay switches to
/// "answer mode" — showing the LLM's response and an answer input instead of the
/// new-task form. The task draft is preserved and restored when answer mode exits.
@Observable @MainActor
final class QuickCaptureController {
    /// The one production instance, and the one place the two LIVE dependencies are named.
    ///
    /// Both seams default to inert (`InertHotkeyManager`, `InertSelectionCapturer`), so these two
    /// arguments are what make ⌃⌥⌘0 and ⌃⌥⌘K do anything at all. Losing either one is a silent
    /// product failure — the shortcuts simply never fire — which is why both are pinned by
    /// `QuickCaptureSelectionCoverageTests.testDefaultsAreInertAndProductionOverridesThem`.
    static let shared = QuickCaptureController(
        hotkeyManager: GlobalHotkeyManager.shared,
        selectionCapturer: SystemSelectionCapturer()
    )

    // MARK: - Dependencies

    weak var store: NTMSOrchestrator? {
        didSet {
            if self === Self.shared {
                store?.messageQueue.controllerFormState = formState
                store?.onQuickCaptureStateChanged = { [weak self] in
                    self?.refreshPanelIfVisible()
                }
            }
        }
    }

    /// NSPanel hosts its own SwiftUI tree; the main WindowGroup's
    /// `.environment(...)` chain does not reach it, so the canonical
    /// `DictationService` is injected here and passed to `panelContentBuilder`.
    @ObservationIgnored weak var dictation: DictationService?

    /// View-layer factory installed by `AppDependencyWiring.wire(...)`.
    @ObservationIgnored var panelContentBuilder: QuickCapturePanelContentBuilder?

    /// `internal` (not `private`) because `+Hotkeys` registers through it.
    @ObservationIgnored let hotkeyManager: any HotkeyManager
    @ObservationIgnored private let modeCoordinator: any QuickCaptureModeCoordinator

    /// `internal` because `+ClipboardHandling` captures through it. Defaults INWARD to
    /// an inert capturer — see `InertSelectionCapturer` for why the live one is named
    /// at the `shared` site instead of being the default.
    @ObservationIgnored let selectionCapturer: any SelectionCapturing

    /// Shared form state observed by `QuickCaptureFormView`.
    let formState: QuickCaptureFormState

    /// Set by MainLayoutView when the sidebar selection changes.
    /// Answer mode activates only when a task (not Watchtower) is selected.
    var isTaskSelected = false

    /// When enabled, the overlay stays open after submitting an answer in chat-mode tasks.
    var keepOpenInChat: Bool {
        didSet { storage.set(keepOpenInChat, forKey: UserDefaultsKeys.quickCaptureKeepOpenInChat) }
    }

    /// Last selected Quick Capture addressee (`Tasks` vs `Autovisor`), persisted across launches.
    var selectedTarget: QuickCaptureTarget {
        didSet { storage.set(selectedTarget.rawValue, forKey: UserDefaultsKeys.quickCaptureSelectedTarget) }
    }

    /// Where `keepOpenInChat` persists. `UserDefaults.standard` in production; injected in
    /// tests, because that domain is SHARED across parallel XCTest host processes and a write
    /// here reaches every other worker's reads (`DEBTS.md` D-4).
    private var storage: any ConfigurationStorage

    #if DEBUG
    /// Points `keepOpenInChat`'s persistence at a per-process store, for suites that exercise
    /// the SHARED singleton and so cannot inject through `init`. Re-reads the value from the
    /// new store so the object is consistent with it. Pair with `_testResetStorage()`.
    func _testUseIsolatedStorage(_ store: any ConfigurationStorage) {
        storage = store
        let key = UserDefaultsKeys.quickCaptureKeepOpenInChat
        keepOpenInChat = store.object(forKey: key) != nil ? store.bool(forKey: key) : true
        let targetKey = UserDefaultsKeys.quickCaptureSelectedTarget
        selectedTarget = store.string(forKey: targetKey).flatMap(QuickCaptureTarget.init(rawValue:)) ?? .tasks
    }

    func _testResetStorage() { storage = UserDefaults.standard }
    #endif

    /// When enabled, file attachment contents are read and embedded directly into the prompt
    /// instead of being passed as file paths for the LLM to read via `read_file`.
    /// Reads from `StoreConfiguration` via the store.
    var embedFilesInPrompt: Bool {
        store?.configuration.embedFilesInPrompt ?? false
    }

    // MARK: - Panel State

    private(set) var isPanelVisible = false
    @ObservationIgnored private var panel: QuickCapturePanel?
    @ObservationIgnored var forceNewTaskMode = false
    /// Suppresses re-entrant `refreshPanelIfVisible()` during an in-flight `submitAnswer()`
    /// so a failed delivery (e.g. gone step) keeps the user's draft and answer mode intact.
    @ObservationIgnored var isSubmittingAnswer = false
    @ObservationIgnored private var lastRefreshedTaskID: Int?
    /// `QuickCapturePresentationPolicy.renderIdentity` of the mode the hosting view was
    /// last BUILT with — i.e. what is on screen right now, not what we would resolve now.
    /// Written by `updatePanelContent` (the only builder) so the rebuild decision compares
    /// rendered-vs-resolved rather than two independently-maintained opinions.
    @ObservationIgnored private var lastRenderedIdentity: String?
    /// `internal` so `+Hotkeys.setup` can flip the one-shot guard.
    @ObservationIgnored var didSetupHotkeys = false

    @ObservationIgnored private let fallbackQueue = SupervisorMessageQueueService()

    var queueService: SupervisorMessageQueueService {
        store?.messageQueue ?? fallbackQueue
    }

    var pendingResumeForQueueFlush: Set<Int> {
        queueService.pendingResumeForQueueFlush
    }

    var failedResumeAttemptedMessageIDs: [Int: Set<UUID>] {
        queueService.failedResumeAttemptedMessageIDs
    }

    var chatStartAttemptedMessageIDs: [Int: Set<UUID>] {
        get { queueService.chatStartAttemptedMessageIDs }
        set { queueService.chatStartAttemptedMessageIDs = newValue }
    }

    var resumeRunForTesting: ((Int) -> Void)? {
        get { queueService.resumeRunForTesting }
        set { queueService.resumeRunForTesting = newValue }
    }

    var startRunForTesting: ((Int) -> Void)? {
        get { queueService.startRunForTesting }
        set { queueService.startRunForTesting = newValue }
    }

    // MARK: - Init

    init(
        hotkeyManager: (any HotkeyManager)? = nil,
        modeCoordinator: (any QuickCaptureModeCoordinator)? = nil,
        formState: QuickCaptureFormState? = nil,
        selectionCapturer: (any SelectionCapturing)? = nil,
        storage: (any ConfigurationStorage)? = nil,
        panelContentBuilder: QuickCapturePanelContentBuilder? = nil
    ) {
        self.storage = storage ?? UserDefaults.standard
        self.hotkeyManager = hotkeyManager ?? InertHotkeyManager()
        self.modeCoordinator = modeCoordinator ?? DefaultQuickCaptureModeCoordinator()
        self.formState = formState ?? QuickCaptureFormState()
        self.selectionCapturer = selectionCapturer ?? InertSelectionCapturer()
        self.panelContentBuilder = panelContentBuilder
        let key = UserDefaultsKeys.quickCaptureKeepOpenInChat
        let store = storage ?? UserDefaults.standard
        self.keepOpenInChat = store.object(forKey: key) != nil
            ? store.bool(forKey: key)
            : true
        let targetKey = UserDefaultsKeys.quickCaptureSelectedTarget
        self.selectedTarget = store.string(forKey: targetKey)
            .flatMap(QuickCaptureTarget.init(rawValue:)) ?? .tasks
    }

    // MARK: - Panel Lifecycle

    /// Switches Quick Capture between the `Tasks` and `Autovisor` addressees and persists the pick.
    func selectTarget(_ target: QuickCaptureTarget) {
        guard selectedTarget != target else { return }
        selectedTarget = target
        isSubmittingAnswer = false
        if target == .autovisor {
            forceNewTaskMode = false
            preloadAutovisorTaskIfNeeded()
        }
        guard isPanelVisible else { return }
        let resolvedMode = resolveMode()
        let needsAnswerMode = QuickCaptureVisualMode(resolvedMode) == .answer
        applyAnswerModeTransition(needsAnswerMode: needsAnswerMode, resolvedMode: resolvedMode)
        lastRefreshedTaskID = store?.activeTaskID
        updatePanelContent(pullKeyBack: true)
    }

    private func preloadAutovisorTaskIfNeeded() {
        guard selectedTarget == .autovisor,
              let store,
              let managerID = store.autovisorTaskID,
              store.loadedTask(managerID) == nil
        else { return }
        Task { [weak self, weak store] in
            await store?.ensureTaskLoaded(managerID)
            self?.refreshPanelIfVisible()
        }
    }

    /// Explicit task ID rendered by the overlay for `mode` — removes direct `store.activeTaskID`
    /// reads from `QuickCaptureFormView` and submission paths.
    func resolvedTargetTaskID(for mode: QuickCaptureMode) -> Int? {
        switch mode {
        case .supervisorAnswer(let session):
            return session.selected.taskID
        case .autovisorReady(let taskID, _):
            return taskID
        case .autovisorUnavailable:
            return nil
        case .taskWorking, .taskInitializing:
            return selectedTarget == .autovisor ? store?.autovisorTaskID : store?.activeTaskID
        case .overlay:
            return nil
        }
    }

    private func panelRenderIdentity(for mode: QuickCaptureMode) -> String {
        let taskToken = resolvedTargetTaskID(for: mode).map(String.init) ?? ""
        return "\(selectedTarget.rawValue)\u{1F}\(taskToken)\u{1F}\(QuickCapturePresentationPolicy.renderIdentity(of: mode))"
    }

    /// Opens the overlay in new-task mode, bypassing answer/working detection.
    func showNewTask() {
        selectedTarget = .tasks
        if formState.isInAnswerMode { formState.exitAnswerMode() }
        forceNewTaskMode = true
        NotificationCenter.default.post(name: .navigateToWatchtower, object: nil)
        if isPanelVisible {
            // `pullKeyBack: true` — this is an explicit request for the panel, and it is
            // reachable from the sidebar `+`, which has just made the MAIN window key. The
            // responder restore itself now lives inside `updatePanelContent`, where every
            // other rebuild path gets it too.
            updatePanelContent(pullKeyBack: true)
        } else {
            Task { await showPanel(withClip: false) }
        }
    }

    /// Toggles the overlay: hides if visible, shows if hidden.
    ///
    /// The warm path (work folder already open, no clipboard capture) runs
    /// synchronously to avoid the Task-hop dispatch latency. The cold path
    /// awaits `bootstrapDefaultStorageIfNeeded` first.
    func togglePanel() {
        switch QuickCapturePresentationPolicy.toggleRoute(
            isPanelVisible: isPanelVisible,
            hasOpenWorkFolder: store?.workFolderURL != nil
        ) {
        case .dismiss:
            dismissPanel()
        case .presentSynchronously:
            presentPanelSync()
        case .bootstrapThenPresent:
            Task { await showPanel(withClip: false) }
        }
    }

    /// Shows the floating overlay panel.
    /// - Parameter withClip: If `true`, captures selected content (files or text) from the frontmost app first.
    func showPanel(withClip: Bool) async {
        // Ensure default storage exists if no project is open
        if store?.workFolderURL == nil {
            await store?.bootstrapDefaultStorageIfNeeded()
        }

        if withClip {
            // Resolve mode once so clips go to the right destination
            // (answer vs new-task fields). `presentPanelSync` resolves
            // again — that call is sub-ms.
            await captureClipboardContent(mode: resolveMode())
        }

        presentPanelSync()
    }

    /// Resolves the form's team pin when it has none, through the same
    /// `QuickCaptureFormLogic.resolveSelectedTeam` the view's getter uses — so the
    /// header and the pin can never disagree about which team is selected.
    private func seedSelectedTeamIfNeeded() {
        guard formState.selectedTeamID == nil, let store else { return }
        formState.selectedTeamID = QuickCaptureFormLogic.resolveSelectedTeam(
            selectedTeamID: nil,
            activeTeamID: store.snapshot?.workFolder.activeTeamID,
            availableTeams: store.snapshot?.workFolder.teams ?? []
        )?.id
    }

    /// Synchronous panel-show pipeline. Shared by the warm `togglePanel` path
    /// (called directly) and the async `showPanel` path (called after
    /// bootstrap + optional clipboard capture).
    private func presentPanelSync() {
        let resolvedMode = resolveMode()
        let needsAnswerMode: Bool
        if case .supervisorAnswer = resolvedMode { needsAnswerMode = true } else { needsAnswerMode = false }

        // Already visible — bindings update the UI directly.
        guard !isPanelVisible else { return }

        // This path runs with the panel OFF screen, and it takes the hand-off like any other:
        // ownership says whose content the bucket holds, so reopening onto the SAME task is a
        // no-op (the Drafts-app pattern this form states) while reopening onto another chat
        // task parks the content under the task it was typed for instead of handing it to the
        // arriving one's send button. The old `previousTaskID: nil` opt-out existed because
        // the decision keyed on the previous VISUAL mode, which this path cannot speak for.
        applyAnswerModeTransition(needsAnswerMode: needsAnswerMode, resolvedMode: resolvedMode)
        // Showing the panel IS a resolve — it reads the mode, takes the hand-off and decides on
        // a rebuild — so it leaves the same footprint a refresh leaves. `refreshPanelIfVisible`
        // derives `taskChanged` from this baseline and uses it to cancel `forceNewTaskMode`; with
        // only the refresh recording it, the first refresh after every open compared against
        // whatever the LAST refresh had seen and read a task change that had not happened. The
        // sibling baseline `lastRenderedIdentity` states the same rule for the rebuild half.
        lastRefreshedTaskID = store?.activeTaskID

        let isNewPanel = panel == nil
        let capturePanel = panel ?? createPanel()
        panel = capturePanel
        // Compare what the view RENDERS, not the coarse visual mode. `hide()` is `orderOut`
        // with `isReleasedWhenClosed = false` and `dismissPanel` never nils `panel`, so a reopen
        // re-orders-in the SAME view graph — and under the old `modeChanged` test a second,
        // different supervisor question was "the same mode" and the panel kept showing the first.
        preloadAutovisorTaskIfNeeded()
        if isNewPanel || panelRenderIdentity(for: resolvedMode) != lastRenderedIdentity {
            updatePanelContent()
        }
        // Seed the team pin HERE and not only in the form's `.onAppear`, because that
        // appear does not re-fire on a same-mode reopen: `hide()` is `orderOut` with
        // `isReleasedWhenClosed = false`, and the branch above rebuilds the hosting view
        // only when the panel is new or the visual mode changed. So a panel dismissed
        // and reopened in `.overlay` re-orders-in the SAME view graph.
        //
        // This matters because "New Team..." deliberately releases the pin
        // (`teamSelectionAfterNewTeamNavigation`) before navigating away. Without a
        // re-seed the header still renders correctly — `selectedTeam` is a computed
        // fallback — but `formState.selectedTeamID` stays nil, so no row shows a
        // checkmark and `createTask` forwards a nil `teamID` while the UI claims a team.
        seedSelectedTeamIfNeeded()
        // `expectsFocusableField` is passed as a parameter (not a panel property)
        // so it locks in at show-time — a concurrent re-show can't race the
        // in-flight retry through a mutable flag. Loader-only working mode is
        // the single legitimate "no field" case; every other mode renders a
        // composer whose absence would be a real form-rendering regression.
        capturePanel.show(expectsFocusableField: resolvedMode.expectsFocusableField)
        isPanelVisible = true
    }

    /// Hides the overlay. Preserves both task draft and answer drafts across open/close cycles.
    /// Answer-mode state is saved per-task so reopening restores attachments/clips.
    func dismissPanel() {
        panel?.hide()
        isPanelVisible = false
        forceNewTaskMode = false
        isSubmittingAnswer = false
        // Answer mode saves its draft per task and restores the stashed new-task text.
        // Every OTHER mode keeps what it was holding: a dismiss is neither a submit nor a
        // task switch, and the panel reopens onto the same task.
        //
        // There used to be an `else { formState.clearAnswerSession() }` here. That method's
        // documented job was "saves draft first so it persists across open/close", but the
        // save is gated on `pendingAnswer`, which is non-nil exactly when `isInAnswerMode`
        // is — i.e. exactly when the branch above runs. So on this fork the save could
        // never fire, and what remained was a bare clear of `answerAttachments` /
        // `answerClippedTexts` — the very buckets the chat-working composer renders. The
        // asymmetry was the tell: the typed text survived a dismiss and the attachments
        // beside it did not.
        if formState.isInAnswerMode {
            formState.exitAnswerMode()
        }
    }

    /// Rebuilds panel content if visible and mode or active task has changed.
    ///
    /// Pass `explicitTaskNavigation: true` when the caller is an explicit user
    /// navigation INTO a task (sidebar click). Passive refreshes (engine ticks,
    /// status changes, Watchtower nav, close-at observers) use the default.
    func refreshPanelIfVisible(explicitTaskNavigation: Bool = false) {
        guard isPanelVisible, !isSubmittingAnswer else { return }

        let currentTaskID = store?.activeTaskID
        let previousTaskID = lastRefreshedTaskID
        let taskChanged = currentTaskID != previousTaskID
        lastRefreshedTaskID = currentTaskID

        // Two triggers for clearing forceNewTaskMode:
        //   (a) taskChanged — passive refresh detected the active task changed.
        //   (b) explicitTaskNavigation — explicit re-selection covers the case
        //       where `switchTask(X)` short-circuits because activeTaskID is
        //       already X, so taskChanged stays false.
        // Watchtower (currentTaskID == nil) preserves the flag so the new-task
        // form stays visible.
        if selectedTarget == .tasks, currentTaskID != nil, taskChanged || explicitTaskNavigation {
            forceNewTaskMode = false
            isSubmittingAnswer = false
        }

        let resolvedMode = resolveMode()
        let newVisualMode = QuickCaptureVisualMode(resolvedMode)

        // Same comparison as `presentPanelSync`, for the same reason: a second question on
        // the SAME task, or a role handoff inside a running chat team, changes neither the
        // visual mode nor the task id — and both are content the panel prints.
        let contentChanged = panelRenderIdentity(for: resolvedMode) != lastRenderedIdentity
        if contentChanged || (selectedTarget == .tasks && (taskChanged || explicitTaskNavigation)) {
            let needsAnswerMode = newVisualMode == .answer
            applyAnswerModeTransition(
                needsAnswerMode: needsAnswerMode, resolvedMode: resolvedMode)
            updatePanelContent()
        }
    }

    // MARK: - Mode Resolution

    /// Internal rather than private because `submitAnswer` (in `+TaskCreation`) has to read
    /// the row of waiting questions BEFORE the answer lands — that row is what "the next
    /// question" is measured against, and once the answer is written the question it was
    /// measured from is gone.
    func resolveMode() -> QuickCaptureMode {
        if selectedTarget == .autovisor {
            return resolveAutovisorMode()
        }
        let activeTask = store?.activeTask
        let engineState: TeamEngineState? = activeTask.flatMap { store?.taskEngineStates[$0.id] }
        let isInitializingRun = activeTask.flatMap {
            store?.engineState.isInitializingRun($0.id)
        } ?? false
        let resolved = modeCoordinator.resolveMode(
            isTaskSelected: isTaskSelected,
            activeTask: activeTask,
            engineState: engineState,
            isInitializingRun: isInitializingRun,
            activeTeam: store?.resolvedTeam(for: activeTask),
            forceNewTaskMode: forceNewTaskMode
        )
        // The coordinator says WHICH questions are waiting; which of them is on screen is the
        // user's, and is applied here so the coordinator stays a pure map from app state.
        return QuickCapturePresentationPolicy.aiming(resolved, at: formState.aimedQuestion)
    }

    private func resolveAutovisorMode() -> QuickCaptureMode {
        guard let store, store.hasRealWorkFolder else {
            return .autovisorUnavailable(reason: .noWorkFolder)
        }
        let settings = store.snapshot?.workFolder.settings
        guard settings?.autovisorEnabled == true else {
            return .autovisorUnavailable(reason: .disabled)
        }
        guard settings?.autovisorDriver != .externalAgent else {
            return .autovisorUnavailable(reason: .externalAgent)
        }
        guard let managerID = store.autovisorTaskID else {
            return .taskInitializing(isChatMode: true)
        }
        let managerTask = store.loadedTask(managerID)
        let managerTeam = store.resolvedTeam(for: managerTask)
        if let managerTask,
           let pendingMode = resolvePendingAutovisorMode(
               managerTask: managerTask, managerTeam: managerTeam, managerID: managerID, store: store) {
            return pendingMode
        }
        if store.taskEngineStates[managerID] == .running {
            let roleName = runningAutovisorRoleName(
                managerTask: managerTask, managerTeam: managerTeam, store: store)
            return .taskWorking(roleName: roleName, isChatMode: true)
        }
        if store.engineState.isInitializingRun(managerID) {
            return .taskInitializing(isChatMode: true)
        }
        return .autovisorReady(
            taskID: managerID,
            lastMessage: managerTask.flatMap(Self.latestAssistantContent(in:)))
    }

    private func resolvePendingAutovisorMode(
        managerTask: NTMSTask,
        managerTeam: Team,
        managerID: Int,
        store: NTMSOrchestrator
    ) -> QuickCaptureMode? {
        let waiting = SupervisorQuestionInbox.pending(in: managerTask).map { question in
            SupervisorAnswerPayload(
                stepID: question.stepID,
                taskID: managerTask.id,
                role: question.role,
                roleDefinition: managerTeam.findRole(byIdentifier: question.stepID) ?? store.autovisorRole,
                question: question.headline,
                inquiry: question.inquiry,
                askCallID: question.askCallID,
                messageContent: question.paired?.content,
                thinking: question.paired?.thinking,
                isChatMode: true
            )
        }
        if waiting.count == 1,
           waiting[0].question == AutovisorConstants.idleParkQuestion,
           waiting[0].inquiry == nil {
            let lastReply = waiting[0].messageContent ?? Self.latestAssistantContent(in: managerTask)
            return .autovisorReady(taskID: managerID, lastMessage: lastReply)
        }
        guard let session = SupervisorAnswerSession(questions: waiting, selectedStepID: nil) else {
            return nil
        }
        return QuickCapturePresentationPolicy.aiming(
            .supervisorAnswer(session: session), at: formState.aimedQuestion)
    }

    private func runningAutovisorRoleName(
        managerTask: NTMSTask?, managerTeam: Team, store: NTMSOrchestrator
    ) -> String {
        let fallbackRoleName = store.autovisorRole?.name ?? "Autovisor"
        guard let managerTask, let workingRoleID = Self.firstRunningStepRoleID(in: managerTask) else {
            return fallbackRoleName
        }
        let step = managerTask.runs.last?.steps.first { $0.effectiveRoleID == workingRoleID }
        return managerTeam.findRole(byIdentifier: workingRoleID)?.name
            ?? step?.role.displayName ?? fallbackRoleName
    }

    private static func latestAssistantContent(in task: NTMSTask) -> String? {
        guard let step = task.runs.last?.steps.last else { return nil }
        for message in step.llmConversation.reversed() where message.role == .assistant {
            let trimmed = message.content.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return nil
    }

    /// The user tapped another question's chip.
    ///
    /// Nothing else moves the panel by hand: the refresh below re-resolves, sees a different
    /// `renderIdentity` (the selection is folded into it), and takes the ordinary path —
    /// `applyAnswerModeTransition` hands the live fields to the arriving branch, parking the
    /// half-written reply under the question being left and taking back whatever was parked
    /// under the one being opened.
    ///
    /// The task comes from the session on screen, not from `store.activeTaskID`: the chip the
    /// user tapped belongs to the row they are looking at, and the two can differ for a tick.
    func selectPendingQuestion(_ stepID: String) {
        guard let taskID = resolveMode().answerSession?.selected.taskID else { return }
        let aim = TaskStepKey(taskID: taskID, stepID: stepID)
        guard formState.aimedQuestion != aim else { return }
        formState.aimedQuestion = aim
        refreshPanelIfVisible()
    }

    // MARK: - Private Helpers

    /// Which conversation branch the live composer content belongs to is read from
    /// `QuickCaptureFormState.answerFieldsOwnerKey` — a recorded claim, not the panel's
    /// previous surface. Chat-mode `.taskWorking` and `.supervisorAnswer` bind the same live
    /// fields and the send button reads them against `store.activeTaskID`, so whenever the panel
    /// re-resolves onto another task the content in them still belongs to the earlier one;
    /// filing or submitting it under the arriving task is how a message typed for A gets queued
    /// to, or answers, B.
    private func applyAnswerModeTransition(
        needsAnswerMode: Bool,
        resolvedMode: QuickCaptureMode
    ) {
        if case .supervisorAnswer(let session) = resolvedMode {
            formState.aimedQuestion = TaskStepKey(
                taskID: session.selected.taskID, stepID: session.selected.stepID)
        }
        let targetTaskID = resolvedTargetTaskID(for: resolvedMode)
        let isChatComposerMode = Self.isChatComposerMode(resolvedMode)
        updateAnswerModeState(
            needsAnswerMode: needsAnswerMode,
            resolvedMode: resolvedMode,
            isChatComposerMode: isChatComposerMode,
            targetTaskID: targetTaskID
        )
        if isChatComposerMode, let taskID = targetTaskID {
            syncChatComposerDraftOwner(taskID: taskID)
        }
    }

    private static func isChatComposerMode(_ resolvedMode: QuickCaptureMode) -> Bool {
        if resolvedMode.liveTaskChatMode == true { return true }
        if case .autovisorReady = resolvedMode { return true }
        return false
    }

    private func updateAnswerModeState(
        needsAnswerMode: Bool,
        resolvedMode: QuickCaptureMode,
        isChatComposerMode: Bool,
        targetTaskID: Int?
    ) {
        if needsAnswerMode && !formState.isInAnswerMode {
            if case .supervisorAnswer(let session) = resolvedMode {
                formState.enterAnswerMode(payload: session.selected)
            }
        } else if !needsAnswerMode && formState.isInAnswerMode {
            leaveAnswerMode(isChatComposerMode: isChatComposerMode, targetTaskID: targetTaskID)
        } else if needsAnswerMode, case .supervisorAnswer(let session) = resolvedMode {
            formState.updateAnswerPayload(session.selected)
        } else if case .reassign(_, let destination) = QuickCapturePresentationPolicy
            .chatComposerHandoff(
                liveFieldsOwnerKey: formState.answerFieldsOwnerKey,
                resolvedMode: resolvedMode,
                newTaskID: targetTaskID) {
            formState.handOffLiveAnswerFields(to: destination)
        }
    }

    private func leaveAnswerMode(isChatComposerMode: Bool, targetTaskID: Int?) {
        if isChatComposerMode, let taskID = targetTaskID {
            formState.leaveAnswerMode(handingFieldsTo: .taskChat(taskID))
        } else {
            formState.exitAnswerMode()
        }
    }

    private func syncChatComposerDraftOwner(taskID: Int) {
        if formState.answerFieldsOwnerKey == nil {
            formState.restoreAnswerDraftToLiveFields(for: .taskChat(taskID))
        } else {
            formState.claimAnswerFields(for: .taskChat(taskID))
        }
    }

    /// The panel reported it went off screen by a route we did not initiate
    /// (AppKit `orderOut`, e.g. the Escape fallback when no host is wired).
    /// Named rather than inlined into `createPanel` so the controller-side
    /// effect is reachable without constructing and showing a real NSPanel.
    func handlePanelHidden() {
        isPanelVisible = false
    }

    /// Panel saw a focusable field but AppKit refused `makeFirstResponder`
    /// across every retry — the caret never landed and keystrokes will be
    /// dropped. Surface so the user isn't stuck typing into the void.
    ///
    /// Named for the same reason as `handlePanelHidden`: this banner is the
    /// user's ONLY signal for the silent-caret bug, so its wording has to be
    /// assertable without a live panel.
    func handleFocusRestorationFailure() {
        store?.lastErrorMessage = "Quick Capture could not focus the input field. Click into the field again."
    }

    private func createPanel() -> QuickCapturePanel {
        let newPanel = QuickCapturePanel()
        newPanel.onPanelHidden = { [weak self] in
            self?.handlePanelHidden()
        }
        newPanel.onFocusRestorationFailed = { [weak self] in
            self?.handleFocusRestorationFailure()
        }
        // AppKit-side Escape route. `cancelDraft` performs the staged-attachment
        // cleanup before calling `dismissPanel`, so we host this here rather
        // than via a SwiftUI hidden Cancel button — that pattern's `.background
        // { Button(...) }` wrapper made the composer re-evaluate per CA frame
        // during NSScrollView scroll (CLAUDE.md Swift Style #50).
        newPanel.onCancelKeyPressed = { [weak self] in
            self?.cancelDraft()
        }
        return newPanel
    }

    /// `internal` so `+TaskCreation` can rebuild the panel content after a submit.
    ///
    /// - Parameter pullKeyBack: whether the caller is an explicit user request for the
    ///   panel (⌃⌥⌘0 / the sidebar `+`), in which case the panel takes key focus back from
    ///   whatever holds it. Passive rebuilds — an engine transition, a post-submit mode
    ///   flip — leave key where it is; the user may be typing in the main window, and the
    ///   responder is restored either way.
    func updatePanelContent(pullKeyBack: Bool = false) {
        // panel / store / dictation are all prerequisites for building the form
        // view. `dictation` is folded into the same graceful skip as panel/store
        // (not a hard precondition) so tests that legitimately drive the panel
        // path without a DictationService — which SFSpeechRecognizer can't safely
        // construct on CI (CLAUDE.md #47) — no-op instead of crashing the process.
        // In production `setup(store:dictation:)` sets all three at launch, so this
        // never skips; an async `showPanel` Task firing before setup would crash
        // here purely as a test artifact.
        guard let panel, let store, let dictation, let panelContentBuilder else { return }

        // Always the resolved mode. Until 2026-08-27 a `pendingWorkingMode` flag
        // forced `.taskWorking(roleName: "")` for exactly ONE rebuild after a submit,
        // because the resolver had no way to see a run whose start was still in flight.
        // It bought one frame and lost the next: the following refresh re-resolved to
        // `.overlay`. `.taskInitializing` is that missing answer, so the placeholder has
        // nothing left to stand in for.
        let currentMode = resolveMode()
        let currentTargetTaskID = resolvedTargetTaskID(for: currentMode)
        let request = QuickCapturePanelContentRequest(
            mode: currentMode,
            formState: formState,
            selectedTarget: selectedTarget,
            targetTaskID: currentTargetTaskID,
            store: store,
            dictation: dictation,
            onSelectTarget: { [weak self] target in self?.selectTarget(target) },
            onSubmit: submitAction(for: currentMode),
            onCancel: { [weak self] in self?.cancelDraft() },
            onSelectQuestion: { [weak self] stepID in self?.selectPendingQuestion(stepID) },
            onRequestQuestionnaire: { [weak self] in
                Task { @MainActor in await self?.requestQuestionnaire() }
            }
        )

        panel.setContent(panelContentBuilder(request))
        lastRenderedIdentity = panelRenderIdentity(for: currentMode)

        // `setContent` builds a NEW `NSHostingView` and assigns it to `contentView`, which
        // takes the old subtree — and the AppKit first responder with it — out of the
        // window. Only two things ever put a caret back: `show(expectsFocusableField:)`,
        // which runs on the present path only, and this call. Exactly ONE of the three
        // composers self-heals (`autofocusOnAppear: true`, task creation); the answer and
        // chat-queue composers do not, so a rebuild into either left the panel accepting no
        // keystrokes — and silently, since the "could not focus" banner is wired to the
        // retry loop that never ran.
        //
        // Gated on the panel being on screen (`show` owns the present path) and on the mode
        // actually rendering a field: `refocusInputField` hardcodes `expectsFocusableField:
        // true`, so running it against the loader-only working mode would exhaust the retry
        // and fire that banner for a panel that legitimately has nothing to focus.
        if isPanelVisible, currentMode.expectsFocusableField {
            panel.refocusInputField(pullKeyBack: pullKeyBack)
        }
    }

    /// The closure the panel's send button is wired to for `mode`.
    ///
    /// `internal` and named rather than built inline inside `updatePanelContent`, because
    /// there it is captured into the SwiftUI view and unreachable: all four bodies were
    /// dead, and a body wired to the wrong destination is silent — the send button either
    /// does nothing or sends to the wrong place, with no error either way.
    ///
    /// The routing itself is `QuickCapturePresentationPolicy.submitAction(for:)`; this is
    /// only the application of it.
    func submitAction(for mode: QuickCaptureMode) -> @MainActor @Sendable () -> Void {
        switch QuickCapturePresentationPolicy.submitAction(for: mode) {
        case .submitSupervisorAnswer:
            return { [weak self] in
                Task { @MainActor in await self?.submitAnswer() }
            }
        case .queueChatMessage:
            return { [weak self] in self?.submitQueuedMessageFromForm() }
        case .sendAutovisorMessage:
            return { [weak self] in self?.submitAutovisorMessage() }
        case .disabled:
            return {}
        case .createTask:
            return { [weak self] in
                Task { @MainActor in await self?.createTask() }
            }
        }
    }

    // MARK: - Test Helpers

    #if DEBUG
    func _testAwaitPendingFlushes() async {
        await queueService._testAwaitPendingFlushes()
    }

    func _testResolveMode() -> QuickCaptureMode { resolveMode() }
    func _testEnterAnswerMode(_ mode: QuickCaptureMode) {
        if case .supervisorAnswer(let session) = mode {
            formState.enterAnswerMode(payload: session.selected)
        }
    }
    func _testExitAnswerMode() { formState.exitAnswerMode() }
    var _testIsInAnswerMode: Bool { formState.isInAnswerMode }
    var _testForceNewTaskMode: Bool {
        get { forceNewTaskMode }
        set { forceNewTaskMode = newValue }
    }
    var _testIsPanelVisible: Bool {
        get { isPanelVisible }
        set { isPanelVisible = newValue }
    }
    var _testLastRefreshedTaskID: Int? {
        get { lastRefreshedTaskID }
        set { lastRefreshedTaskID = newValue }
    }
    /// Access to the underlying panel for wiring tests
    /// (`QuickCaptureControllerWiringTests` — assert
    /// `show(expectsFocusableField:)` is called with the value derived from
    /// the resolved mode).
    var _testPanel: QuickCapturePanel? { panel }
    /// Drives the synchronous show pipeline from a test, bypassing the async
    /// `showPanel`/`togglePanel` paths' clipboard capture and hotkey wiring.
    func _testPresentPanelSync() { presentPanelSync() }

    /// Full transient-state reset for test isolation. `QuickCaptureController.shared`
    /// is a process-global singleton; without this, state a sibling test class leaves
    /// on it — most importantly a `panel` created by `presentPanelSync` (`dismissPanel`
    /// reuses, never nils, the NSPanel) — contaminates the next class. A leaked panel
    /// with `store != nil`, `dictation == nil` (weak, unset in tests) crashes
    /// `updatePanelContent`'s setup precondition. Call at the top of every QuickCapture
    /// test's setUp.
    func _testReset() {
        panel = nil
        isPanelVisible = false
        forceNewTaskMode = false
        isSubmittingAnswer = false
        lastRefreshedTaskID = nil
        // Nothing is on screen once `panel` is nil, so the rendered identity is nil too. Left
        // over from an earlier test in the same process, an overlay identity made
        // `refreshPanelIfVisible` read "nothing changed" and skip the answer-mode exit —
        // `QuickCaptureControllerCallbackTests` went red by test ORDER (promote 2026-09-11).
        lastRenderedIdentity = nil
        isTaskSelected = false
        selectedTarget = .tasks
        store?.messageQueue._testReset()
        fallbackQueue._testReset()
        store = nil
        dictation = nil
        panelContentBuilder = nil
        formState._testReset()
    }
    #endif
    nonisolated deinit {}
}
