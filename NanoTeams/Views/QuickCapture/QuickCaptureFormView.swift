import QuickLook
import SwiftUI
#if DEBUG
import Synchronization
#endif
import UniformTypeIdentifiers

// MARK: - Quick Capture Mode

enum QuickCaptureMode {
    /// Floating overlay panel (compact)
    case overlay
    /// Supervisor answer input — the overlay shows the questions waiting on this task, the
    /// selected one's content, and the answer field.
    ///
    /// A SESSION and not a payload since 2026-09-10: with parallel roles (CLAUDE.md #45) a task
    /// routinely parks two questions at once, and a panel carrying one of them had no route to
    /// the others — answering the first was the only way to uncover the second.
    case supervisorAnswer(session: SupervisorAnswerSession)
    /// Task is running (LLM working) — overlay shows a loader
    case taskWorking(roleName: String, isChatMode: Bool)
    /// The task's run start is claimed but has not reached `engine.start()` yet — the
    /// agent-instruction and role-skill rescans that feed the first prompt, then the
    /// engine coming up.
    ///
    /// A CASE and not a flag on `.taskWorking` (CLAUDE.md #95): the two are mutually
    /// exclusive, because "the engine is running" is exactly what this one is waiting
    /// for, and this phase has no role to name — the engine has not picked one. A
    /// `taskWorking(roleName:isChatMode:isInitializing:)` would have spelled the
    /// impossible combination "initializing, by the Software Engineer".
    ///
    /// Everything a live-task mode does with the composer it does here identically —
    /// ask through `liveTaskChatMode`, never by destructuring one of the two.
    case taskInitializing(isChatMode: Bool)
    /// Autovisor target is enabled and ready to receive a message (idle, parked on
    /// `wait_for_events`, paused, or finished — no blocking `ask_supervisor_form` pending).
    case autovisorReady(taskID: Int, lastMessage: String?)
    /// Autovisor target is selected but unavailable (no real work folder, disabled, or external agent).
    case autovisorUnavailable(reason: QuickCaptureAutovisorUnavailableReason)

    /// A single waiting question, as a session of one.
    ///
    /// Kept as a named spelling rather than making every caller say
    /// `.supervisorAnswer(session: SupervisorAnswerSession(single:))`: a surface that genuinely
    /// has one payload — a preview, a test describing one question, a caller that already
    /// picked — is describing a real session, not working around the case's shape. Pattern
    /// matches bind the SESSION, so nothing that needs to know about the row can reach for this
    /// by accident.
    static func supervisorAnswer(payload: SupervisorAnswerPayload) -> QuickCaptureMode {
        .supervisorAnswer(session: SupervisorAnswerSession(single: payload))
    }

    /// The questions this mode is answering, or nil for the modes that answer none.
    nonisolated var answerSession: SupervisorAnswerSession? {
        if case .supervisorAnswer(let session) = self { return session }
        return nil
    }

    /// The chat-mode flag of the two modes that watch a LIVE task, or `nil` for the
    /// modes that watch none.
    ///
    /// Six call sites used to ask this by destructuring `.taskWorking` alone — the
    /// composer's bucket binding, the draft restore, the handoff, submit enablement.
    /// Each would have been a place to forget `.taskInitializing`, and a guard placed at
    /// some of N sites is a coincidence rather than a defence (CLAUDE.md #51). Asked
    /// once, it cannot be forgotten once.

    /// `nonisolated` because `QuickCapturePresentationPolicy` is: the policy is pure and
    /// callable from tests without hopping to the main actor, and this accessor only
    /// reads `self`. Pattern-matching the enum inline was nonisolated for free; a
    /// computed property inherits the type's implicit `@MainActor` unless it says so.
    nonisolated var liveTaskChatMode: Bool? {
        switch self {
        case .overlay, .supervisorAnswer, .autovisorReady, .autovisorUnavailable:
            return nil
        case .taskWorking(_, let isChatMode), .taskInitializing(let isChatMode):
            return isChatMode
        }
    }

    /// Will the rendered form for this mode include a focusable text field?
    /// Drives `QuickCapturePanel.show(expectsFocusableField:)` so the focus-
    /// retry banner only surfaces when the absence-of-field IS a regression.
    /// Loader-only working mode (non-chat) is the single legitimate "no field"
    /// case — every other mode renders a `MessageComposer` and must focus it.
    var expectsFocusableField: Bool {
        switch self {
        case .overlay, .supervisorAnswer, .autovisorReady:
            return true
        case .autovisorUnavailable:
            return false
        case .taskWorking(_, let isChatMode), .taskInitializing(let isChatMode):
            return isChatMode
        }
    }

    var composerBindsAnswerBuckets: Bool {
        switch self {
        case .overlay, .autovisorUnavailable:
            return false
        case .supervisorAnswer, .autovisorReady:
            return true
        case .taskWorking(_, let isChatMode), .taskInitializing(let isChatMode):
            return isChatMode
        }
    }
}

// MARK: - Quick Capture Form View

/// Shared form for creating tasks — used in both the floating overlay panel and in-app sheet.
///
/// State is owned by `QuickCaptureFormState` (injected via `@Bindable`). In answer mode,
/// attachment/clip reads/writes route to the answer-mode fields; in task mode they route
/// to the task-draft fields. The view itself is pure presentation.
struct QuickCaptureFormView: View {
    let mode: QuickCaptureMode
    @Bindable var formState: QuickCaptureFormState
    var selectedTarget: QuickCaptureTarget = .tasks
    /// Explicit task ID rendered by this overlay (`nil` for new-task / unavailable modes).
    var targetTaskID: Int? = nil
    var onSelectTarget: @MainActor @Sendable (QuickCaptureTarget) -> Void = { _ in }
    let onSubmit: @MainActor @Sendable () -> Void
    let onCancel: @MainActor @Sendable () -> Void
    /// The user tapped another waiting question's chip.
    ///
    /// Required, like `onSubmit` and `onCancel` beside it. A default would make a DROPPED wire
    /// compile and behave as a row of chips that do nothing — the panel's only route to the
    /// other waiting questions, silently inert.
    let onSelectQuestion: @MainActor @Sendable (String) -> Void
    /// Sends the shown question back to be asked as a form, instead of answering it.
    let onRequestQuestionnaire: @MainActor @Sendable () -> Void

