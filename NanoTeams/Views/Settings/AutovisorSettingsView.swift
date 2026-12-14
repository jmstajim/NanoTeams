import SwiftUI

/// Settings for the Autovisor — the per-folder automated Supervisor.
/// Power toggle + goal, standing memory, activation (schedule + event triggers),
/// and an optional dedicated LLM model.
struct AutovisorSettingsView: View {
    @Environment(NTMSOrchestrator.self) var store
    @Environment(\.openWindow) private var openWindow

    @State private var goalDraft = ""
    @State private var memoryDraft = ""
    @State private var activation = AutovisorActivation.default
    @State private var tuning = AutovisorTuning.default
    @State private var intervalMinutes = Int(AutovisorConstants.defaultScheduleIntervalSeconds / 60)

    @State private var goalSaveTask: Task<Void, Never>?
    @State private var memorySaveTask: Task<Void, Never>?
    @State private var tuningSaveTask: Task<Void, Never>?
    /// Mirrored from `AutovisorGoalComposer`'s improve stream — suspends this card's
    /// debounced goal autosave while the rewrite streams.
    @State private var isImprovingGoal = false
    @State private var isAutoOffRowHovered = false
    /// Goal-preset disclosure in `goalCard` — collapsed by default.
    @State private var showPresets = false

    var body: some View {
        ScrollView {
            VStack(spacing: Spacing.s) {
                if store.hasRealWorkFolder {
                    folderSettingsCards
                } else {
                    SettingsEmptyState(
                        title: "No Work Folder",
                        systemImage: "folder.badge.questionmark",
                        description: "Open a work folder to configure its Autovisor.",
                        actionTitle: nil,
                        action: nil
                    )
                    .frame(maxWidth: .infinity)
                    .padding(.top, Spacing.m)
                }

                MacOSIntegrationsSection()
            }
            .padding(Spacing.m)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Colors.surfacePrimary)
        .onAppear {
            if store.hasRealWorkFolder { seed() }
        }
        .onChange(of: store.workFolder?.id) { _, _ in
            if store.hasRealWorkFolder { seed() }
        }
        .onChange(of: store.workFolder?.settings.autovisorMemory) { _, new in
            if let new { memoryDraft = new }
        }
        .onChange(of: tuning) { _, new in
            guard store.hasRealWorkFolder else { return }
            tuningSaveTask?.cancel()
            tuningSaveTask = Task {
                try? await Task.sleep(for: .milliseconds(400))
                guard !Task.isCancelled else { return }
                await store.updateAutovisorTuning(new)
            }
        }
        .onChange(of: store.workFolder?.settings.autovisorTuning) { _, new in
            if let new, new != tuning { tuning = new }
        }
        .onChange(of: activation) { _, new in
            guard store.hasRealWorkFolder else { return }
            Task { await store.updateAutovisorActivation(new) }
        }
    }

    private var isEnabled: Bool { store.workFolder?.settings.autovisorEnabled ?? false }
    private var isRunning: Bool {
        guard let id = store.autovisorTaskID else { return false }
        return store.taskEngineStates[id] == .running
    }

    private var currentDriver: AutovisorDriver {
        store.workFolder?.settings.autovisorDriver ?? .builtInModel
    }

    private var driverPresentation: AutovisorSettingsPresentation {
        AutovisorSettingsPresentation.make(
            driver: currentDriver,
            readiness: store.externalAutovisorReadiness,
            tuning: tuning,
            bashWarnings: store.activeBashSecurityWarnings
        )
    }

    private var folderSettingsCards: some View {
        // All settings stay visible whether the manager is on or off — you can
        // set the goal/memory/schedule/model up front, then flip the toggle.
        VStack(spacing: Spacing.s) {
            driverCard
            powerCard
            goalCard
            memoryCard
            activationCard
            teamsCard
            limitsCard
            stuckCard
            if driverPresentation.showsModelCard {
                AutovisorModelCard(
                    configuration: store.configuration,
                    managerOverride: store.autovisorRole?.llmOverride,
                    onSetOverride: { url, model, provider in
                        Task { await store.setAutovisorLLMOverride(baseURL: url, model: model, provider: provider) }
                    },
                    onAdoptServedModel: { served, url, provider in
                        Task { await store.adoptServedModelForAutovisorManager(served, baseURL: url, provider: provider) }
                    },
                    onTokenError: { store.lastErrorMessage = $0.localizedDescription })
            }
        }
    }

