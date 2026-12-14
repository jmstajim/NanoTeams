import AppKit
import SwiftUI

nonisolated extension Notification.Name {
    static let toggleSidebar = Notification.Name("toggleSidebar")
}

// MARK: - Main Layout View

/// Primary navigation structure using NavigationSplitView.
/// Main layout with sidebar navigation.
struct MainLayoutView: View {
    @Environment(NTMSOrchestrator.self) var store
    @Environment(OrchestratorEngineState.self) var engineState
    @Environment(StoreConfiguration.self) var config

    @State private var selectedItem: NavigationItem? = .watchtower
    @State private var isPresentingCommandPalette = false
    @State private var isSidebarVisible = true
    @State private var taskState = TaskManagementState()

    // MARK: - Navigation Item

    enum NavigationItem: Hashable {
        case watchtower
        case autovisor
        case task(Int)
    }

    /// The task the user is actually LOOKING at, for `PrefixCacheReporter.onScreenTaskID`.
    ///
    /// An exhaustive `switch`, never an `if case` chain: this enum gains cases (`.autovisor` is
    /// itself recent), and an `else` arm would silently map a new task-bearing destination to
    /// `nil` — the cache-miss banner would go quiet there with no compile error anywhere.
    static func onScreenTaskID(
        for item: NavigationItem?, autovisorTaskID: Int?
    ) -> Int? {
        switch item {
        case .task(let taskID): taskID
        case .autovisor: autovisorTaskID
        case .watchtower, nil: nil
        }
    }

    /// The selection once the folder's task list changed, or once a task was selected: a task
    /// that is no longer listed was removed — by the person, by an external agent, by the
    /// manager — and the board falls back to the Watchtower instead of a loader waiting for a
    /// task that will never load.
    static func selection(
        _ item: NavigationItem?, afterTaskListChange taskIsListed: (Int) -> Bool
    ) -> NavigationItem? {
        guard case .task(let taskID) = item, !taskIsListed(taskID) else { return item }
        return .watchtower
    }

    // MARK: - Body

    var body: some View {
        // Split from `mainContent` deliberately: the layout's modifier chain had
        // grown past the type-checker's budget, and SwiftUI reports that as a
        // timeout on whichever line the solver gave up at. Two expressions solve
        // independently (CLAUDE.md #10, same failure mode as large array literals).
        mainContent
            .modifier(SidebarToggleShortcut(isSidebarVisible: $isSidebarVisible))
            .modifier(MainWindowMinSizeModifier())
            // Keyed on a revision `Int`, not on the map: an `onChange` key is
            // evaluated on EVERY body pass, and this one used to build a T-entry
            // dictionary over the whole (append-only) task index to answer, in the
            // common case, nothing — `reconcileSeenSet` early-returns while the
            // seen-set is empty, and otherwise does |seenSet| lookups, typically 0–3.
            // The map is read INSIDE the handler, which fires only when a wait fact
            // actually moved.
            .onChange(of: store.taskFacts.waitRevision) { _, _ in
                let newStates = store.taskFacts.waitStateByTaskID
                // Sweep seen flags for ALL tasks (not just the active one) so a
                // backgrounded task that stops waiting re-triggers the dot on its next
                // question. Its own observer, and keyed on the DURABLE wait state rather
                // than `TaskStatus`: recovery parks every waiting step at launch, which a
                // status-keyed sweep read as "answered" and used to wipe the whole
                // persisted set on startup.
                taskState.reconcileSeenSet(
                    waitStates: newStates,
                    workFolderID: store.snapshot?.projection.id
                )
            }
            .onChange(of: activeTaskObservation) { previous, current in
                let viewing = current.map { selectedItem == .task($0.taskID) } ?? false
                let decision = SupervisorSeenPolicy.onChange(
                    previous: previous, current: current, isViewing: viewing)
                applySeen(decision.seen)
                if let taskID = current?.taskID, !decision.dismissQuestionIDs.isEmpty {
                    // The Supervisor is reading this chat right now, so the questions
                    // that just arrived are already seen. Without this, nothing ever
                    // retires a reply that landed in an OPEN chat — and since every
                    // chat-mode turn is an `ask_supervisor` call and the app always
                    // launches on the Watchtower, the inbox re-listed every reply the
                    // user had already read after each restart.
                    dismissSupervisorInputNotifications(
                        for: taskID, questionIDs: decision.dismissQuestionIDs)
                }
            }
    }