    @Environment(NTMSOrchestrator.self) private var store
    @Environment(StreamingPreviewManager.self) private var streamingManager
    /// Read for one fact: whether the working role is COMPACTING rather than thinking. An
    /// observable projection rather than the streaming manager's own flag, because that one
    /// is `@ObservationIgnored` (polled by the feed's `LiveMessageBubble`) and this overlay has no
    /// ticker — it would keep saying "is thinking…" for the whole epoch.
    @Environment(ContextFillProjection.self) private var contextFill
    @Environment(DictationService.self) private var dictation
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Read here and handed to `SettingsNavigation` — an environment action resolves
    /// during body evaluation of the view that declares it, so it cannot be read from a
    /// non-view helper. Measured to resolve correctly even though this view is hosted in
    /// a bare `NSHostingView` outside every Scene (see `SettingsNavigation`).
    @Environment(\.openWindow) private var openWindow
    @State private var isShowingFilePicker = false
    @State private var hoveredTarget: QuickCaptureTarget? = nil
    @State private var isDiscardQueueHovered = false

    /// Active theme observed directly — the panel hosts its own SwiftUI tree
    /// inside an NSPanel, so the root `.preferredColorScheme(...)` on the main
    /// `WindowGroup` doesn't reach this view. Reading `@AppStorage` here makes
    /// the form recompute when the user changes theme in Settings.
    @AppStorage(UserDefaultsKeys.activeTheme) private var activeThemeRaw: String = Theme.defaultTheme.rawValue

    private var activeTheme: Theme {
        Theme(rawValue: activeThemeRaw) ?? Theme.defaultTheme
    }

    /// Measured panel content height — drives the dynamic line-limit upper bound so
    /// the input field can grow up to roughly half of whatever the user has resized
    /// the panel to. Starts at 0 (sentinel for "not yet measured"); falls back to the
    /// historical 1...6 cap until the first geometry pass lands.
    @State private var measuredFormHeight: CGFloat = 0

    /// Fixed vertical slot reserved for the streaming preview line in `.taskWorking`.
    private let previewLineHeight: CGFloat = 18

    // MARK: - Mode Derivations

    private var answerSession: SupervisorAnswerSession? { mode.answerSession }

    /// The question on screen. Every row below it reads this and not the session, so the
    /// question card, the header and the composer did not have to learn that a row exists.
    private var answerPayload: SupervisorAnswerPayload? { answerSession?.selected }

    /// The task this overlay currently observes — explicitly supplied instead of reading
    /// `store.activeTaskID`, so the Autovisor target stays independent of the main sidebar.
    private var effectiveTaskID: Int? {
        if let targetTaskID { return targetTaskID }
        if case .autovisorReady(let taskID, _) = mode { return taskID }
        return answerPayload?.taskID
    }

    private var effectiveTask: NTMSTask? {
        effectiveTaskID.flatMap { store.loadedTask($0) }
    }

    /// The overlay is watching a live task — running, or its run start in flight.
    private var isWorkingMode: Bool { mode.liveTaskChatMode != nil }

    /// True when the overlay is working on a chat-mode task. Enables the queue composer
    /// so the user can line up their next message while the LLM is still streaming — or,
    /// during `.taskInitializing`, before it has begun.
    private var isChatWorkingMode: Bool { mode.liveTaskChatMode == true }

    private var availableTeams: [Team] {
        store.snapshot?.workFolder.teams ?? [Team.default]
    }

    private var selectableTeams: [Team] {
        QuickCaptureFormLogic.selectableTeams(from: availableTeams)
    }

    private var selectedTeam: Team? {
        QuickCaptureFormLogic.resolveSelectedTeam(
            selectedTeamID: formState.selectedTeamID,
            activeTeamID: store.snapshot?.workFolder.activeTeamID,
            availableTeams: availableTeams
        )
    }

    private var teamModeLabel: String {
        QuickCaptureFormLogic.teamModeLabel(for: selectedTeam)
    }

    /// Draft ID for attachment staging. Always uses the form state's UUID-based draft ID
    /// (step IDs are role ID strings and cannot serve as staging directory names).
    private var activeDraftID: UUID {
        formState.draftID
    }

    private var canSubmit: Bool {
        formState.canSubmit(mode: mode)
    }

    private var taskFieldMaxHeight: CGFloat {
        QuickCaptureFormLogic.taskFieldMaxHeight(measuredFormHeight: measuredFormHeight)
    }