    // MARK: - Driver (§11 & C7)

    private var driverCard: some View {
        let pres = driverPresentation
        return SettingsCard(
            header: "Driver",
            info: pres.driver == .builtInModel ? AutovisorDriverPicker.caption(for: .builtInModel) : nil
        ) {
            VStack(alignment: .leading, spacing: Spacing.s) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: Spacing.s) {
                        driverPicker(for: pres.driver)
                        Spacer(minLength: 0)
                        externalAgentsButton
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    VStack(alignment: .leading, spacing: Spacing.xs) {
                        driverPicker(for: pres.driver)
                        externalAgentsButton
                    }
                }

                if pres.driver == .externalAgent {
                    let isReady = (pres.readiness.state == .ready)
                    HStack(spacing: Spacing.s) {
                        Rectangle()
                            .fill(isReady ? Colors.success : Colors.warning)
                            .frame(width: 8, height: 8)
                        Text(
                            isReady
                                ? "Ready for an external agent"
                                : (pres.readiness.reason ?? "The external agent cannot drive this folder yet.")
                        )
                        .font(Typography.caption)
                        .foregroundStyle(isReady ? Colors.success : Colors.textSecondary)
                    }

                    if !pres.bashWarnings.isEmpty {
                        VStack(alignment: .leading, spacing: Spacing.xs) {
                            ForEach(pres.bashWarnings, id: \.self) { warning in
                                HStack(alignment: .top, spacing: Spacing.s) {
                                    Image(systemName: "exclamationmark.triangle.fill")
                                        .font(Typography.caption)
                                        .foregroundStyle(Colors.warning)
                                    VStack(alignment: .leading, spacing: Spacing.xxs) {
                                        Text(warning.title)
                                            .font(Typography.captionSemibold)
                                            .foregroundStyle(Colors.textPrimary)
                                        Text(warning.message)
                                            .font(Typography.caption)
                                            .foregroundStyle(Colors.textSecondary)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(Spacing.s)
                                .background(Colors.warningTint)
                            }
                        }
                    }
                }
            }
        }
    }

    private func driverPicker(for driver: AutovisorDriver) -> some View {
        AutovisorDriverPicker(selection: driver) { next in
            Task { await store.setAutovisorDriver(next) }
        }
    }

    private var externalAgentsButton: some View {
        Button("External Agents…") {
            SettingsNavigation.open(tab: .externalAgents, using: openWindow)
        }
        .buttonStyle(.terminalSecondary)
    }

    // MARK: - Power + Auto-off

    private var powerCard: some View {
        let pres = driverPresentation
        return SettingsCard(
            header: "Autovisor"
        ) {
            VStack(spacing: 0) {
                HStack(spacing: Spacing.s) {
                    SettingsToggleRow(
                        title: isRunning ? "Enable Autovisor (working…)" : "Enable Autovisor",
                        icon: AutovisorConstants.symbolName,
                        isOn: Binding(
                            get: { isEnabled },
                            set: { next in Task { await store.setAutovisorEnabled(next) } }
                        ),
                        info: driverPresentation.powerCaption
                    )
                    if pres.showsRunNowInPowerCard, isEnabled, store.autovisorTaskID != nil {
                        SettingsPillButton(title: "Run now", icon: "play") {
                            if let id = store.autovisorTaskID {
                                // Same contract as the TeamBoard TopBar's Run now:
                                // `force: true` supersedes ANY state, including a
                                // live `.running` pass. Two controls, one label —
                                // they must not mean different things.
                                Task { await store.startAutovisorPass(taskID: id, force: true) }
                            }
                        }
                    }
                }

                SettingsToggleRow(
                    title: "Turn off automatically",
                    icon: "moon.zzz",
                    isOn: $activation.autoDisableEnabled,
                    info: pres.sleepTimerCountsFromAgentActivity
                        ? pres.sleepTimerCaption
                        : "Sleep timer: Autovisor switches itself off after a set time once turned on. Editing the duration restarts the countdown, and relaunching the app restarts it too."
                )

                if activation.autoDisableEnabled {
                    autoOffDurationRow
                    if isEnabled, let at = store.autovisorAutoDisableAt {
                        rowCaption("Autovisor will turn off around \(at.formatted(date: .omitted, time: .shortened)).")
                    }
                }
            }
        }
    }