    private var mainContent: some View {
        VStack(spacing: 0) {
            SidebarSplitLayout(
                minSidebarWidth: WindowLayout.sidebarMinWidth,
                idealSidebarWidth: WindowLayout.sidebarIdealWidth
            ) {
                if isSidebarVisible {
                    // Custom flat sidebar — replaces NavigationSplitView's native column
                    // (whose vibrancy material can't be removed with a SwiftUI background).
                    // The trailing hairline is NOT drawn here. `SidebarView` draws it, byte for byte
                    // the same rectangle on the same edge, and the scroll indicator's knob now rides
                    // ON that line — so the line and the thing that has to line up with it belong to
                    // one file. Two copies of it stood here until 2026-08-23.
                    SidebarView(taskState: taskState, selectedItem: $selectedItem)
                        .frame(maxHeight: .infinity)
                        .clipped()
                        .background(Colors.surfaceBackground.ignoresSafeArea())
                }

                // Detail in a NavigationStack so detail toolbars / titles still work.
                NavigationStack {
                    detailView
                }
                .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            // tmux-style status bar + keybind footer (sits below ALL panes,
            // including the sidebar — single source of truth for live LLM /
            // run state). Reads model/URL from its own `config` environment so a
            // model switch re-evaluates only the bar, not this whole layout.
            TerminalStatusBar(onOpenCommandPalette: { isPresentingCommandPalette = true })
        }
        .frame(
            minWidth: WindowLayout.mainMinWidth,
            maxWidth: .infinity,
            minHeight: WindowLayout.mainMinHeight,
            maxHeight: .infinity
        )
        .background(Colors.surfacePrimary.ignoresSafeArea())
        .toggleStyle(.terminal)
        .sheet(isPresented: $isPresentingCommandPalette) {
            CommandPaletteView(
                selectedItem: $selectedItem,
                isPresented: $isPresentingCommandPalette
            )
        }
        .background {
            Button("Command Palette") { isPresentingCommandPalette = true }
                .keyboardShortcut("k", modifiers: .command)
                .hidden()
        }
        .errorBanner()
        .onAppear {
            taskState.taskFilter = config.sidebarTaskFilter
            taskState.bind(config: config)
            taskState.loadSeenSet(for: store.snapshot?.projection.id)
        }
        .onChange(of: taskState.taskFilter) { _, newFilter in
            config.sidebarTaskFilter = newFilter
        }
        .onChange(of: store.snapshot?.projection.id) { _, newID in
            // Rehydrate the seen-set mirror on work-folder open/close/switch.
            // Also covers the cold-launch race where `.onAppear` reads
            // `projection.id` as nil and it only becomes non-nil once async
            // bootstrap completes.
            taskState.loadSeenSet(for: newID)
        }
        .onChange(of: store.taskFacts.rowsRevision) { _, _ in
            // A removal that did not come from this window's sidebar — `control_task delete`,
            // the manager's — leaves the selection on the removed id, and the detail would keep
            // its loader up for it.
            let next = Self.selection(selectedItem) { taskID in
                store.taskFacts.summary(for: taskID) != nil
            }
            if next != selectedItem { selectedItem = next }
        }
        .task {
            await store.bootstrapDefaultStorageIfNeeded()
            // No `FilePickerWarmup.warmup()` here: creating the NSOpenPanel holds the main
            // thread ≈0.5 s, and at launch that landed on the board's first frames (measured
            // 2026-09-15, a 516 ms hitch). The composer's `+` warms it on first hover instead.
        }
        .onReceive(NotificationCenter.default.publisher(for: .navigateToWatchtower)) { _ in
            selectedItem = .watchtower
        }
        .onReceive(NotificationCenter.default.publisher(for: .navigateToActiveTask)) { _ in
            if let task = store.activeTask { selectedItem = .task(task.id) }
        }
        .onReceive(NotificationCenter.default.publisher(for: .navigateToAutovisor)) { _ in
            selectedItem = .autovisor
        }
        .onReceive(NotificationCenter.default.publisher(for: .startRun)) { _ in
            if let taskID = store.activeTaskID { Task { await store.startRun(taskID: taskID) } }
        }
        .onReceive(NotificationCenter.default.publisher(for: .pauseRun)) { _ in
            if let taskID = store.activeTaskID { Task { await store.pauseRun(taskID: taskID) } }
        }
        .onReceive(NotificationCenter.default.publisher(for: .resumeRun)) { _ in
            if let taskID = store.activeTaskID { Task { await store.resumeRun(taskID: taskID) } }
        }
        .onChange(of: selectedItem, initial: true) { _, newValue in
            // What the user is actually LOOKING at, which `store.activeTaskID` is not: that is
            // "last task ever opened", it is never reset to nil, and opening the Autovisor pane
            // calls `switchTask(to:)`. Without this mirror a manager waking every 60 s would
            // banner about its own cache misses while the user sits on the Watchtower.
            store.prefixCacheReporter.onScreenTaskID = Self.onScreenTaskID(
                for: newValue, autovisorTaskID: store.autovisorTaskID)
        }
        .onChange(of: selectedItem) { _, newValue in
            // Deliberately a SECOND observer of the same key, not a merge candidate. The mirror
            // above needs `initial: true` (the first run the user watches must be able to
            // banner); giving THIS block an initial fire would run `switchTask` /
            // `markSupervisorInputSeen` / `.scrollFeedToBottom` once at launch. Merging would
            // therefore need an "is this the initial call" guard around half the closure — more
            // state than the second observer costs.
            //
            // A selection of a task the folder no longer lists — a palette row or a banner taken
            // a moment before someone else removed it — goes where the list-change observer
            // above sends it: the switch to it does nothing (D-M18), and nothing else would move
            // the loader, since the list already changed before the selection did.
            let listed = Self.selection(newValue) { taskID in store.taskFacts.summary(for: taskID) != nil }
            if listed != newValue {
                selectedItem = listed
                return
            }
            if case .task(let taskID) = newValue {
                Task {
                    await store.switchTask(to: taskID)
                    // Opening a task retires ALL of its banners, as before. The seen
                    // flag goes through the policy so opening a QUIET task clears it
                    // instead of freezing it — a frozen flag survives the sweep (which
                    // only clears non-waiting tasks) and would swallow the dot on that
                    // task's next question.
                    autoDismissNotifications(for: taskID)
                    let opened = store.loadedTask(taskID)
                    applySeen(SupervisorSeenPolicy.onOpen(
                        taskID: taskID,
                        questionIDs: opened?.activeSupervisorQuestionIDs ?? [],
                        isWaiting: opened?.hasPendingSupervisorInput ?? false))
                    QuickCaptureController.shared.refreshPanelIfVisible(explicitTaskNavigation: true)
                }
                QuickCaptureController.shared.isTaskSelected = true
                NotificationCenter.default.post(name: .scrollFeedToBottom, object: nil)
            } else {
                QuickCaptureController.shared.isTaskSelected = false
                QuickCaptureController.shared.refreshPanelIfVisible()
            }
        }
        .onChange(of: activeTaskDerivedStatus) { _, _ in
            // Panel refresh only. The seen/dismiss decision moved to the observer
            // below, which watches the QUESTIONS rather than the coarse status —
            // this one still has to fire on every status change for Quick Capture.
            QuickCaptureController.shared.refreshPanelIfVisible()
        }
        .modifier(RunStartPanelRefresh(initializingRunTaskIDs: engineState.initializingRunTaskIDs))
        .modifier(WaitingQuestionsPanelRefresh(waitingStepIDs: activeTaskWaitingStepIDs))
        .onChange(of: engineState.taskEngineStates) {
            // Refreshes the panel + drives queue flush. The controller owns both concerns
            // so the wiring is testable without mounting the view.
            //
            // The Autovisor event-wake that used to ride here moved to the orchestrator's
            // own `engine.onStateChanged` (`NTMSOrchestrator+EngineManagement`), and the
            // engine-less generation-failure case to its own site. A manager whose whole
            // purpose is running unattended cannot have its wake live in a view that does
            // not exist while the main window is closed.
            QuickCaptureController.shared.handleEngineStateChanged()
        }
        .onChange(of: store.activeTask?.closedAt) { _, newValue in
            QuickCaptureController.shared.handleActiveTaskClosedAtChanged(
                newValue: newValue, taskID: store.activeTaskID
            )
        }
        .modelResidencyHooks(store: store)
    }

    /// Derived status from the index projection (updated on every mutateTask), not
    /// stored `task.status` — CLAUDE.md #36 names this property as the reference
    /// implementation of that distinction.
    ///
    /// An O(1) lookup now: this was a linear scan of the whole index evaluated as
    /// an `onChange` KEY, i.e. on every body pass. Usually O(1) in effect (the
    /// active row sits first, since the index is `updatedAt`-descending and the
    /// row was just written) — but `activeTaskID` is the last task ever opened and
    /// is never reset to nil, so with the user parked on the Watchtower and other
    /// tasks churning, the row sinks toward the tail.
    private var activeTaskDerivedStatus: TaskStatus? {
        guard let taskID = store.activeTaskID else { return nil }
        return store.taskFacts.statusByTaskID[taskID]
    }

    /// The steps of the active task waiting for an answer right now — the panel's rebuild key.
    ///
    /// Nothing else fires when a SECOND question parks. `activeTaskDerivedStatus` does not move
    /// (the task was already waiting), and `activeTaskObservation` keys on
    /// `activeSupervisorQuestionID`s, which an escalation park does not have — so the panel's
    /// chip row could stay one chip long while two roles waited, which is the whole state the
    /// row exists for. The SET rather than a count, because one question answered and another
    /// parked in the same tick leaves the count unchanged.
    ///
    /// The Autovisor is NOT excluded here (unlike `activeTaskObservation`, which serves the
    /// seen policy): its `wait_for_events` park reaches the panel like any other question, and a
    /// panel that will not rebuild for it is a panel showing a stale one.
    private var activeTaskWaitingStepIDs: [String] {
        guard let taskID = store.activeTaskID, let task = store.loadedTask(taskID) else { return [] }
        return SupervisorQuestionInbox.waitingStepIDs(in: task)
    }

    /// The active task's live question identities, for `SupervisorSeenPolicy`.
    ///
    /// Excludes the Autovisor: its manager parks on `wait_for_events`, which is an
    /// `ask_supervisor` call like any other, so viewing that pane would otherwise
    /// churn the policy for a question no human was asked.
    private var activeTaskObservation: SupervisorSeenPolicy.Observation? {
        guard let taskID = store.activeTaskID, taskID != store.autovisorTaskID else { return nil }
        guard let task = store.loadedTask(taskID) else { return nil }
        return SupervisorSeenPolicy.Observation(
            taskID: taskID,
            questionIDs: task.activeSupervisorQuestionIDs,
            isWaiting: task.hasPendingSupervisorInput)
    }

    // MARK: - Seen / Dismiss

    private func applySeen(_ action: SupervisorSeenPolicy.SeenAction) {
        switch action {
        case .mark(let taskID):  taskState.markSupervisorInputSeen(taskID: taskID)
        case .clear(let taskID): taskState.unmarkSupervisorInputSeen(taskID: taskID)
        case .none:              break
        }
    }

    /// Dismisses all Watchtower notifications from the opened task.
    private func autoDismissNotifications(for taskID: Int) {
        dismissNotifications(for: taskID) { _ in true }
    }

    /// Retires only the `.supervisorInput` banners naming the given questions.
    ///
    /// Narrow on purpose: this fires while the Supervisor is READING a chat, and
    /// "dismiss everything for this task" would also silently swallow a `.failed` or
    /// `.acceptance` banner they have not looked at.
    private func dismissSupervisorInputNotifications(for taskID: Int, questionIDs: Set<UUID>) {
        dismissNotifications(for: taskID) { type in
            guard case .supervisorInput(_, _, _, let toolCallID, _) = type,
                  let toolCallID else { return false }
            return questionIDs.contains(toolCallID)
        }
    }

    private func dismissNotifications(
        for taskID: Int,
        matching predicate: (WatchtowerNotificationType) -> Bool
    ) {
        guard let workFolderID = store.snapshot?.projection.id,
              let task = store.loadedTask(taskID) else { return }
        let notifications = WatchtowerInboxBuilder.build(
            [.init(task: task, teamRoles: store.resolvedTeam(for: task).roles)],
            bashApprovals: Array(store.bashApprovalRequests.values),
            mcpApprovals: Array(store.mcpApprovalRequests.values),
            macOSApprovals: Array(store.macOSApprovalRequests.values)
        )
        for notification in notifications where predicate(notification.type) {
            config.dismissNotification(workFolderID: workFolderID, key: notification.dismissKey)
        }
    }

    // MARK: - Detail View

    @ViewBuilder
    private var detailView: some View {
        switch selectedItem {
        case .watchtower, .none:
            @Bindable var config = config
            WatchtowerView(taskState: taskState, navigationSelection: $selectedItem, clearedUpToDate: $config.timelineClearedUpToDate)
        case .autovisor:
            autovisorDetail
        case .task(let id):
            if store.activeTask?.id == id {
                TeamBoardView(workFolder: store.workFolder)
                    .id(id)
            } else {
                NTMSLoader(.large)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(NTMSBackground())
                    .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
                    .task { await store.switchTask(to: id) }
            }
        }
    }

    /// The Autovisor destination, routed by `store.autovisorDetailPane` — the rule the
    /// sidebar's "Open Setup" / "Open Chat" label reads too.
    ///
    /// • **Setup** (driver, goal, Enable) whenever the Autovisor is off, for both drivers:
    ///   the driver is chosen there. A disabled manager keeps its task, so without that
    ///   rule this would render a chat nothing can drive, with no visible way to turn it
    ///   back on.
    /// • **External agent** — `ExternalAutovisorPane` while an enabled agent drives.
    /// • **Manager chat** — its hidden task rendered through the standard TeamBoard
    ///   (switchTask makes it active; the sidebar still hides it). On enable,
    ///   `setAutovisorEnabled(true)` creates/re-enables the manager; the next body
    ///   evaluation lands here, prior conversation intact.
    @ViewBuilder
    private var autovisorDetail: some View {
        switch store.autovisorDetailPane {
        case .setup:
            AutovisorSetupView()
        case .externalAgent:
            ExternalAutovisorPane(selectedItem: $selectedItem)
        case .managerChat(let id):
            if store.activeTask?.id == id {
                TeamBoardView(workFolder: store.workFolder).id(id)
            } else {
                NTMSLoader(.large)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(NTMSBackground())
                    .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
                    .task { await store.switchTask(to: id) }
            }
        }
    }
}

// MARK: - Previews

#Preview("Full Window — Watchtower (All Clear, Dark)") {
    PreviewMainWindowHost(
        scenario: .watchtowerAllClear,
        theme: .terminal,
        width: 980,
        height: 720
    )
}

