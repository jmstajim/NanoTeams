import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// Full sidebar for MainLayoutView — bold navigation hierarchy.
///
/// Split across extension files:
/// - `SidebarProjectCards.swift` — project info card, default storage card
/// - `SidebarComponents.swift` — SidebarTaskRow, SidebarFilterButton, TaskFilterEmptyState, footer
struct SidebarView: View {
    @Bindable var taskState: TaskManagementState
    @Binding var selectedItem: MainLayoutView.NavigationItem?

    @Environment(NTMSOrchestrator.self) var store
    @Environment(OrchestratorEngineState.self) var engineState
    @Environment(\.openWindow) var openWindow
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    // Note: isPresentingFolderPicker and recentProjects are intentionally
    // internal — accessed from SidebarWorkFolderCards.swift.
    @State var isPresentingFolderPicker = false
    @State private var showCloseProjectConfirmation = false
    @State private var showDeleteManagerConfirmation = false
    @State var recentProjects: [URL] = []
    @State private var isWatchtowerHovered = false
    @State private var isAutovisorHovered = false
    @State private var isSearchButtonHovered = false
    @State private var isNewTaskHovered = false
    @FocusState private var isSearchFieldFocused: Bool

    // MARK: - Body

    var body: some View {
        // Computed ONCE per body pass and threaded down. Both used to be computed
        // PROPERTIES, which SwiftUI re-evaluates at every reference — measured 9
        // references per pass (`tasksHeader`, 4× inside `ForEach(TaskFilter.allCases)`
        // in `filterChips`, `expandedSearchField`, and 3× in `taskList`). Each
        // evaluation rebuilt the whole `SidebarTaskItem` array from `tasksIndex`, and
        // this view is always mounted and reads `store.snapshot` — so the pass ran on
        // every `mutateTask`, i.e. on every LLM message. Since 2026-09-03 the array is
        // ALSO memoised on `TaskFactsProjection.rowsRevision`, `store.autovisorTaskID`
        // (the second input of `TaskService.taskSummaries`) and the four view-side inputs
        // (seen / bash / engine states / initializing) — `TaskManagementState.sidebarRows`
        // — so a hit is a key compare. Honest scope: the body still re-runs per `mutateTask` through its
        // other `store.snapshot` roots (`autovisorTaskID`, `workFolder`, the
        // `onChange(of: store.snapshot?.projection.id)` key) and through
        // `taskFacts.updatedAtByTaskID`, which every row reads and every `mutateTask`
        // writes. A hit skips the index walk and the row build; `filteredTasks` and
        // `filterCounts` still run Θ(T) over the cached value-type array — the memo removes
        // the expensive part of the pass, it does not reduce the pass count.
        let tasks = allTasks
        let visibleTasks = taskState.filteredTasks(from: tasks)
        taskList(visibleTasks)
            .safeAreaInset(edge: .top) {
                VStack(spacing: 0) {
                    // Watchtower — primary nav (full-width flat row)
                    watchtowerButton

                    // Autovisor — full-width flat nav row, shown only while enabled.
                    // Sits directly under Watchtower so the two top-level nav
                    // surfaces cluster together above the work-folder context block.
                    if let info = autovisorInfo {
                        autovisorButton(info)
                    }

                    TerminalDivider()

                    // Work folder — flat full-width DS block
                    if let folder = store.workFolderURL {
                        if store.hasRealWorkFolder {
                            projectInfoCard(folder: folder)
                        } else {
                            defaultStorageCard
                        }
                    }

                    // Tasks section header
                    tasksHeader(tasks)
                        .padding(.horizontal, Spacing.small)
                        .padding(.top, Spacing.small)
                        .padding(.bottom, Spacing.xs)

                    if !tasks.isEmpty || taskState.taskFilter != .all || taskState.isSearchExpanded {
                        taskFilterRow(tasks, visibleTasks)
                            .padding(.horizontal, Spacing.small)
                    }

                    TerminalDivider()
                }
                .background(Colors.surfaceBackground)
            }
            // Flat DS sidebar — fill the whole L0 rail column with `surfaceBackground`
            // and draw the 1pt right hairline border.
            .background(Colors.surfaceBackground.ignoresSafeArea())
            .overlay(alignment: .trailing) {
                Rectangle()
                    .fill(Colors.borderSubtle.opacity(0.55))
                    .frame(width: Spacing.hairline)
                    .ignoresSafeArea()
            }
            .confirmationDialog(
                "Remove Task?",
                isPresented: $taskState.isShowingDeleteConfirmation,
                titleVisibility: .visible
            ) {
                Button("Remove", role: .destructive) {
                    // Snapshot synchronously, defer only the I/O — see the
                    // "Confirming a dialog" note in `TaskManagementState`.
                    guard let pending = taskState.takePendingDelete(store: store) else { return }
                    Task {
                        await taskState.applyDelete(pending, store: store)
                        if pending.wasActive { selectedItem = .watchtower }
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This will permanently remove the task and all its runs. This action cannot be undone.")
            }
            .alert("Rename Task", isPresented: .init(
                get: { taskState.taskToRename != nil },
                set: { if !$0 { taskState.cancelRename() } }
            )) {
                // ds:allow-custom-input native .alert accessory — SwiftUI owns this field's chrome
                TextField("Task name", text: $taskState.renameText)
                Button("Rename") {
                    // The `isPresented` setter below runs `cancelRename()` in this
                    // same turn, so the payload must be taken before any actor hop.
                    guard let pending = taskState.takePendingRename() else { return }
                    Task { await store.updateTaskTitle(id: pending.taskID, title: pending.title) }
                }
                Button("Cancel", role: .cancel) { taskState.cancelRename() }
            }
            .confirmationDialog(
                "Close Work Folder?",
                isPresented: $showCloseProjectConfirmation,
                titleVisibility: .visible
            ) {
                Button("Close Work Folder", role: .destructive) {
                    Task { await store.closeProject() }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Tasks are currently running. Closing the work folder will stop all active tasks.")
            }
            .confirmationDialog(
                "Delete Autovisor?",
                isPresented: $showDeleteManagerConfirmation,
                titleVisibility: .visible
            ) {
                Button("Delete", role: .destructive) {
                    Task {
                        let wasAutovisorSelected = (selectedItem == .autovisor)
                        await store.deleteAutovisor()
                        if wasAutovisorSelected { selectedItem = .watchtower }
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This removes the Autovisor and its history, and turns the feature off. You can re-enable it later in Settings → Autovisor.")
            }
            .fileImporter(
                isPresented: $isPresentingFolderPicker,
                allowedContentTypes: [.folder],
                allowsMultipleSelection: false
            ) { result in
                if case .success(let urls) = result, let url = urls.first {
                    Task { await store.openWorkFolder(url) }
                }
            }
            .onAppear {
                refreshRecentProjects()
            }
            // The URL flips when an open's read returns — on success and on failure alike, before
            // either outcome is applied — so it says which folder was ASKED for, not which one
            // loaded. Cancelling a generation is right on that signal — it belongs to the folder
            // being left either way.
            .onChange(of: store.workFolderURL) { _, _ in
                store.cancelWorkFolderContextGeneration()
            }
            // Recents, by contrast, must only ever record a folder that actually opened. The
            // snapshot's folder id changes on `apply` (success) and goes nil on the failure
            // path's `discardWorkFolderState`, so it is the outcome signal the URL is not.
            // Keyed here rather than in the orchestrator because `NSDocumentController` is
            // AppKit; the paired `lastOpenedWorkFolderPath` write moved into `openWorkFolder`,
            // which is the only place that knows the open succeeded.
            .onChange(of: store.snapshot?.projection.id) { _, newValue in
                guard newValue != nil, let url = store.workFolderURL, store.hasRealWorkFolder
                else { return }
                NSDocumentController.shared.noteNewRecentDocumentURL(url)
                refreshRecentProjects()
            }
            .onReceive(NotificationCenter.default.publisher(for: .openProject)) { _ in
                isPresentingFolderPicker = true
            }
            .onReceive(NotificationCenter.default.publisher(for: .closeProject)) { _ in
                handleCloseProject()
            }
            .onReceive(NotificationCenter.default.publisher(for: .createNewTask)) { _ in
                QuickCaptureController.shared.showNewTask()
            }
    }

    // MARK: - Task Data

    private var allTasks: [SidebarTaskItem] {
        taskState.sidebarRows(store: store, engineState: engineState)
    }

    /// Live state for the Autovisor nav entry (resolution delegated to
    /// `SidebarViewLogic.resolveManagerRowInfo`). `nil` (entry hidden) ONLY when
    /// there's no real work folder — Autovisor is folder-scoped and refuses to
    /// enable in default storage. In a folder the row is always visible:
    /// configured → routes to the chat; unconfigured → routes to the first-time
    /// setup pane (`AutovisorSetupView`).
    private var autovisorInfo: SidebarViewLogic.ManagerRowInfo? {
        let settings = store.workFolder?.settings
        let isExternal = settings?.autovisorDriver == .externalAgent
        let isManagerActive = isExternal
            ? (settings?.autovisorEnabled == true)
            : (store.autovisorTaskID != nil && settings?.autovisorEnabled == true)
        let state = isExternal ? nil : store.autovisorTaskID.flatMap { engineState.taskEngineStates[$0] }
        return SidebarViewLogic.resolveManagerRowInfo(
            hasWorkFolder: store.hasRealWorkFolder,
            isManagerActive: isManagerActive,
            engineState: state,
            isIdleParked: store.autovisorIsIdleParked
        )
    }

    // MARK: - Watchtower Button

    private var watchtowerButton: some View {
        Button {
            selectedItem = .watchtower
        } label: {
            terminalNavRowContent(
                icon: "binoculars",
                title: "watchtower",
                accessibilityName: "Watchtower",
                isSelected: selectedItem == .watchtower,
                status: .none
            )
            .frame(maxWidth: .infinity, alignment: .leading)
            .terminalNavRowLabelInset()
        }
        .buttonStyle(.plain)
        .terminalNavRowChrome(
            isSelected: selectedItem == .watchtower,
            isHovered: isWatchtowerHovered
        )
        .onHover { isWatchtowerHovered = $0 }
        .accessibilityHint("Observe team activity and take quick actions")
    }

    /// Live state for a terminal nav-row's trailing indicator.
    /// `none` keeps the trailing edge empty (no ambient noise); `working` and
    /// `needsInput` render a glyph + uppercase-mono label per the design's tmux
    /// pane-status pattern.
    private enum NavRowStatus: Equatable {
        case none
        case working
        case needsInput
    }

    /// Inner content of a terminal nav row: leading SF Symbol anchor + lowercase
    /// mono identity (CLI namespace style) + tmux-style trailing status badge.
    /// The icon telegraphs "navigable destination" — without it, the lowercase
    /// title visually competes with the uppercase section headers below
    /// (`WORK FOLDER`, `TASKS`) and reads as a label, not a button. Wrapped by
    /// `terminalNavRowChrome` to add the inset squircle accentTint fill on
    /// selection and hover fill. Splitting content from chrome lets the Autovisor
    /// row include a trailing ⋯ Menu inside the same selection envelope without
    /// double-painting the fill.
    private func terminalNavRowContent(
        icon: String,
        title: String,
        accessibilityName: String,
        isSelected: Bool,
        status: NavRowStatus
    ) -> some View {
        HStack(spacing: Spacing.xsPlus) {
            Image(systemName: icon)
                // Fixed-width slot keeps title baseline aligned across rows
                // even when icons have different intrinsic widths.
                .font(Typography.termSm)
                .foregroundStyle(isSelected ? Colors.accent : Colors.textSecondary)
                .frame(width: 16, alignment: .center)
                .accessibilityHidden(true)
            Text(title)
                // Fixed weight across selected / unselected so the cell
                // doesn't reflow on selection.
                .font(Typography.termBase.weight(.medium))
                .foregroundStyle(isSelected ? Colors.textPrimary : Colors.textSecondary)
                .lineLimit(1)
                .accessibilityLabel(accessibilityName)
            Spacer(minLength: Spacing.xs)
            navStatusIndicator(for: status)
        }
    }

    /// Trailing status badge for `terminalNavRow`. `NTMSLoader` carries
    /// motion (mid-stream LLM work); the `◆` glyph + `WAITING` label calls out
    /// human-blocking states without re-using the accent color (warning hue).
    @ViewBuilder
    private func navStatusIndicator(for status: NavRowStatus) -> some View {
        switch status {
        case .none:
            EmptyView()
        case .working:
            HStack(spacing: Spacing.xs) {
                NTMSLoader(font: Typography.termXs, color: Colors.info, allowGlitch: false)
                Text("WORKING")
                    .font(Typography.termXs)
                    .lineLimit(1)
                    .tracking(Typography.labelTracking)
                    .foregroundStyle(Colors.info)
            }
            // Breathing room so the label doesn't butt against a trailing ⋯ menu.
            .padding(.trailing, Spacing.xs)
            .accessibilityLabel("Working")
        case .needsInput:
            HStack(spacing: Spacing.xs) {
                Text(TerminalGlyph.review)
                    .font(Typography.termXs)
                    .lineLimit(1)
                    .foregroundStyle(Colors.warning)
                Text("WAITING")
                    .font(Typography.termXs)
                    .lineLimit(1)
                    .tracking(Typography.labelTracking)
                    .foregroundStyle(Colors.warning)
            }
            .padding(.trailing, Spacing.xs)
            .accessibilityLabel("Waiting on Supervisor input")
        }
    }

    // MARK: - Tasks Header & Search

    private func tasksHeader(_ tasks: [SidebarTaskItem]) -> some View {
        HStack(spacing: Spacing.xs) {
            HStack(spacing: Spacing.xsPlus) {
                Text("TASKS")
                    .font(Typography.termXs.weight(.semibold))
                    .tracking(Typography.labelTracking)
                    .foregroundStyle(Colors.textSecondary)
                    .lineLimit(1)
                    .fixedSize()
                Text("\(tasks.count)")
                    .font(Typography.termXs.weight(.medium))
                    .lineLimit(1)
                    .foregroundStyle(Colors.textSecondary)
                    .monospacedDigit()
                    .fixedSize()
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Tasks, \(tasks.count)")
            .accessibilityAddTraits(.isHeader)
            Spacer(minLength: Spacing.xs)
            if !tasks.isEmpty || taskState.isSearchExpanded {
                searchToggleButton
            }
            Button { QuickCaptureController.shared.showNewTask() } label: {
                Image(systemName: "plus")
                    .font(Typography.termXs.weight(.medium))
                    .foregroundStyle(isNewTaskHovered ? Colors.textPrimary : Colors.textSecondary)
                    .frame(width: 20, height: 20)
                    .background(
                        isNewTaskHovered ? Colors.surfaceHover : Colors.surfaceCard,
                        ignoresSafeAreaEdges: []
                    )
                    .overlay(
                        Rectangle()
                            .strokeBorder(
                                isNewTaskHovered ? Colors.borderStrong : Colors.borderSubtle,
                                lineWidth: Spacing.hairline
                            )
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { isNewTaskHovered = $0 }
            .accessibilityLabel("New Task")
            .help("Create new task (⌘N)")
        }
    }

    private func taskFilterRow(
        _ tasks: [SidebarTaskItem], _ visibleTasks: [SidebarTaskItem]
    ) -> some View {
        ZStack {
            if taskState.isSearchExpanded {
                expandedSearchField(visibleTasks)
                    .padding(.bottom, Spacing.xs)
                    .transition(.opacity)
            } else {
                ScrollView(.horizontal) {
                    filterChips(SidebarViewLogic.filterCounts(from: tasks))
                        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                }
                .scrollIndicators(.never)
                .transition(.opacity)
            }
        }
        .frame(height: taskState.isSearchExpanded ? 28 : 26)
    }

    /// Takes the already-counted pills rather than the item array: the `ForEach`
    /// below runs its body once per filter, so a per-filter count here was four
    /// whole-array passes (three of them allocating) per body pass.
    private func filterChips(_ counts: SidebarViewLogic.FilterCounts) -> some View {
        HStack(spacing: Spacing.xxs) {
            ForEach(TaskFilter.allCases, id: \.self) { filter in
                SidebarFilterButton(
                    title: filter.displayName,
                    icon: filter.icon,
                    count: counts[filter],
                    isSelected: taskState.taskFilter == filter,
                    iconOnly: filter.isIconOnly
                ) {
                    withAnimation(reduceMotion ? nil : Animations.quick) { taskState.taskFilter = filter }
                }
            }
        }
    }

    private var searchToggleForeground: Color {
        InteractiveRowColors.selectionColor(
            isSelected: taskState.isSearchExpanded,
            isHovered: isSearchButtonHovered,
            selected: Colors.accent,
            hovered: Colors.textPrimary,
            idle: Colors.textSecondary
        )
    }

    private var searchToggleBackground: Color {
        InteractiveRowColors.background(isSelected: taskState.isSearchExpanded, isHovered: isSearchButtonHovered)
    }

    private var searchToggleBorder: Color {
        InteractiveRowColors.selectionColor(
            isSelected: taskState.isSearchExpanded,
            isHovered: isSearchButtonHovered,
            selected: Colors.accentBorder,
            hovered: Colors.borderStrong,
            idle: .clear
        )
    }

    /// Flat DS — square hover affordance.
    private var searchToggleButton: some View {
        Button {
            withAnimation(reduceMotion ? nil : Animations.quick) {
                if taskState.isSearchExpanded {
                    taskState.collapseSearch()
                } else {
                    taskState.isSearchExpanded = true
                }
            }
        } label: {
            Image(systemName: "magnifyingglass")
                .font(Typography.termXs.weight(.medium))
                .foregroundStyle(
                    searchToggleForeground
                )
                .frame(width: 20, height: 20)
                .background(
                    searchToggleBackground,
                    ignoresSafeAreaEdges: []
                )
                .overlay(
                    Rectangle()
                        .strokeBorder(
                            searchToggleBorder,
                            lineWidth: Spacing.hairline
                        )
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isSearchButtonHovered = $0 }
        .accessibilityLabel(taskState.isSearchExpanded ? "Close search" : "Search tasks")
        .help(taskState.isSearchExpanded ? "Close search" : "Search tasks")
    }

    /// Terminal search input: `/` prompt prefix (vim/less idiom) + mono field.
    /// An accent hairline along the bottom marks the focused element.
    private func expandedSearchField(_ visibleTasks: [SidebarTaskItem]) -> some View {
        HStack(spacing: Spacing.xs) {
            Text("/")
                .font(Typography.termSm)
                .foregroundStyle(Colors.accent)
                .accessibilityHidden(true)

            // An accent bottom hairline IS the chrome here, deliberately not a box — see the
            // doc comment on `expandedSearchField`.
            // ds:allow-custom-input vim-`/` prompt line, deliberately unboxed
            TextField("search…", text: $taskState.taskSearchText)
                .textFieldStyle(.plain)
                .font(Typography.termXs)
                .focused($isSearchFieldFocused)
                .onSubmit {
                    if let firstTask = visibleTasks.first {
                        selectedItem = .task(firstTask.id)
                    }
                }
                .onExitCommand {
                    withAnimation(reduceMotion ? nil : Animations.quick) {
                        taskState.collapseSearch()
                    }
                }

            Button {
                withAnimation(reduceMotion ? nil : Animations.quick) {
                    taskState.collapseSearch()
                }
            } label: {
                Text("ESC")
                    .font(Typography.term2xs)
                    .lineLimit(1)
                    .tracking(Typography.labelTracking)
                    .foregroundStyle(Colors.textSecondary)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close search")
        }
        .padding(.horizontal, Spacing.xs)
        .frame(height: 24)
        .background(Colors.surfaceCard)
        .overlay(
            Rectangle()
                .strokeBorder(Colors.borderSubtle, lineWidth: Spacing.hairline)
        )
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Colors.accent)
                .frame(height: Spacing.hairline)
        }
        .task {
            isSearchFieldFocused = true
        }
    }

    // MARK: - Task List

    private func taskList(_ visibleTasks: [SidebarTaskItem]) -> some View {
        ScrollView {
            LazyVStack(spacing: 1) {
                if visibleTasks.isEmpty {
                    taskEmptyState
                } else {
                    ForEach(visibleTasks) { task in
                        Button { selectedItem = .task(task.id) } label: {
                            SidebarTaskRow(
                                task: task,
                                // O(1) from the projection, not from the cached item —
                                // parity (`TaskFactsProjectionParityTests`) pins the lookup
                                // non-nil for every index row; `.distantPast` renders as a
                                // visibly wrong date rather than a fabricated "just now".
                                updatedAt: store.taskFacts.updatedAtByTaskID[task.id] ?? .distantPast,
                                isSelected: selectedItem == .task(task.id)
                            )
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button { selectedItem = .task(task.id) } label: {
                                Label("Open Task", systemImage: "arrow.right.circle")
                            }
                            Divider()
                            Button { taskState.requestRename(taskID: task.id, currentName: task.title) } label: {
                                Label("Rename...", systemImage: "pencil")
                            }
                            if task.status != .done {
                                Button {
                                    Task { _ = await store.closeTask(taskID: task.id) }
                                } label: {
                                    Label(
                                        task.isChatMode ? "Close Chat" : "Accept & Close",
                                        systemImage: task.isChatMode ? "xmark.circle" : "checkmark.circle"
                                    )
                                }
                                .disabled(!task.isChatMode && engineState.taskEngineStates[task.id] == .running)
                            }
                            Divider()
                            Button(role: .destructive) {
                                taskState.requestDelete(taskID: task.id)
                            } label: {
                                Label("Remove Task", systemImage: "trash")
                            }
                        }
                    }
                }
            }
            .padding(.vertical, Spacing.xxs)
        }
        .background(Colors.surfaceBackground)
    }

    /// Top-level, Watchtower-style selectable nav entry for the Autovisor,
    /// shown under the work-folder card while the manager is enabled. Tapping routes
    /// to `.autovisor` (its chat); the ⋯ menu offers Open Chat, Disable,
    /// Delete, and Autovisor Settings (mirroring the work-folder card's menu affordance).
    @ViewBuilder
    private func autovisorButton(_ info: SidebarViewLogic.ManagerRowInfo) -> some View {
        let isSelected = selectedItem == .autovisor
        // `needsInput` outranks `running` — a Supervisor-blocking question is the
        // louder signal even while the engine is technically also live.
        let status: NavRowStatus = {
            if info.needsInput { return .needsInput }
            if info.running    { return .working }
            return .none
        }()
        HStack(spacing: 0) {
            Button {
                selectedItem = .autovisor
            } label: {
                terminalNavRowContent(
                    icon: AutovisorConstants.symbolName,
                    title: "autovisor",
                    accessibilityName: "Autovisor",
                    isSelected: isSelected,
                    status: status
                )
                // Stretch the label across the row so the empty area between the
                // status indicator and the ⋯ Menu is part of the button's tap
                // target, then bake the chrome's leading + vertical inner padding
                // INTO the label (via `terminalNavRowLabelInset`) so the visible
                // squircle's interior is fully clickable. Without these, the
                // Button takes only its intrinsic width (icon + title + status)
                // and the surrounding squircle pixels read as the row but tap
                // through to nothing.
                .frame(maxWidth: .infinity, alignment: .leading)
                .terminalNavRowLabelInset(trailing: 0)
            }
            .buttonStyle(.plain)
            .accessibilityHint(
                store.autovisorShowsSetupPane
                    ? "Opens the Autovisor setup pane"
                    : "Open the Autovisor chat"
            )

            Menu {
                Button { selectedItem = .autovisor } label: {
                    // Label names the destination `autovisorDetail` actually routes
                    // to, from the same predicate — a disabled manager lands on
                    // setup, so calling it "Open Chat" would be a lie.
                    Label(
                        store.autovisorShowsSetupPane ? "Open Setup" : "Open Chat",
                        systemImage: "arrow.right.circle"
                    )
                }
                // Disable / Delete only make sense for an enabled manager;
                // when disabled, offer Enable with the same setup-intercept rule
                // as Watchtower so toggling on from any screen works cleanly.
                if info.isEnabled {
                    Divider()
                    Button {
                        // Stay on `.autovisor` if that's where we are: disabling now
                        // flips the pane to setup, which IS the answer to "how do I
                        // turn this back on". Bouncing to the Watchtower would hide it.
                        Task { await store.setAutovisorEnabled(false) }
                    } label: {
                        // `power`, not `pause.circle`: this switches the Autovisor off — every
                        // agent call is refused until it is switched back on — and a pause glyph
                        // read as pausing one task (2026-11-08).
                        Label("Disable", systemImage: "power")
                    }
                    Divider()
                    Button(role: .destructive) {
                        showDeleteManagerConfirmation = true
                    } label: {
                        Label("Delete", systemImage: "trash")
                    }
                } else {
                    Divider()
                    Button {
                        if store.autovisorRequiresSetupBeforeEnabling {
                            selectedItem = .autovisor
                        } else {
                            Task { await store.setAutovisorEnabled(true) }
                        }
                    } label: {
                        Label("Enable", systemImage: "power")
                    }
                }
                Divider()
                Button {
                    SettingsNavigation.open(tab: .autovisor, using: openWindow)
                } label: {
                    Label("Autovisor Settings", systemImage: "gearshape")
                }
            } label: {
                SidebarIconButton(icon: "ellipsis")
                    // Vertical-only inset preserves the menu's tap target
                    // height to match the row chrome; horizontal positioning
                    // is handled entirely by the chrome + .offset below so
                    // the autovisor ⋯ visually aligns with the work-folder
                    // card's ⋯ regardless of SwiftUI's borderlessButton
                    // menu-label internal centering.
                    .terminalNavRowLabelInset(leading: 0, trailing: 0)
            }
            .menuStyle(.borderlessButton)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .padding(.trailing, SidebarNavRowMetrics.menuTrailingInset)
        }
        // Flat full-width row: 2pt left accent bar, accentTint / surfaceHover fill, 1pt bottom hairline.
        .terminalNavRowChrome(
            isSelected: isSelected,
            isHovered: isAutovisorHovered
        )
        .onHover { isAutovisorHovered = $0 }
    }

    @ViewBuilder
    private var taskEmptyState: some View {
        let emptyState = TaskFilterEmptyState.for(taskState.taskFilter, searchText: taskState.taskSearchText)
        let hasActiveFilterOrSearch = !taskState.taskSearchText.isEmpty || taskState.taskFilter != .all
        VStack(spacing: Spacing.small) {
            Image(systemName: emptyState.icon)
                .font(Typography.termXl)
                .foregroundStyle(Colors.textSecondary)
            VStack(spacing: Spacing.xs) {
                Text(emptyState.title)
                    .font(Typography.termSm.weight(.semibold))
                    .foregroundStyle(Colors.textPrimary)
                Text(emptyState.subtitle)
                    .font(Typography.termXs)
                    .foregroundStyle(Colors.textSecondary)
                    .multilineTextAlignment(.center)
            }
            if hasActiveFilterOrSearch {
                Button {
                    if taskState.taskSearchText.isEmpty {
                        withAnimation(reduceMotion ? nil : Animations.quick) { taskState.taskFilter = .all }
                    } else {
                        withAnimation(reduceMotion ? nil : Animations.quick) { taskState.collapseSearch() }
                    }
                } label: {
                    Text(emptyStateCTALabel)
                }
                .buttonStyle(.terminalGhostCompact)
            }
        }
        .padding(Spacing.medium)
    }

    private var emptyStateCTALabel: String {
        SidebarViewLogic.resolveCTALabel(searchText: taskState.taskSearchText, filter: taskState.taskFilter)
    }

    // MARK: - Helpers

    func handleCloseProject() {
        if store.hasRunningTasks { showCloseProjectConfirmation = true }
        else { Task { await store.closeProject() } }
    }

    private func refreshRecentProjects() {
        recentProjects = NSDocumentController.shared.recentDocumentURLs
    }
}

// MARK: - Nav-Row Metrics

/// Geometry shared between the Autovisor nav row and the work-folder card so their
/// trailing ⋯ menus align at the same x from the sidebar edge. Single source of
/// truth for what used to be three independent magic numbers across two files
/// (chrome H-inset + an ⋯ offset on the nav row, hand-matched to the card's trailing
/// pad). `autovisorMenuNudge` is DERIVED from the inset difference, so the
/// `chromeHInset + autovisorMenuNudge == menuTrailingInset` alignment invariant
/// holds by construction — changing either inset keeps the two menus aligned.
enum SidebarNavRowMetrics {
    /// Symmetric horizontal inset of a nav-row's squircle chrome from the sidebar edge.
    static let chromeHInset: CGFloat = Spacing.small        // 8

    /// Distance from the sidebar edge to the trailing ⋯ glyph (both rows agree here).
    static let menuTrailingInset: CGFloat = Spacing.medium   // 12

    /// Extra leftward nudge the Autovisor ⋯ needs ON TOP of the chrome inset to
    /// reach `menuTrailingInset`. A `.offset` (not trailing padding) so it bypasses
    /// the `.borderlessButton` menu-label's internal centering.
    static let autovisorMenuNudge: CGFloat = menuTrailingInset - chromeHInset  // 4
}

// MARK: - Terminal Nav-Row Chrome

private extension View {
    /// Inner inset for a terminal nav-row's Button label — applied BEFORE
    /// `.contentShape(Rectangle())` so the visible squircle's interior padding
    /// becomes part of the Button's hit-test area. If this padding were applied
    /// outside the Button (the old chrome shape), the squircle would visually
    /// suggest a full-width target but only the label's intrinsic frame (icon +
    /// title + status badge) would actually tap.
    func terminalNavRowLabelInset(
        leading: CGFloat = SidebarNavRowMetrics.chromeHInset,
        trailing: CGFloat = SidebarNavRowMetrics.chromeHInset,
        vertical: CGFloat = Spacing.xsPlus
    ) -> some View {
        self
            .padding(.leading, leading)
            .padding(.trailing, trailing)
            .padding(.vertical, vertical)
            .contentShape(Rectangle())
    }

    /// Flat full-width nav-row chrome: `2pt` left `Colors.accent` bar when active and
    /// `Colors.accentTint` / `Colors.surfaceHover` fill (separated from the section
    /// below by a single block divider in `SidebarView.body`).
    private func terminalNavRowBackground(isSelected: Bool, isHovered: Bool) -> Color {
        InteractiveRowColors.background(isSelected: isSelected, isHovered: isHovered)
    }

    @ViewBuilder
    func terminalNavRowChrome(isSelected: Bool, isHovered: Bool) -> some View {
        self
            .background(
                terminalNavRowBackground(isSelected: isSelected, isHovered: isHovered),
                ignoresSafeAreaEdges: []
            )
            .overlay(alignment: .leading) {
                Rectangle()
                    .fill(isSelected ? Colors.accent : Color.clear)
                    .frame(width: 2)
            }
    }
}

// MARK: - Preview Helpers

func makePreviewStore(
    folder: URL? = nil,
    engineRunning: Bool = false,
    tasks: [TaskSummary] = [],
    activeTaskID: Int? = nil
) -> NTMSOrchestrator {
    let s = PreviewStore.make()
    s.workFolderURL = folder
    if !tasks.isEmpty {
        s.snapshot = WorkFolderContext(
            projection: WorkFolderProjection(
                state: WorkFolderState(name: folder?.lastPathComponent ?? "Preview"),
                settings: .defaults,
                teams: Team.defaultTeams
            ),
            tasksIndex: TasksIndex(tasks: tasks),
            toolDefinitions: [],
            activeTaskID: activeTaskID
        )
        // Assigning `snapshot` directly bypasses `apply`, so the projection must be fed
        // by hand or every preview row's stamp falls back to `.distantPast`.
        s.taskFacts.replaceAll(with: tasks)
    }
    if engineRunning { s.engineState[0] = .running }
    return s
}

// periphery:ignore - used in #Preview macros below
private func makeFilteredTaskState() -> TaskManagementState {
    let s = TaskManagementState()
    s.taskFilter = .running
    return s
}

// periphery:ignore - used in #Preview macros below
private let previewTaskIDs: (Int, Int, Int) = (1, 2, 3)

// periphery:ignore - used in #Preview macros below
private func makePreviewStoreWithTasks() -> NTMSOrchestrator {
    let (idA, idB, idC) = previewTaskIDs
    let tasks = [
        TaskSummary(id: idA, title: "Implement sorting algorithm", status: .running),
        TaskSummary(id: idB, title: "Fix login screen layout", status: .paused),
        TaskSummary(id: idC, title: "Add user authentication", status: .needsSupervisorInput),
    ]
    let store = makePreviewStore(folder: URL(fileURLWithPath: "/Users/dev/MyProject"), tasks: tasks)
    #if DEBUG
    store._setActiveTaskID(idC)
    #endif
    return store
}

/// Dedicated task ID for the Autovisor singleton in previews — kept out of
/// the visible task list (the orchestrator filters it out of `taskSummaries`)
/// and high enough not to collide with `previewTaskIDs`.
// periphery:ignore - used in #Preview macros below
private let previewAutovisorTaskID = 99

/// Builds a preview store with Autovisor enabled — the hidden manager task ID
/// pinned on `WorkFolderState`, `autovisorEnabled = true` on settings, and an
/// optional engine state for the manager task (drives the nav row's pulse and
/// accent treatments per `SidebarViewLogic.resolveManagerRowInfo`).
// periphery:ignore - used in #Preview macros below
private func makePreviewStoreWithAutovisor(
    folder: URL = URL(fileURLWithPath: "/Users/dev/MyProject"),
    autovisorEngineState: TeamEngineState? = nil,
    tasks: [TaskSummary] = []
) -> NTMSOrchestrator {
    let store = PreviewStore.make()
    store.workFolderURL = folder
    var settings = ProjectSettings.defaults
    settings.autovisorEnabled = true
    settings.autovisorGoal = "Keep the codebase shippable."
    store.snapshot = WorkFolderContext(
        projection: WorkFolderProjection(
            state: WorkFolderState(
                name: folder.lastPathComponent,
                autovisorTaskID: previewAutovisorTaskID
            ),
            settings: settings,
            teams: Team.defaultTeams
        ),
        tasksIndex: TasksIndex(tasks: tasks),
        toolDefinitions: [],
        activeTaskID: nil
    )
    store.taskFacts.replaceAll(with: tasks)
    if let autovisorEngineState {
        store.engineState[previewAutovisorTaskID] = autovisorEngineState
    }
    return store
}

// MARK: - Previews

#Preview("Sidebar — No Folder") {
    @Previewable @State var store = makePreviewStore(folder: NTMSOrchestrator.defaultStorageURL)
    @Previewable @State var taskState = TaskManagementState()
    @Previewable @State var selected: MainLayoutView.NavigationItem? = .watchtower
    SidebarView(taskState: taskState, selectedItem: $selected)
        .environment(store)
        .environment(store.engineState)
        .environment(store.configuration)
        .environment(store.streamingPreviewManager)
        .environment(LLMStatusMonitor())
        .frame(width: WindowLayout.sidebarIdealWidth, height: 600)
}

#Preview("Sidebar — Work Folder") {
    @Previewable @State var store = makePreviewStore(folder: URL(fileURLWithPath: "/Users/dev/MyProject"))
    @Previewable @State var taskState = TaskManagementState()
    @Previewable @State var selected: MainLayoutView.NavigationItem? = .watchtower
    SidebarView(taskState: taskState, selectedItem: $selected)
        .environment(store)
        .environment(store.engineState)
        .environment(store.configuration)
        .environment(store.streamingPreviewManager)
        .environment(LLMStatusMonitor())
        .frame(width: WindowLayout.sidebarIdealWidth, height: 600)
}

#Preview("Sidebar — Engine Running") {
    @Previewable @State var store = makePreviewStore(folder: URL(fileURLWithPath: "/Users/dev/MyProject"), engineRunning: true)
    @Previewable @State var taskState = TaskManagementState()
    @Previewable @State var selected: MainLayoutView.NavigationItem? = .watchtower
    SidebarView(taskState: taskState, selectedItem: $selected)
        .environment(store)
        .environment(store.engineState)
        .environment(store.configuration)
        .environment(store.streamingPreviewManager)
        .environment(LLMStatusMonitor())
        .frame(width: WindowLayout.sidebarIdealWidth, height: 600)
}

#Preview("Sidebar — With Tasks") {
    @Previewable @State var store = makePreviewStoreWithTasks()
    @Previewable @State var taskState = TaskManagementState()
    @Previewable @State var selected: MainLayoutView.NavigationItem? = .task(previewTaskIDs.0)
    SidebarView(taskState: taskState, selectedItem: $selected)
        .environment(store)
        .environment(store.engineState)
        .environment(store.configuration)
        .environment(store.streamingPreviewManager)
        .environment(LLMStatusMonitor())
        .frame(width: WindowLayout.sidebarIdealWidth, height: 600)
}

#Preview("Sidebar — Autovisor Enabled (Idle)") {
    @Previewable @State var store = makePreviewStoreWithAutovisor()
    @Previewable @State var taskState = TaskManagementState()
    @Previewable @State var selected: MainLayoutView.NavigationItem? = .watchtower
    SidebarView(taskState: taskState, selectedItem: $selected)
        .environment(store)
        .environment(store.engineState)
        .environment(store.configuration)
        .environment(store.streamingPreviewManager)
        .environment(LLMStatusMonitor())
        .frame(width: WindowLayout.sidebarIdealWidth, height: 600)
}

#Preview("Sidebar — Autovisor Running") {
    @Previewable @State var store = makePreviewStoreWithAutovisor(autovisorEngineState: .running)
    @Previewable @State var taskState = TaskManagementState()
    @Previewable @State var selected: MainLayoutView.NavigationItem? = .watchtower
    SidebarView(taskState: taskState, selectedItem: $selected)
        .environment(store)
        .environment(store.engineState)
        .environment(store.configuration)
        .environment(store.streamingPreviewManager)
        .environment(LLMStatusMonitor())
        .frame(width: WindowLayout.sidebarIdealWidth, height: 600)
}

#Preview("Sidebar — Autovisor Needs Input") {
    @Previewable @State var store = makePreviewStoreWithAutovisor(autovisorEngineState: .needsSupervisorInput)
    @Previewable @State var taskState = TaskManagementState()
    @Previewable @State var selected: MainLayoutView.NavigationItem? = .watchtower
    SidebarView(taskState: taskState, selectedItem: $selected)
        .environment(store)
        .environment(store.engineState)
        .environment(store.configuration)
        .environment(store.streamingPreviewManager)
        .environment(LLMStatusMonitor())
        .frame(width: WindowLayout.sidebarIdealWidth, height: 600)
}

#Preview("Sidebar — Autovisor Selected") {
    @Previewable @State var store = makePreviewStoreWithAutovisor(autovisorEngineState: .running)
    @Previewable @State var taskState = TaskManagementState()
    @Previewable @State var selected: MainLayoutView.NavigationItem? = .autovisor
    SidebarView(taskState: taskState, selectedItem: $selected)
        .environment(store)
        .environment(store.engineState)
        .environment(store.configuration)
        .environment(store.streamingPreviewManager)
        .environment(LLMStatusMonitor())
        .frame(width: WindowLayout.sidebarIdealWidth, height: 600)
}