    // MARK: - Goal

    private var goalCard: some View {
        SettingsCard(
            header: "Goal",
            // Rides the `┤ GOAL ├` chip via the slot TerminalPane already owns.
            // `AnyView` is re-wrapped per keystroke, but the wrapped type never
            // changes, so the tip's `@State` identity survives.
            headerTrailing: AnyView(
                AutovisorGoalLintTip(
                    goal: goalDraft,
                    font: Typography.term2xs,
                    extraNote: "What you want Autovisor to pursue in this folder — injected into its system prompt."
                )
            )
        ) {
            VStack(spacing: 0) {
                // Quick Capture-style composer minus the send button. Attachments
                // + skill/clip cards persist to the folder goal store; the goal
                // text keeps this card's debounced autosave (`scheduleGoalSave`).
                AutovisorGoalComposer(
                    text: $goalDraft,
                    isImproving: $isImprovingGoal
                )

                SettingsDisclosureRow(
                    title: "Start from a preset",
                    icon: "list.bullet.rectangle",
                    isExpanded: $showPresets
                ) {
                    // Applying a preset mutates goalDraft → the same debounced
                    // autosave as typing (`.onChange` below). Disabled while the
                    // improve stream owns the draft.
                    AutovisorGoalPresetPicker(goalText: $goalDraft, isDisabled: isImprovingGoal)
                        .padding(.top, Spacing.xs)
                }
                .padding(.top, Spacing.s)
            }
            .onChange(of: goalDraft) { _, newValue in
                // Suppress debounced autosave while the improve stream mutates
                // goalDraft — a stall > 500ms would otherwise persist a half-improved
                // goal into the manager's live brief. The trailing save fires once
                // on stream end (onChange below).
                guard !isImprovingGoal else { return }
                scheduleGoalSave(newValue)
            }
            .onChange(of: isImprovingGoal) { _, improving in
                if improving {
                    goalSaveTask?.cancel()
                } else {
                    // Persist the final rewrite (or the restored original) in
                    // one save now that the stream is done.
                    scheduleGoalSave(goalDraft)
                }
            }
        }
    }

    /// Debounced write-through to `settings.autovisorGoal`. Extracted so the
    /// editor's onChange and the improve-stream end both funnel here.
    private func scheduleGoalSave(_ newValue: String) {
        goalSaveTask?.cancel()
        goalSaveTask = Task {
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            if store.workFolder?.settings.autovisorGoal != newValue {
                await store.updateAutovisorGoal(newValue)
            }
        }
    }

    /// "Turn off after [X h] [Y m]" — mirrors `SettingsStepperRow` (icon tile +
    /// title + hover shell) but hosts TWO compact stepper cells; the shared row
    /// hosts a single wide value cell, whose `stepperValueMinWidth` reserve would
    /// also open a large gap between the hour and minute cells.
    private var autoOffDurationRow: some View {
        HStack(spacing: Spacing.s) {
            Image(systemName: "timer")
                .font(Typography.caption)
                .foregroundStyle(Colors.textSecondary)
                .frame(width: 16)
            HStack(spacing: Spacing.xs) {
                Text("Turn off after")
                    .font(Typography.subheadline)
                if !isEnabled || store.autovisorAutoDisableAt == nil {
                    InfoTip(
                        "The countdown starts when you turn Autovisor on.",
                        accessibilityLabel: "About sleep timer countdown"
                    )
                }
            }
            Spacer()
            compactStepperCell(value: autoOffHoursBinding, range: 0...999, unit: "h")
            compactStepperCell(value: autoOffMinutesBinding, range: 0...59, unit: "m")
        }
        .frame(minHeight: Spacing.barHeight)
        .padding(.vertical, Spacing.xs)
        .padding(.horizontal, Spacing.xs)
        .contentShape(Rectangle())
        .background(isAutoOffRowHovered ? Colors.surfaceHover : .clear)
        .environment(\.infoTipContainerHovered, isAutoOffRowHovered)
        .trackHover($isAutoOffRowHovered)
        .animationWithReduceMotion(Animations.quick, value: isAutoOffRowHovered)
    }