#Preview("Full Window — Watchtower (Needs You, Blush)") {
    PreviewMainWindowHost(
        scenario: .watchtowerNeedsYou,
        theme: .blush,
        width: 980,
        height: 720
    )
}

#Preview("Full Window — Watchtower (760×700 Narrow, Blush)") {
    PreviewMainWindowHost(
        scenario: .watchtowerNeedsYou,
        theme: .blush,
        width: WindowLayout.mainDefaultWidth,
        height: WindowLayout.mainDefaultHeight
    )
}

#Preview("Full Window — Team Board (Split, Dark)") {
    PreviewMainWindowHost(
        scenario: .teamBoardSplit,
        theme: .terminal,
        selectsActiveTask: true,
        width: 1040,
        height: 720
    )
}

#Preview("Full Window — Team Board (Split, Blush)") {
    PreviewMainWindowHost(
        scenario: .teamBoardSplit,
        theme: .blush,
        selectsActiveTask: true,
        width: 1040,
        height: 720
    )
}

#Preview("Min Width (440pt) — Team Board (Blush)") {
    PreviewMainWindowHost(
        scenario: .teamBoardSplit,
        theme: .blush,
        selectsActiveTask: true,
        width: WindowLayout.mainMinWidth,
        height: 820
    )
}

#Preview("Min Width (440pt) — Team Board (Dark)") {
    PreviewMainWindowHost(
        scenario: .teamBoardSplit,
        theme: .terminal,
        selectsActiveTask: true,
        width: WindowLayout.mainMinWidth,
        height: 820
    )
}