    // MARK: - Body

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xsPlus) {
            header
            if case .autovisorUnavailable(let reason) = mode {
                autovisorUnavailableBody(reason: reason)
            } else if case .autovisorReady(let taskID, let lastMessage) = mode {
                autovisorReadyBody(taskID: taskID, lastMessage: lastMessage)
            } else if isWorkingMode {
                if isChatWorkingMode, let taskID = effectiveTaskID {
                    chatWorkingBody(taskID: taskID)
                } else {
                    taskWorkingBody
                }
            } else if answerPayload != nil {
                answerModeBody
            } else {
                taskCreationBody
            }
        }
        // Fill the panel and top-align content — without this the VStack hugs
        // its content and NSHostingView centers it vertically, leaving an empty
        // band above the header when the user has sized the panel taller than
        // the content needs. Internal `Spacer(minLength: 0)` in
        // `taskCreationBody` still pushes the composer to the bottom because
        // the VStack now accepts the proposed fill height.
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(Spacing.s)
        // Rounded surface fill (NOT a square `.background(Color)`): in the
        // QuickCapture NSPanel the window background is clear and this rounded
        // fill IS what paints the 4pt DS corners. A plain full-frame opaque
        // `Color` background would paint the corner regions square and occlude
        // the panel's intended rounding. `.fill` is non-clipping (#50-safe — it
        // never masks the hosted composer NSScrollView). Harmless in `.sheet`
        // mode (the 4pt curve sits inside the system sheet chrome).
        .background(
            RoundedRectangle.squircle(CornerRadius.large)
                .fill(Colors.surfacePrimary)
        )
        .overlay(
            RoundedRectangle.squircle(CornerRadius.large)
                .strokeBorder(Colors.borderSubtle.opacity(0.55), lineWidth: Spacing.hairline)
        )
        .preferredColorScheme(activeTheme.preferredColorScheme)
        .fontDesign(.monospaced)
        .tint(Colors.accent)
        // Recreate the form (incl. the AppKit-resident composer NSTextView) when
        // the user switches themes. The QuickCapture panel hosts a standalone
        // NSHostingView OUTSIDE the app root's `.id(activeTheme)` scene rebuild, so
        // without this its AppKit text would keep the prior theme's colors until
        // the panel's next mode change. `activeThemeRaw` is already observed above
        // (drives `.preferredColorScheme`); the draft survives because it lives in
        // the external `formState`, not in this view's `@State`.
        .id(activeThemeRaw)
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.height
        } action: { newHeight in
            // Dampen sub-pixel oscillation. `measuredFormHeight` feeds
            // `taskFieldMaxHeight` which feeds the inner ScrollView height,
            // which in turn affects the parent's measured height — a feedback
            // loop without a threshold. First non-zero measurement is always
            // accepted (0 is the no-geometry-yet sentinel); after that only
            // ≥ 2pt deltas land so auto-layout jitter is absorbed but real
            // resize gestures still tracked.
            if let accepted = QuickCaptureFormLogic.acceptedMeasuredHeight(
                current: measuredFormHeight,
                incoming: newHeight
            ) {
                measuredFormHeight = accepted
            }
        }
        .fileImporter(
            isPresented: $isShowingFilePicker,
            allowedContentTypes: [.item],
            allowsMultipleSelection: true
        ) { result in
            if case .success(let urls) = result {
                stageAttachments(from: urls)
            }
        }
        .onAppear {
            if formState.selectedTeamID == nil {
                formState.selectedTeamID = QuickCaptureFormLogic.resolveSelectedTeam(
                    selectedTeamID: nil,
                    activeTeamID: store.snapshot?.workFolder.activeTeamID,
                    availableTeams: availableTeams
                )?.id
            }
        }
    }

    // MARK: - Answer Mode

    private var answerModeBody: some View {
        Group {
            // Only from two. One chip beside a header that already names the role is a control
            // with nothing to switch to, and the panel is narrow (its content rect starts at
            // 260pt and the user resizes it from there). It also cannot carry a
            // dot: the selected question's draft is always the one in the fields — the
            // hand-off takes it on the way in — so with a single question there is never a
            // parked reply on this task for the row to point at.
            if let session = answerSession, session.questions.count > 1 {
                RecipientChipRow(
                    chips: questionChips(session),
                    selection: session.selected.stepID,
                    badge: SupervisorAnswerFocus.waitingBadge(count: session.questions.count),
                    onSelect: { onSelectQuestion($0) })
            }
            if let payload = answerPayload {
                MacOSApprovalCardList(taskID: payload.taskID)
                askedContent(payload)
                TerminalDivider()
            }
            // No `Spacer` here on purpose. The composer hugs the question
            // directly so there is no "black band" between them at any panel
            // size: empty space lives BELOW the composer (visually a small
            // bottom margin) rather than mid-form.
            //
            // Composer carries `.layoutPriority(1)` so the VStack apportions
            // its natural height first, then the flexible question gets
            // whatever is left. This is what makes R4 hold ("composer always
            // visible regardless of panel height"): when the user shrinks the
            // panel below `header + composer`, the question collapses toward
            // zero — its internal `ScrollView` still scrolls — instead of
            // the composer falling off the bottom edge. Removing this priority
            // re-introduces complaint #6 (composer goes missing on shrink).
            MessageComposer(
                text: $formState.answerText,
                attachments: $formState.answerAttachments,
                clips: $formState.answerClippedTexts,
                showsSkillsPicker: true,
                placeholder: "Type your answer...",
                canSubmit: canSubmit,
                isSubmitting: false,
                onSubmit: onSubmit,
                onStageAttachment: { url in store.stageAttachment(url: url, draftID: activeDraftID) },
                onRemoveAttachment: { attachment in store.removeStagedAttachment(attachment) },
                filePickerBinding: $isShowingFilePicker,
                maxTextFieldHeight: taskFieldMaxHeight,
                skillsProjectRoot: store.hasRealWorkFolder ? store.workFolderURL : nil
            ) {
                quickCaptureSettingsMenu
            }
            .layoutPriority(1)
        }
    }

    // MARK: - Task Creation Mode

    private var taskCreationBody: some View {
        // Escape-to-cancel is handled at the AppKit layer via
        // `QuickCapturePanel.cancelOperation` → `onCancelKeyPressed` →
        // `QuickCaptureController.cancelDraft`. We intentionally do NOT add a
        // `.background { Button(...).keyboardShortcut(.cancelAction).hidden() }`
        // wrapper here: that ViewBuilder background sat above the scrolling
        // representable and made SwiftUI re-evaluate the form on every
        // CoreAnimation frame the inner NSScrollView emitted during trackpad
        // scroll (CLAUDE.md Swift Style #50).
        Group {
            Spacer(minLength: 0)
            MessageComposer(
                text: $formState.supervisorTask,
                attachments: $formState.attachments,
                clips: $formState.clippedTexts,
                showsSkillsPicker: true,
                placeholder: taskFieldPlaceholder,
                canSubmit: canSubmit,
                isSubmitting: false,
                onSubmit: onSubmit,
                onStageAttachment: { url in store.stageAttachment(url: url, draftID: activeDraftID) },
                onRemoveAttachment: { attachment in store.removeStagedAttachment(attachment) },
                filePickerBinding: $isShowingFilePicker,
                autofocusOnAppear: true,
                maxTextFieldHeight: taskFieldMaxHeight,
                skillsProjectRoot: store.hasRealWorkFolder ? store.workFolderURL : nil
            ) {
                quickCaptureSettingsMenu
            }
        }
    }

    // MARK: - Autovisor Modes

    private func autovisorReadyBody(taskID: Int, lastMessage: String?) -> some View {
        Group {
            MacOSApprovalCardList(taskID: taskID)
            if let lastMessage, !lastMessage.isEmpty {
                ScrollView {
                    Text(lastMessage)
                        .font(Typography.termBase)
                        .foregroundStyle(Colors.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.trailing, Spacing.m + Spacing.xxs)
                }
                .frame(maxHeight: .infinity)
            } else {
                VStack(alignment: .leading, spacing: Spacing.xs) {
                    Spacer(minLength: 0)
                    Text("Autovisor is ready. Ask about tasks, schedule, reminders, or contacts.")
                        .font(Typography.caption)
                        .foregroundStyle(Colors.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            }

            VStack(alignment: .leading, spacing: Spacing.xsPlus) {
                if formState.hasQueuedMessage(for: taskID) {
                    queuedBadge(taskID: taskID)
                }

                MessageComposer(
                    text: $formState.answerText,
                    attachments: $formState.answerAttachments,
                    clips: $formState.answerClippedTexts,
                    showsSkillsPicker: true,
                    placeholder: "Message Autovisor...",
                    canSubmit: canSubmit,
                    isSubmitting: false,
                    onSubmit: onSubmit,
                    onStageAttachment: { url in store.stageAttachment(url: url, draftID: activeDraftID) },
                    onRemoveAttachment: { attachment in store.removeStagedAttachment(attachment) },
                    filePickerBinding: $isShowingFilePicker,
                    autofocusOnAppear: true,
                    maxTextFieldHeight: taskFieldMaxHeight,
                    skillsProjectRoot: store.hasRealWorkFolder ? store.workFolderURL : nil
                ) {
                    quickCaptureSettingsMenu
                }
            }
            .layoutPriority(1)
        }
    }

    private func autovisorUnavailableBody(reason: QuickCaptureAutovisorUnavailableReason) -> some View {
        VStack(alignment: .leading, spacing: Spacing.xsPlus) {
            Spacer(minLength: 0)
            Text(reason.title)
                .font(Typography.termMd)
                .foregroundStyle(Colors.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
            Text(reason.message)
                .font(Typography.caption)
                .foregroundStyle(Colors.textSecondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: Spacing.s) {
                if reason == .disabled {
                    Button("Turn On") {
                        Task {
                            _ = await store.setAutovisorEnabled(true, by: .person)
                            QuickCaptureController.shared.refreshPanelIfVisible()
                        }
                    }
                    .buttonStyle(TerminalButtonStyle(variant: .primary, size: .compact))
                }
                if reason == .disabled || reason == .externalAgent {
                    Button("Settings…") {
                        SettingsNavigation.open(tab: .autovisor, using: openWindow)
                        QuickCaptureController.shared.dismissPanel()
                    }
                    .buttonStyle(TerminalButtonStyle(variant: .secondary, size: .compact))
                }
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    // MARK: - Header

    private var header: some View {
        VStack(alignment: .leading, spacing: Spacing.xsPlus) {
            overlayHeaderRow { targetSwitcher }
            if let payload = answerPayload {
                SupervisorAnswerHeaderView(payload: payload)
            } else if case .autovisorReady = mode {
                EmptyView()
            } else if case .autovisorUnavailable = mode {
                EmptyView()
            } else if case .taskInitializing = mode {
                workingHeader(caption: RunInitializationDisplay.caption)
            } else if case .taskWorking(let roleName, _) = mode {
                workingHeader(roleName: roleName, isCompacting: activeTaskIsCompacting)
            } else {
                overlayHeader
            }
        }
    }

    private var targetSwitcher: some View {
        HStack(spacing: Spacing.m) {
            ForEach(QuickCaptureTarget.allCases, id: \.self) { target in
                let isSelected = target == selectedTarget
                let isHovered = hoveredTarget == target
                Button {
                    onSelectTarget(target)
                } label: {
                    Text(target.displayName)
                        .font(Typography.termXs.weight(isSelected ? .semibold : .regular))
                        .foregroundStyle(
                            isSelected || isHovered ? Colors.textPrimary : Colors.textSecondary
                        )
                        .lineLimit(1)
                        .fixedSize()
                        .padding(.vertical, Spacing.xxs)
                        .frame(minHeight: 22)
                        .overlay(alignment: .bottom) {
                            Rectangle()
                                .fill(isSelected ? Colors.accent : Color.clear)
                                .frame(height: 2)
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { hovering in
                    hoveredTarget = hovering ? target : (hoveredTarget == target ? nil : hoveredTarget)
                }
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
    }

    private func overlayHeaderRow<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        HStack(alignment: .center, spacing: Spacing.s) {
            content()
                .layoutPriority(1)
            Spacer(minLength: 0)
            CloseButton(bordered: false, action: handleCancel)
                .accessibilityLabel("Close Quick Capture")
        }
        .frame(minHeight: 22)
        .background(alignment: .bottom) {
            TerminalDivider()
        }
    }

    private var overlayHeader: some View {
        HStack(spacing: 3) {
            Text("New")
                .font(Typography.termMd)
                .foregroundStyle(Colors.textSecondary)
                .lineLimit(1)
                .fixedSize()

            overlayTeamMenu

            Text(teamModeLabel)
                .font(Typography.termMd)
                .foregroundStyle(Colors.textSecondary)
                .lineLimit(1)
                .fixedSize()
        }
    }

    private var overlayTeamMenu: some View {
        Menu {
            Button {
                selectGeneratedTeamTemplate()
            } label: {
                Label("Generate Team...", systemImage: "square.grid.2x2")
            }

            Divider()

            ForEach(selectableTeams) { team in
                Button {
                    // Persist the pick as the work-folder active team (canonical
                    // mechanism, written to workfolder.json) so the choice survives
                    // panel reopens and app launches. Lightweight `setActiveTeam`,
                    // NOT `store.switchTeam` — the latter pauses the active run and
                    // rewrites the active task's team, which must not happen from a
                    // new-task form. The generated-team branch deliberately skips
                    // this (see `selectGeneratedTeamTemplate`).
                    Task {
                        await store.mutateWorkFolder { $0.setActiveTeam(team.id) }
                        withAnimation(reduceMotion ? nil : Animations.quick) {
                            formState.selectedTeamID = team.id
                        }
                    }
                } label: {
                    HStack {
                        if team.id == formState.selectedTeamID {
                            Image(systemName: "checkmark")
                        }
                        Text(team.name)
                        Text("(\(team.memberCount) members)")
                            .monospacedDigit()
                            .foregroundStyle(Colors.textSecondary)
                    }
                }
            }

            Divider()

            // Management action, below the list behind its own divider — the same
            // shape and wording as `TeamSelectorView` (Settings → Teams), so the two
            // team menus in the app read identically. Unlike "Generate Team..." above,
            // which is an inline selection that keeps the draft, this one navigates away.
            Button {
                openTeamEditorForNewTeam()
            } label: {
                Label("New Team...", systemImage: "plus")
            }
        } label: {
            // Match the DS `QuickCapture.jsx` team trigger: bold mono team
            // name in `text` (`Colors.textPrimary`) with the lavender chevron
            // as Menu's native indicator (so we don't double up). The system
            // borderless-button indicator already sits to the right of the
            // label, which is the spec's `▾` glyph position.
            Text(selectedTeam?.name ?? "Team")
                .font(Typography.termMd)
                .lineLimit(1)
                .foregroundStyle(Colors.textPrimary)
        }
        .menuStyle(.borderlessButton)
        .tint(Colors.accent)
    }

    /// Selects the "Generated Team" template. On submit, the task runs this special
    /// template which triggers background team generation via `create_team` tool call
    /// attributed to Supervisor (similar to `analyze_image`).
    ///
    /// If the Generated Team template isn't in `workFolder.teams` yet (e.g., project was
    /// bootstrapped before this template was added), creates it on-the-fly and appends.
    private func selectGeneratedTeamTemplate() {
        Task {
            var selectedID: NTMSID?
            await store.mutateWorkFolder { project in
                if let existing = project.teams.first(where: { $0.isGeneratedPlaceholder }) {
                    selectedID = existing.id
                } else {
                    let newTeam = TeamTemplateFactory.generatedTeam()
                    project.teams.append(newTeam)
                    selectedID = newTeam.id
                }
            }
            if let id = selectedID {
                withAnimation(reduceMotion ? nil : Animations.quick) {
                    formState.selectedTeamID = id
                }
            }
        }
    }

    /// Routes the user to Settings → Teams with the New Team sheet already up.
    ///
    /// Order is load-bearing:
    /// 1. **Arm first.** `TeamEditorView` may mount only as a consequence of step 2, so
    ///    the latch has to be set before the window exists.
    /// 2. Navigate through the shared `SettingsNavigation` seam — see its doc comment for
    ///    why `openWindow` alone leaves the window behind the frontmost app.
    /// 3. Release the team pin so the picker re-resolves onto whatever the user creates
    ///    (`teamSelectionAfterNewTeamNavigation` explains the generated-team exemption).
    /// 4. Dismiss the panel LAST, because it is `.floating` with `hidesOnDeactivate =
    ///    false` — it has to be ordered out after Settings has been ordered in, or it
    ///    covers the window we just raised.
    ///
    /// `dismissPanel()` and not `cancelDraft()`: the latter discards the staged-attachment
    /// draft directory, and the user is stepping out to create a team, not abandoning the
    /// task they were composing. The draft lives on `QuickCaptureFormState`, which the
    /// controller owns, so it survives the panel closing.
    private func openTeamEditorForNewTeam() {
        store.requestNewTeamSheet()
        SettingsNavigation.open(tab: .teams, using: openWindow)
        formState.selectedTeamID = QuickCaptureFormLogic.teamSelectionAfterNewTeamNavigation(
            current: formState.selectedTeamID,
            availableTeams: availableTeams
        )
        QuickCaptureController.shared.dismissPanel()
    }

    // MARK: - Task Working

    /// Whether any step of the task this overlay is showing has a compaction epoch running.
    ///
    /// Task-scoped rather than step-scoped because the overlay names one working ROLE and
    /// carries no step id — and a task has exactly one such role on screen, so "this task is
    /// compacting" and "the role named above is compacting" are the same fact here.
    private var activeTaskIsCompacting: Bool {
        guard let taskID = effectiveTaskID else { return false }
        return contextFill.compactingKeys.contains { $0.taskID == taskID }
    }

    private func workingHeader(roleName: String, isCompacting: Bool) -> some View {
        let verb = isCompacting ? "compacting" : "thinking"
        return workingHeader(
            caption: roleName.isEmpty
                ? "\(verb.capitalized)…"
                : "\(roleName) is \(verb)…")
    }

    private func workingHeader(caption: String) -> some View {
        HStack(spacing: Spacing.s) {
            Text(caption)
                .font(Typography.termMd)
                .foregroundStyle(Colors.textSecondary)
                .lineLimit(1)
        }
    }

    private var taskWorkingBody: some View {
        // Reserved preview region: fixed so the loader stays geometrically centered
        // regardless of whether a preview line is currently visible.
        // `previewLineHeight` is a `@ScaledMetric` property on the view so Dynamic Type
        // grows the reserve in lockstep with the preview Text's `.caption` font.
        let previewGap: CGFloat = Spacing.m

        return VStack(spacing: 0) {
            Spacer(minLength: 0)
            // Symmetric invisible block above — matches preview + gap below so the
            // loader's center stays fixed when streaming text appears/disappears.
            Color.clear.frame(height: previewLineHeight + previewGap)
            NTMSLoader(.large)
            Color.clear.frame(height: previewGap)
            streamingPreviewLine
                .frame(height: previewLineHeight)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Chat-mode working body: big centered loader always at the top (same visual as
    /// the non-chat `taskWorkingBody`), with the `MessageComposer` docked at the
    /// bottom for queueing the next message while the LLM is still streaming. The
    /// loader region flexes to fill whatever space the composer doesn't consume.
    /// Submit moves the draft into `formState.queuedChatMessages` and flushes
    /// automatically when the engine next reaches `.needsSupervisorInput`.
    private func chatWorkingBody(taskID: Int) -> some View {
        let previewGap: CGFloat = Spacing.m
        let hasMacOSApprovals = !MacOSApprovalCardList
            .sortedRequests(for: taskID, from: store.macOSApprovalRequests)
            .isEmpty

        return VStack(spacing: hasMacOSApprovals ? Spacing.xsPlus : 0) {
            if hasMacOSApprovals {
                ScrollView {
                    VStack(alignment: .leading, spacing: Spacing.xsPlus) {
                        MacOSApprovalCardList(taskID: taskID)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: 0) {
                    Spacer(minLength: 0)
                    Color.clear.frame(height: previewLineHeight + previewGap)
                    NTMSLoader(.large)
                    Color.clear.frame(height: previewGap)
                    streamingPreviewLine
                        .frame(height: previewLineHeight)
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            VStack(alignment: .leading, spacing: Spacing.xsPlus) {
                if formState.hasQueuedMessage(for: taskID) {
                    queuedBadge(taskID: taskID)
                }

                MessageComposer(
                    text: $formState.answerText,
                    attachments: $formState.answerAttachments,
                    clips: $formState.answerClippedTexts,
                    showsSkillsPicker: true,
                    placeholder: formState.hasQueuedMessage(for: taskID)
                        ? "Replace queued message..."
                        : "Type to queue a message...",
                    canSubmit: canSubmit,
                    isSubmitting: false,
                    onSubmit: onSubmit,
                    onStageAttachment: { url in store.stageAttachment(url: url, draftID: activeDraftID) },
                    onRemoveAttachment: { attachment in store.removeStagedAttachment(attachment) },
                    filePickerBinding: $isShowingFilePicker,
                    maxTextFieldHeight: taskFieldMaxHeight,
                    skillsProjectRoot: store.hasRealWorkFolder ? store.workFolderURL : nil
                ) {
                    quickCaptureSettingsMenu
                }
            }
        }
    }

    private func queuedBadge(taskID: Int) -> some View {
        HStack(spacing: Spacing.xs) {
            Image(systemName: "tray.and.arrow.up")
                .font(Typography.term2xs)
                .foregroundStyle(Colors.accent)
            Text("Queued — sends on next input")
                .font(Typography.caption)
                .foregroundStyle(Colors.textSecondary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
                .help("Queued — will send when the team asks for input")
            Spacer()
            Button {
                store.messageQueue.discardQueuedChatMessage(taskID: taskID)
            } label: {
                Image(systemName: "xmark")
                    .font(Typography.term2xs.weight(.semibold))
                    .foregroundStyle(isDiscardQueueHovered ? Colors.error : Colors.textSecondary)
                    .frame(width: 20, height: 20)
                    .background(
                        isDiscardQueueHovered ? Colors.errorTint : Color.clear,
                        ignoresSafeAreaEdges: []
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { isDiscardQueueHovered = $0 }
            .accessibilityLabel("Discard queued message")
            .help("Discard the queued message")
        }
        .padding(.horizontal, Spacing.s)
        .padding(.vertical, Spacing.xs)
        .background(
            Rectangle()
                .fill(Colors.accentTint)
        )
        .overlay(
            Rectangle()
                .strokeBorder(Colors.accentBorder, lineWidth: Spacing.hairline)
        )
    }

    /// Single-line live preview of the currently streaming model content.
    /// Mirrors the activity feed's polling pattern in `TeamActivityFeedView.messageBubble`
    /// (including the reduce-motion rate). Only the Text polls — the loader and layout
    /// spacers stay outside TimelineView so they aren't rebuilt on every tick.
    private var streamingPreviewLine: some View {
        TimelineView(.periodic(from: .now, by: reduceMotion ? 1.0 : 0.15)) { _ in
            // ONE evaluation per tick. `currentStreamingLine` was spelled twice — once
            // for the `Text` and once as the `.animation(_, value:)` argument — and a
            // modifier's value argument is evaluated on every body pass just like the
            // content is (CLAUDE.md #113, one modifier over). At 6.7 Hz over a buffer
            // that grows for the whole model turn, the second evaluation was pure waste
            // paid to SUPPRESS an animation.
            let line = currentStreamingLine ?? ""
            Text(line)
                .font(Typography.caption)
                .foregroundStyle(Colors.textSecondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.horizontal, Spacing.s)
                .animation(nil, value: line)
        }
    }

    /// Resolves the step-ID for the currently running step in the active task, then
    /// returns the most informative single-line summary of its streaming state.
    ///
    /// `streamingContent` returns `Optional("")` (not nil) between `beginStreaming` and
    /// the first content chunk, so a naive `?? thinking` fallback would never fire —
    /// we explicitly check emptiness via `lastNonEmptyLine` before falling through.
    ///
    /// Thinking text is not token-cleaned at source (`appendThinking` in
    /// `StreamingPreviewManager` skips the `ModelTokenCleaner` call that `append` uses),
    /// so we strip tokens here before displaying.
    ///
    /// Returns nil when nothing is streaming — tool execution gaps, team meetings
    /// (meetings stream locally in `MeetingStreamingService`, not via `StreamingPreviewManager`),
    /// or between role transitions. The preview line simply disappears.
    private var currentStreamingLine: String? {
        guard let taskID = effectiveTaskID, let stepID = runningStepID else { return nil }
        return Self.resolveStreamingLine(
            content: streamingManager.streamingContent(stepID: stepID, taskID: taskID),
            thinking: streamingManager.streamingThinking(stepID: stepID, taskID: taskID)
        )
    }

    /// Pure resolution of content/thinking into a single displayed line.
    /// Extracted from `currentStreamingLine` so it can be exercised directly
    /// without standing up a SwiftUI view + environment (see `#if DEBUG`
    /// accessors below and `QuickCaptureFormViewLogicTests`).
    ///
    /// Contract: prefer content over thinking, skip both the `Optional("")`
    /// pre-first-chunk state and any whitespace-only chunks, strip Harmony
    /// tokens from thinking (`appendThinking` in `StreamingPreviewManager`
    /// doesn't clean at source), return nil when nothing displayable.
    private static func resolveStreamingLine(content: String?, thinking: String?) -> String? {
        if let content, let line = lastNonEmptyLine(in: content) {
            return line
        }
        if let thinking, let line = lastNonEmptyCleanedLine(in: thinking) {
            return line
        }
        return nil
    }

    /// A `.running` step in the active task's latest run, or nil if none.
    ///
    /// Multiple steps can be `.running` concurrently: `TeamEngine.startRoles`
    /// (`TeamEngine+RoleTasks.swift`) spawns every ready role in parallel, so any
    /// team whose dependency graph has parallel branches (e.g. FAANG: UXR + UXD + PM
    /// after Supervisor Task) will have several steps streaming at once. This picks
    /// whichever `.running` step happens to come first in `run.steps` array order —
    /// arbitrary and non-deterministic across runs. Acceptable because the preview
    /// is decorative; do not rely on this for logic that needs to target a specific
    /// step. If a deterministic choice is ever needed, tie-break by most-recent
    /// streaming activity or by the currently selected role.
    private var runningStepID: String? {
        effectiveTask?
            .latestRun?
            .steps
            .first(where: { $0.status == .running })?
            .id
    }

    /// Returns the last non-empty trimmed line from a multi-line streaming chunk,
    /// or nil if the text is empty/whitespace-only. Picking the last line shows the
    /// user what was most recently appended rather than a stale first heading.
    ///
    /// Walks BACKWARDS. The spelling this replaces was
    /// `text.trimmingCharacters(…).split(whereSeparator: \.isNewline).reversed()`, which
    /// allocates a full copy of the buffer AND an array of every line in it to answer a
    /// question about the tail. This runs inside a `TimelineView(.periodic(by: 0.15))`
    /// over a buffer that grows for the length of a model turn — Θ(N) per tick at 6.7 Hz
    /// is Θ(N²) across the turn, on the MainActor, and it is paid even when nothing
    /// changed because the driver is a timer, not an event.
    private static func lastNonEmptyLine(in text: String) -> String? {
        lastNonEmptyLine(in: text) { String($0) }
    }

    /// `lastNonEmptyLine` with Harmony tokens stripped from the CANDIDATE line rather
    /// than from the whole buffer (`appendThinking` in `StreamingPreviewManager` skips
    /// the cleaner that `append` applies, so thinking arrives raw).
    ///
    /// Per-line stripping is equivalent to stripping the whole buffer and then taking the
    /// last non-empty line, because `ModelTokenCleaner` refuses to delete any span
    /// carrying a newline (`isTokenSpan`): every span it removes lies inside one line, so
    /// a pass started at a line boundary pairs openers with closers exactly as the
    /// whole-buffer pass does over that line. That is an argument, and an earlier wave
    /// was wrong with the same one about a windowed EDIT — so it is MEASURED instead, by
    /// randomised token-dense vectors in `QuickCaptureFormViewLogicTests`.
    ///
    /// The fallback to the previous line is load-bearing: a line that is nothing but a
    /// sentinel becomes empty once stripped, and the pre-strip walk would otherwise stop
    /// on it and show a blank preview.
    private static func lastNonEmptyCleanedLine(in text: String) -> String? {
        lastNonEmptyLine(in: text) { ModelTokenCleaner.stripTokens(String($0)) }
    }

    /// Shared backward walk: last line whose `transform` leaves something non-blank.
    ///
    /// The inner scan is spelled as an explicit index loop rather than
    /// `lastIndex(where: \.isNewline)` so the characters it examines can be COUNTED —
    /// the property this whole change exists for is invisible in the returned value
    /// (both spellings return the same line), so it needs a work bound, and a work bound
    /// needs a counter inside the mechanism (CLAUDE.md #62).
    private static func lastNonEmptyLine(
        in text: String, transform: (Substring) -> String
    ) -> String? {
        var end = text.endIndex
        while end > text.startIndex {
            var lineStart = end
            while lineStart > text.startIndex {
                let previous = text.index(before: lineStart)
                #if DEBUG
                StreamingLineScanProbe.noteExamined()
                #endif
                if text[previous].isNewline { break }
                lineStart = previous
            }
            let candidate = transform(text[lineStart..<end])
                .trimmingCharacters(in: .whitespaces)
            if !candidate.isEmpty { return candidate }
            guard lineStart > text.startIndex else { break }
            end = text.index(before: lineStart)
        }
        return nil
    }

    // MARK: - Question Chips

    /// One pill per question waiting on this task, in the inbox's order.
    ///
    /// The dot is read from the draft store rather than tracked here: an entry exists exactly
    /// when NO composer holds that branch's content (take-and-return), which is the same fact
    /// the docked composer's parked rows render. The two surfaces cannot disagree about which
    /// question is holding an unfinished reply because neither of them decides it.
    private func questionChips(_ session: SupervisorAnswerSession) -> [RecipientChip<String>] {
        let parked = Set(formState.answerDraftStore.keys(forTask: session.selected.taskID))
        return session.questions.map { payload in
            RecipientChip(
                id: payload.stepID,
                label: payload.roleDefinition?.name ?? payload.role.displayName,
                icon: payload.roleDefinition?.icon ?? "person",
                tint: payload.roleDefinition?.resolvedTintColor ?? Colors.accent,
                hasUnsentDraft: parked.contains(QuickCaptureFormState.draftKey(for: payload)))
        }
    }

    // MARK: - Asked Content

    /// What the role asked: the question, plus the questionnaire when it asked one.
    ///
    /// Both inside ONE scroll area, and that area has no height floor and no measured cap.
    /// Neither is an oversight: the composer's `.layoutPriority(1)` in `answerModeBody`
    /// already guarantees the field's visibility, so a floor here would re-introduce overflow
    /// at minimum panel size (complaint #6) — the asked content is the give-first piece per
    /// R4. And a `measuredFormHeight`-derived cap with an `onGeometryChange` on the content
    /// would close a measurement loop and make the panel breathe. `maxHeight: .infinity` lets
    /// the ScrollView absorb whatever the VStack hands it, questionnaire included.
    ///
    /// The card's answer binds to `formState`, never to this view's state: the panel re-hosts
    /// its `NSHostingView` whenever the resolved mode changes identity, and a half-filled form
    /// in `@State` would blank itself mid-fill.
    private func askedContent(_ payload: SupervisorAnswerPayload) -> some View {
        ScrollView {
            // The same gap the composer leaves between a question's headline and its form —
            // read from the card rather than spelled again, since the two hosts had drifted
            // 4pt apart on a rhythm the card itself sets at 12 between its questions.
            VStack(alignment: .leading, spacing: SupervisorInquiryCard.headlineGap) {
                Text(payload.question)
                    .font(Typography.termBase)
                    .foregroundStyle(Colors.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)

                if let inquiry = payload.inquiry {
                    SupervisorInquiryCard(inquiry: inquiry, draft: $formState.answerInquiry)
                } else if SupervisorQuestionnaireRequest.isAvailable(
                    inquiry: payload.inquiry, askCallID: payload.askCallID)
                {
                    // Same slot the form's card occupies: options to pick from when the role
                    // asked for them, the button that asks for them when it did not. It stays
                    // in the body here rather than moving to the panel header the way the
                    // composer's does — the panel's content rect starts at 260pt, where the
                    // header is already the role's name plus a close control.
                    QuestionnaireRequestButton(action: onRequestQuestionnaire)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            // Keep trailing tags (`PICK ONE` / `PICK ANY` / `FREE TEXT`) clear of the macOS
            // overlay scrollbar track when the questionnaire overflows vertically.
            .padding(.trailing, Spacing.m + Spacing.xxs)
            .padding(.bottom, Spacing.s)
        }
        .frame(maxHeight: .infinity)
    }

    private var taskFieldPlaceholder: String {
        QuickCaptureFormLogic.taskFieldPlaceholder(for: selectedTeam)
    }

    // Cancels dictation on Escape, so the mic doesn't keep recording after the
    // panel closes.
    //
    // There is deliberately no `handleSubmit` twin. Every submit here goes through
    // `MessageComposer`, which already flushes pending dictation before calling
    // `onSubmit` — wrapping it a second time only meant the outer call always found
    // the session idle (the inner flush had just reset it) and spent an extra
    // MainActor hop on the button's hot path to discover that. One owner of the
    // flush, and it is the composer that owns the field being dictated into.
    private func handleCancel() { dictation.flushAndThen(onCancel) }

    // MARK: - Settings Menu

    private var quickCaptureSettingsMenu: some View {
        let controller = QuickCaptureController.shared
        return EmbedFilesSettingsButton {
            Toggle("Keep open in chat mode", isOn: Binding(
                get: { controller.keepOpenInChat },
                set: { controller.keepOpenInChat = $0 }
            ))
            .toggleStyle(.terminal)
        }
    }

    // MARK: - Helpers

    private func stageAttachments(from urls: [URL]) {
        let isAnswerMode = mode.composerBindsAnswerBuckets
        for url in urls {
            let didAccess = url.startAccessingSecurityScopedResource()
            defer {
                if didAccess {
                    url.stopAccessingSecurityScopedResource()
                }
            }

            if let attachment = store.stageAttachment(url: url, draftID: activeDraftID) {
                if isAnswerMode {
                    if !formState.answerAttachments.contains(attachment) {
                        formState.answerAttachments.append(attachment)
                    }
                } else {
                    if !formState.attachments.contains(attachment) {
                        formState.attachments.append(attachment)
                    }
                }
            }
        }
    }
}

/// Mirrors `NanoTeamsApp`'s scene-root theme/design modifiers for the standalone
/// `QuickCapturePanel` `NSHostingView`, keeping color scheme, accent tint, mono font,
/// terminal toggle style, and theme-switch rebuild live across Settings theme changes.
struct QuickCapturePanelThemeHost<Content: View>: View {
    let content: Content
    @AppStorage(UserDefaultsKeys.activeTheme)
    private var activeThemeRaw: String = Theme.defaultTheme.rawValue

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    private var activeTheme: Theme {
        Theme(rawValue: activeThemeRaw) ?? Theme.defaultTheme
    }

    var body: some View {
        content
            .preferredColorScheme(activeTheme.preferredColorScheme)
            .fontDesign(.monospaced)
            .toggleStyle(.terminal)
            .tint(Colors.accent)
            .id(activeThemeRaw)
    }
}

#if DEBUG
extension QuickCaptureFormView {
    /// Test accessor for the pure single-line extractor. Mirrors the production
    /// call site in `resolveStreamingLine`.
    static func _testLastNonEmptyLine(in text: String) -> String? {
        lastNonEmptyLine(in: text)
    }

    /// Test accessor for the content→thinking resolution logic. Lets unit tests
    /// exercise both the `Optional("")` pre-first-chunk fall-through and the
    /// `appendThinking` token-cleaning asymmetry without constructing the full
    /// SwiftUI view + `StreamingPreviewManager` environment.
    static func _testResolveStreamingLine(content: String?, thinking: String?) -> String? {
        resolveStreamingLine(content: content, thinking: thinking)
    }
}

#endif

#if DEBUG
/// Work-bound seam for the Quick Capture streaming preview's backward line walk: how
/// many characters it EXAMINED since the last reset.
///
/// The preview is driven by `TimelineView(.periodic(by: 0.15))` — a timer, not an event —
/// over a buffer that grows for the length of a model turn. The spelling this replaced
/// (`trimmingCharacters` + `split(whereSeparator:)` over the whole buffer, TWICE per tick)
/// returned exactly the same line, so no behavioural test can tell the two apart. Only a
/// count can, and it has to be taken inside the walk (CLAUDE.md #62).
nonisolated enum StreamingLineScanProbe {
    private static let _examined = Atomic<Int>(0)
    static func noteExamined() { _examined.wrappingAdd(1, ordering: .relaxed) }
    static func examined() -> Int { _examined.load(ordering: .relaxed) }
    static func reset() { _examined.store(0, ordering: .relaxed) }
}
#endif