    /// Value + stepper + unit packed tight (no `stepperValueMinWidth` reserve).
    private func compactStepperCell(value: Binding<Int>, range: ClosedRange<Int>, unit: String) -> some View {
        HStack(spacing: Spacing.xxs) {
            Text("\(value.wrappedValue)")
                .monospacedDigit()
                .foregroundStyle(Colors.textSecondary)
            TerminalStepperButtons(value: value, range: range)
            Text(unit)
                .font(Typography.caption)
                .foregroundStyle(Colors.textSecondary)
        }
    }

    /// Duration edited as hours + minutes; stored as `TimeInterval` seconds.
    private var autoOffHoursBinding: Binding<Int> {
        Binding(
            get: { Int(activation.autoDisableAfterSeconds) / 3600 },
            set: { setAutoOffDuration(hours: $0, minutes: (Int(activation.autoDisableAfterSeconds) % 3600) / 60) }
        )
    }

    private var autoOffMinutesBinding: Binding<Int> {
        Binding(
            get: { (Int(activation.autoDisableAfterSeconds) % 3600) / 60 },
            set: { setAutoOffDuration(hours: Int(activation.autoDisableAfterSeconds) / 3600, minutes: $0) }
        )
    }

    /// 0h 0m snaps to the 1-minute floor — mirrors the domain clamp
    /// (`clampAutoDisable`) so the shown value always equals what persists.
    private func setAutoOffDuration(hours: Int, minutes: Int) {
        let seconds = max(Int(AutovisorConstants.minAutoDisableSeconds), hours * 3600 + minutes * 60)
        activation.autoDisableAfterSeconds = TimeInterval(seconds)
    }

    // MARK: - Memory