#Preview("Min Width (440pt) — Watchtower (Blush)") {
    PreviewMainWindowHost(
        scenario: .watchtowerAllClear,
        theme: .blush,
        width: WindowLayout.mainMinWidth,
        height: 820
    )
}

#Preview("Min Width (440pt) — Watchtower (Dark)") {
    PreviewMainWindowHost(
        scenario: .watchtowerNeedsYou,
        theme: .terminal,
        width: WindowLayout.mainMinWidth,
        height: 820
    )
}

#Preview("Empty — Cold Launch") {
    @Previewable @State var store = PreviewStore.make()
    MainLayoutView()
        .environment(store)
        .environment(store.contextFill)
        .environment(store.engineState)
        .environment(store.configuration)
        .environment(store.streamingPreviewManager)
        .environment(FolderAccessManager())
        .environment(AppUpdateState(config: store.configuration))
        .environment(LLMStatusMonitor())
        .environment(PreviewStore.catalog())
        .environment(PreviewStore.embeddingCatalog())
        .environment(DictationService())
        .fontDesign(.monospaced)
        .tint(Colors.accent)
        .frame(width: 1000, height: 700)
}

// MARK: - Run Start Panel Refresh

/// Re-resolves the Quick Capture mode when a task's run start begins or ends, so the
/// panel shows `Initializing…` for exactly as long as the phase lasts.
///
/// A `ViewModifier` rather than one more `.onChange` on `mainContent`: that chain is
/// already at the type-checker's limit and adding a link to it fails the build with
/// "unable to type-check this expression in reasonable time" (CLAUDE.md #10 is the same
/// limit met from the other side, in array literals). Extracting the observer keeps the
/// wiring where it is legible instead of splitting `mainContent` arbitrarily.
///
/// Panel refresh ONLY — deliberately not `handleEngineStateChanged()`, which also drives
/// the queued-message flush. A flush targets a running step, and during a run start there
/// is none; the transition to `.running` fires that observer on its own, which is where
/// the flush belongs.
/// Rebuilds the panel when the SET of questions waiting on the active task changes.
///
/// A `ViewModifier` and not an inline `.onChange`: `MainLayoutView` sits at the Swift
/// type-checker's budget, which is why `RunStartPanelRefresh` beside it exists at all, and
/// SwiftUI reports the overflow as a timeout on whichever line the solver gave up at
/// (CLAUDE.md #10).
private struct WaitingQuestionsPanelRefresh: ViewModifier {
    let waitingStepIDs: [String]