    private var memoryCard: some View {
        let pres = driverPresentation
        return SettingsCard(
            header: "Memory",
            info: pres.isMemoryReadOnly
                ? "Read-only while an external agent drives. The built-in manager's notes are kept as they are."
                : "Autovisor's standing notes, carried across reviews. It writes here itself; you can edit too."
        ) {
            VStack(spacing: 0) {
                if pres.isMemoryReadOnly {
                    Text(memoryDraft.isEmpty ? "Memory is empty." : memoryDraft)
                        .font(Typography.termBase)
                        .foregroundStyle(Colors.textSecondary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, minHeight: 100, alignment: .topLeading)
                        .padding(Spacing.s)
                        .background(Colors.surfaceElevatedSubtle)
                } else {
                    editor($memoryDraft, minHeight: 140) { newValue in
                        memorySaveTask?.cancel()
                        memorySaveTask = Task {
                            try? await Task.sleep(for: .milliseconds(500))
                            guard !Task.isCancelled else { return }
                            if store.workFolder?.settings.autovisorMemory != newValue {
                                await store.updateAutovisorMemory(newValue)
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - Activation

    private var activationCard: some View {
        let pres = driverPresentation
        return SettingsCard(
            header: "Activation"
        ) {
            VStack(spacing: 0) {
                if pres.showsIntervalRowInActivationCard {
                    SettingsStepperRow(
                        title: "Review interval (min)",
                        icon: "clock.arrow.circlepath",
                        value: $intervalMinutes,
                        range: 1...1440,
                        zeroLabel: nil,
                        info: "How often Autovisor wakes on a timer to run a review pass."
                    )
                }

                if let badgeText = pres.activationTriggersBuiltInBadgeText {
                    HStack(spacing: Spacing.xs) {
                        Image(systemName: "info.circle")
                            .font(Typography.caption)
                            .foregroundStyle(Colors.textSecondary)
                        Text("Activation triggers (\(badgeText)): an external agent always supervises the tasks it created.")
                            .font(Typography.caption)
                            .foregroundStyle(Colors.textSecondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, Spacing.s)
                    .padding(.vertical, Spacing.xs)
                }

                SettingsToggleRow(
                    title: "Wake when a task needs supervisor input",
                    icon: "questionmark.bubble",
                    isOn: $activation.onTaskNeedsSupervisor,
                    info: "Lets Autovisor answer folder tasks as their Supervisor. Off restores each task's normal supervisor handling — auto-answer or human wait."
                )

                SettingsToggleRow(
                    title: "Wake when a task fails",
                    icon: "xmark.octagon",
                    isOn: $activation.onTaskFailed,
                    info: "Wake to triage or restart a failed task."
                )

                SettingsToggleRow(
                    title: "Wake when a task needs a review decision",
                    icon: "checkmark",
                    isOn: $activation.onTaskCompleted,
                    info: "Wake when a task finishes, or when one role finishes and the rest of its team is waiting on your acceptance."
                )

                SettingsToggleRow(
                    title: "Wake when a new task is created",
                    icon: "plus",
                    isOn: $activation.onTaskCreated,
                    info: "Wake when a human adds a top-level task Autovisor hasn't seen yet."
                )

                SettingsToggleRow(
                    title: "Wake when a task is stuck or looping",
                    icon: "arrow.triangle.2.circlepath",
                    isOn: $activation.onTaskStuck,
                    info: "Wake when a running role hangs or loops — thresholds set under Stuck detection."
                )
            }
        }
        .onChange(of: intervalMinutes) { _, minutes in
            guard let id = store.autovisorTaskID else { return }
            let rule = RecurrenceRule.interval(seconds: TimeInterval(minutes * 60))
            Task { await store.setTaskRecurrence(taskID: id, recurrence: TaskRecurrence(rule: rule, isEnabled: true)) }
        }
        // NOTE: `.onChange(of: activation)` lives on `content` — the power card's
        // auto-off rows edit the same struct.
    }

    // MARK: - Limits

    private var limitsCard: some View {
        let pres = driverPresentation
        return SettingsCard(
            header: "Limits"
        ) {
            VStack(spacing: 0) {
                SettingsStepperRow(
                    title: "Max tasks running at once",
                    icon: "square.stack.3d.up",
                    value: $tuning.maxConcurrentManagedTasks,
                    range: 1...50,
                    zeroLabel: nil,
                    info: "Cap on how many Autovisor-created tasks run concurrently. Each is its own LLM-call stream."
                )

                if pres.showsExternalLimits {
                    SettingsStepperRow(
                        title: "Max creations per window",
                        icon: "plus.square.on.square",
                        value: $tuning.maxExternalCreationsPerWindow,
                        range: 1...50,
                        zeroLabel: nil,
                        info: "Most tasks one external agent may create within the window (\(tuning.externalCreationWindowMinutes) min)."
                    )

                    SettingsStepperRow(
                        title: "Creation window (min)",
                        icon: "clock",
                        value: $tuning.externalCreationWindowMinutes,
                        range: 1...AutovisorConstants.maxExternalCreationWindowMinutes,
                        zeroLabel: nil,
                        info: "Length of the sliding window that limits an external agent's task creation."
                    )

                    SettingsStepperRow(
                        title: "Max open external tasks per agent",
                        icon: "tray.full",
                        value: $tuning.maxOpenExternalTasks,
                        range: 1...50,
                        zeroLabel: nil,
                        info: "Most open (not yet closed) tasks one external agent may hold."
                    )
                } else {
                    SettingsStepperRow(
                        title: "Max new tasks per review",
                        icon: "plus.square.on.square",
                        value: $tuning.maxManagedTasksPerReview,
                        range: 1...20,
                        zeroLabel: nil,
                        info: "Cap on tasks Autovisor may create in a single review pass."
                    )
                }
            }
        }
    }

    /// Persists immediately (no debounced draft — it's a plain flag) via the
    /// orchestrator setter, mirroring `AutovisorModelCard`'s `baseURLBinding` pattern.
    private var allowTeamGenerationBinding: Binding<Bool> {
        Binding(
            get: { store.workFolder?.settings.autovisorAllowTeamGeneration ?? true },
            set: { newValue in Task { await store.setAutovisorAllowTeamGeneration(newValue) } }
        )
    }

    // MARK: - Teams

    /// Which teams the manager may create NEW tasks on, plus the generation toggle — one
    /// card, because they answer the same question. (The toggle used to sit in Limits, which
    /// is about throughput; it is a team-authority setting.)
    ///
    /// Blocking governs CREATION only: `control_task start` and `manage_role restart` re-run
    /// tasks that already exist, and a started run is pinned to its team.
    private var teamsCard: some View {
        SettingsCard(header: "Teams") {
            VStack(alignment: .leading, spacing: 0) {
                SettingsToggleRow(
                    title: "Let Autovisor generate new teams",
                    icon: "square.grid.2x2",
                    isOn: allowTeamGenerationBinding,
                    info: "On: Autovisor may run team generation. Off: existing teams only."
                )

                HStack(spacing: Spacing.xs) {
                    MonoLabel(text: "Teams it may create new tasks on")
                    if !teamRows.isEmpty {
                        InfoTip(
                            "Unchecked teams are excluded from `create_managed_task`. A team you add later starts out allowed.",
                            accessibilityLabel: "About allowed teams"
                        )
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, Spacing.s)
                .padding(.top, Spacing.s)
                .padding(.bottom, Spacing.xs)
                .infoTipHoverScope()

                if teamRows.isEmpty {
                    rowCaption("This folder has no teams the Autovisor could use.", indented: false)
                } else {
                    ForEach(teamRows) { row in
                        SettingsToggleRow(
                            title: row.isChatMode ? "\(row.name)  [chat]" : row.name,
                            icon: row.isOrphan ? "questionmark.square.dashed" : "person.3",
                            isOn: teamAllowedBinding(row),
                            info: row.isOrphan
                                ? "No longer in this folder — the block is kept in case it comes back. Switch it on to forget it."
                                : nil,
                            isMuted: row.isOrphan
                        )
                    }
                }

                if let warning = teamsWarning {
                    Text(warning.message)
                        .font(Typography.caption)
                        .foregroundStyle(Colors.textSecondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(Spacing.s)
                        .background(Colors.warningTint)
                        .padding(.top, Spacing.xs)
                }
            }
        }
    }

    private var autovisorTeamPolicy: AutovisorTeamPolicy {
        store.workFolder.map { AutovisorTeamPolicy(settings: $0.settings) } ?? .unrestricted
    }

    private var teamRows: [AutovisorTeamsCardPolicy.Row] {
        AutovisorTeamsCardPolicy.rows(
            allTeams: store.workFolder?.teams ?? [], policy: autovisorTeamPolicy)
    }

    private var teamsWarning: AutovisorTeamsCardPolicy.Warning? {
        AutovisorTeamsCardPolicy.warning(
            allTeams: store.workFolder?.teams ?? [],
            policy: autovisorTeamPolicy,
            activeTeam: store.workFolder?.activeTeam)
    }

    /// Checked = allowed. The inversion into the stored block list lives in the orchestrator
    /// setter, which read-modify-writes INSIDE `mutateWorkFolder` — binding against a value
    /// captured here would let two quick clicks race and drop one.
    private func teamAllowedBinding(_ row: AutovisorTeamsCardPolicy.Row) -> Binding<Bool> {
        Binding(
            get: { row.isAllowed },
            set: { allowed in Task { await store.setAutovisorTeamAllowed(row.id, allowed: allowed) } }
        )
    }

    // MARK: - Stuck detection

    private var stuckCard: some View {
        SettingsCard(
            header: "Stuck detection"
        ) {
            VStack(spacing: 0) {
                SettingsStepperRow(
                    title: "Flag hung after (min)",
                    icon: "clock.badge.exclamationmark",
                    value: hangMinutesBinding,
                    range: 1...30,
                    zeroLabel: nil,
                    info: "Silence (no tokens) on a running role for this long flags it hung. Raise it for slow local models that legitimately think for minutes."
                )

                SettingsStepperRow(
                    title: "Loop signal window (min)",
                    icon: "arrow.triangle.2.circlepath",
                    value: loopRecencyMinutesBinding,
                    range: 1...10,
                    zeroLabel: nil,
                    info: "A loop signal counts only if it occurred within this recent window."
                )
            }
        }
    }

    /// Hang timeout edited in whole minutes; stored as seconds. Floored at 1 min
    /// (≥ the struct's 30s clamp).
    private var hangMinutesBinding: Binding<Int> {
        Binding(
            get: { max(1, Int((tuning.stuckHangSeconds / 60).rounded())) },
            set: { tuning.stuckHangSeconds = TimeInterval($0 * 60) }
        )
    }

    /// Loop-recency window edited in whole minutes; stored as seconds. Floored at
    /// 1 min (≥ the struct's 30s clamp).
    private var loopRecencyMinutesBinding: Binding<Int> {
        Binding(
            get: { max(1, Int((tuning.stuckLoopRecencySeconds / 60).rounded())) },
            set: { tuning.stuckLoopRecencySeconds = TimeInterval($0 * 60) }
        )
    }

    // MARK: - Helpers

    /// Per-row caption beneath a settings row — the Tool Behavior pattern
    /// (`ToolBehaviorSettingsView`): tertiary `caption` text. `indented: true` aligns it
    /// under a row's title (past the leading icon) and hugs the row tightly. `indented: false`
    /// (full-width controls like the editors) gives a small `Spacing.s` leading inset that
    /// lines up with the editor's text, plus a small top gap so the caption doesn't sit
    /// flush against the editor above it.
    @ViewBuilder
    private func rowCaption(_ text: String, indented: Bool = true) -> some View {
        Text(LocalizedStringKey(text))
            .font(Typography.caption)
            .foregroundStyle(Colors.textSecondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, indented ? 16 + Spacing.s + Spacing.xs : Spacing.s)
            .padding(.top, indented ? 0 : Spacing.xs)
            .padding(.bottom, Spacing.xs)
    }

    // Multi-line editor matching the Work Folder Context field (CLAUDE.md #32):
    // `TextEditor` gives native newline-on-Enter, caret tracking, and internal
    // scroll. The `TextField(axis: .vertical)` it replaces treated Enter as
    // "end editing", which made multi-line goal/memory editing feel broken.
    // Visual style is shared with the Watchtower Autovisor card via
    // `inputSurface(.editor, minHeight:)`.
    @ViewBuilder
    private func editor(_ text: Binding<String>, minHeight: CGFloat, onChange: @escaping (String) -> Void) -> some View {
        TextEditor(text: text)
            .font(Typography.termBase)
            .inputSurface(.editor, minHeight: minHeight) { PromptMarker() }
            .onChange(of: text.wrappedValue) { _, newValue in onChange(newValue) }
    }

    private func seed() {
        guard let settings = store.workFolder?.settings else { return }
        // Show the default goal/memory when nothing is set yet, so both fields are
        // populated even while the manager is OFF (the in-engine `ensureAutovisorTask`
        // seed only runs once the manager is enabled). The editor's onChange persists
        // the shown value; when the user later enables, the goal is already in place.
        goalDraft = settings.autovisorGoal.isEmpty
            ? AutovisorConstants.defaultGoal : settings.autovisorGoal
        memoryDraft = settings.autovisorMemory.isEmpty
            ? AutovisorConstants.defaultMemory : settings.autovisorMemory
        activation = settings.autovisorActivation
        tuning = settings.autovisorTuning
        // Seed the interval stepper from the manager task's actual recurrence so the
        // displayed value reflects reality (e.g. one the manager set via schedule_task)
        // instead of a hardcoded default.
        if let id = store.autovisorTaskID,
           case .interval(let seconds)? = store.loadedTask(id)?.recurrence?.rule {
            intervalMinutes = max(1, Int(seconds / 60))
        }
        // The Model card binds directly to the Manager role's `llmOverride` — no draft to seed.
    }
}

// MARK: - Previews

#Preview("Autovisor Settings") {
    @Previewable @State var store = PreviewFixtures.makeStore(for: .watchtowerAllClear)
    @Previewable @State var catalog = PreviewStore.catalog()
    @Previewable @State var dictation = DictationService()
    AutovisorSettingsView()
        .environment(store)
        .environment(store.configuration)
        .environment(catalog)
        .environment(dictation)
        .fontDesign(.monospaced)
        .background(Colors.surfacePrimary)
        .frame(width: 720, height: 760)
}