    func body(content: Content) -> some View {
        content.onChange(of: waitingStepIDs) {
            QuickCaptureController.shared.refreshPanelIfVisible()
        }
    }
}

private struct RunStartPanelRefresh: ViewModifier {
    let initializingRunTaskIDs: Set<Int>

    func body(content: Content) -> some View {
        content.onChange(of: initializingRunTaskIDs) {
            QuickCaptureController.shared.refreshPanelIfVisible()
        }
    }
}

/// Wires `⌃⌘S` and `.toggleSidebar` notifications to `MainLayoutView`'s custom sidebar
/// visibility without extending `mainContent`'s type-checker-bound modifier chain.
private struct SidebarToggleShortcut: ViewModifier {
    @Binding var isSidebarVisible: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .background {
                Button("Toggle Sidebar") {
                    toggle()
                }
                .keyboardShortcut("s", modifiers: [.command, .control])
                .hidden()
            }
            .onReceive(NotificationCenter.default.publisher(for: .toggleSidebar)) { _ in
                toggle()
            }
    }

    private func toggle() {
        withAnimation(reduceMotion ? nil : Animations.quick) {
            isSidebarVisible.toggle()
        }
    }
}

/// Pins the main window's `NSWindow.contentMinSize` to `WindowLayout.mainMinWidth × mainMinHeight`
/// and clamps any restored narrower session frame up to the minimum on attach.
private struct MainWindowMinSizeModifier: ViewModifier {
    func body(content: Content) -> some View {
        content.background(
            WindowMinSizeEnforcer(
                minSize: NSSize(
                    width: WindowLayout.mainMinWidth,
                    height: WindowLayout.mainMinHeight
                )
            )
        )
    }
}

/// Invisible `NSViewRepresentable` that enforces `NSWindow.contentMinSize` on the
/// hosting AppKit window and grows any restored frame that is smaller than `minSize`.
struct WindowMinSizeEnforcer: NSViewRepresentable {
    let minSize: NSSize

    func makeNSView(context: Context) -> EnforcerView {
        let view = EnforcerView()
        view.minSize = minSize
        return view
    }

    func updateNSView(_ nsView: EnforcerView, context: Context) {
        nsView.minSize = minSize
        nsView.applyIfAttached()
    }

    /// Pure lower-bound clamp for restored window content dimensions.
    nonisolated static func clampedContentSize(_ size: NSSize, minSize: NSSize) -> NSSize {
        NSSize(
            width: max(size.width, minSize.width),
            height: max(size.height, minSize.height)
        )
    }

    /// Applies `contentMinSize` to `window` and expands its frame if the restored content
    /// size is narrower or shorter than `minSize`, preserving the window's top-left corner.
    static func applyMinimumSize(to window: NSWindow, minSize: NSSize) {
        if window.contentMinSize != minSize {
            window.contentMinSize = minSize
        }
        let currentContent = window.contentRect(forFrameRect: window.frame).size
        let clamped = clampedContentSize(currentContent, minSize: minSize)
        if clamped.width > currentContent.width + 0.5 || clamped.height > currentContent.height + 0.5 {
            var newFrame = window.frameRect(forContentRect: NSRect(origin: .zero, size: clamped))
            newFrame.origin.x = window.frame.origin.x
            newFrame.origin.y = window.frame.maxY - newFrame.height
            window.setFrame(newFrame, display: true)
        }
    }

    final class EnforcerView: NSView {
        var minSize: NSSize = .zero

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            applyIfAttached()
        }

        func applyIfAttached() {
            guard let window else { return }
            WindowMinSizeEnforcer.applyMinimumSize(to: window, minSize: minSize)
        }
    }
}

/// Horizontal split for the custom flat sidebar + detail pane.
///
/// Gives the sidebar its full `idealSidebarWidth` whenever the detail pane fits beside it,
/// then compresses the sidebar smoothly down to `minSidebarWidth` before the window hits
/// its minimum width (avoiding `HStack`'s 50/50 split that crowds the detail pane). When
/// the sidebar is collapsed (single subview), the detail pane occupies the full width with
/// zero sidebar floor.
struct SidebarSplitLayout: Layout {
    let minSidebarWidth: CGFloat
    let idealSidebarWidth: CGFloat

    /// Partitions `totalWidth` strictly into `sidebar + detail == max(0, totalWidth)` so
    /// neither pane ever overflows the window bounds.
    nonisolated static func columnWidths(
        totalWidth: CGFloat,
        hasSidebar: Bool,
        minSidebarWidth: CGFloat,
        idealSidebarWidth: CGFloat,
        detailMinWidth: CGFloat
    ) -> (sidebar: CGFloat, detail: CGFloat) {
        let safeTotal = totalWidth.isFinite ? max(0, totalWidth) : 0
        guard hasSidebar else { return (0, safeTotal) }
        let safeDetailMin = detailMinWidth.isFinite ? max(0, detailMinWidth) : 0
        let detailFloor = max(safeDetailMin, WindowLayout.mainMinWidth - minSidebarWidth)
        let sidebarWidth = min(
            safeTotal,
            min(idealSidebarWidth, max(minSidebarWidth, safeTotal - detailFloor))
        )
        return (sidebarWidth, max(0, safeTotal - sidebarWidth))
    }

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGSize {
        guard let first = subviews.first else { return .zero }
        let hasSidebar = subviews.count >= 2
        let detail = hasSidebar ? subviews[1] : first
        let sidebarMin: CGFloat = hasSidebar ? minSidebarWidth : 0
        let sidebarIdeal: CGFloat = hasSidebar ? idealSidebarWidth : 0

        if let proposedWidth = proposal.width {
            let resolvedWidth: CGFloat
            if !proposedWidth.isFinite {
                resolvedWidth = proposedWidth
            } else if proposedWidth <= 0 {
                // Report only the sidebar floor on minimum-size probes so
                // `MainLayoutView`'s `.frame(minWidth: WindowLayout.mainMinWidth)`
                // stays the single authoritative window minimum width.
                resolvedWidth = sidebarMin
            } else {
                // Never exceed a concrete positive width proposal — returning wider
                // than the window makes SwiftUI center-overflow both left & right edges.
                resolvedWidth = proposedWidth
            }
            let resolvedHeight: CGFloat
            if let proposedHeight = proposal.height {
                resolvedHeight = proposedHeight
            } else {
                let detailSize = detail.sizeThatFits(
                    ProposedViewSize(width: max(0, resolvedWidth - sidebarIdeal), height: nil)
                )
                resolvedHeight = detailSize.height
            }
            return CGSize(width: resolvedWidth, height: resolvedHeight)
        }
        let detailIdeal = detail.sizeThatFits(.unspecified)
        return CGSize(
            width: sidebarIdeal + detailIdeal.width,
            height: proposal.height ?? detailIdeal.height
        )
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        guard let first = subviews.first else { return }
        guard subviews.count >= 2 else {
            first.place(
                at: bounds.origin,
                anchor: .topLeading,
                proposal: ProposedViewSize(width: bounds.width, height: bounds.height)
            )
            return
        }
        let sidebar = first
        let detail = subviews[1]
        let detailMin = detail.sizeThatFits(
            ProposedViewSize(width: 0, height: bounds.height)
        ).width
        let widths = Self.columnWidths(
            totalWidth: bounds.width,
            hasSidebar: true,
            minSidebarWidth: minSidebarWidth,
            idealSidebarWidth: idealSidebarWidth,
            detailMinWidth: detailMin
        )

        sidebar.place(
            at: bounds.origin,
            anchor: .topLeading,
            proposal: ProposedViewSize(width: widths.sidebar, height: bounds.height)
        )
        detail.place(
            at: CGPoint(x: bounds.minX + widths.sidebar, y: bounds.minY),
            anchor: .topLeading,
            proposal: ProposedViewSize(width: widths.detail, height: bounds.height)
        )
    }
}
