import AppKit
import SwiftUI

/// Quiet single-line Watchtower strip for the Autovisor with the sole inline `[x]`/`[ ]`
/// toggle and an expandable goal, memory, and message-composer drawer when enabled.
///
/// Stays mounted whenever `store.hasRealWorkFolder` is true (both ON and OFF) for spatial
/// permanence so toggling never jumps surrounding content. Lives in its own leaf subview
/// so snapshot churn while the manager is "Reviewing…" re-renders only this strip
/// (CLAUDE.md #11).
///
/// Setup intercept: an OFF→ON click routes to the Autovisor setup pane instead of enabling
/// in place when `store.autovisorRequiresSetupBeforeEnabling` is true (no manager yet, or
/// the goal is still the seeded `AutovisorConstants.defaultGoal` placeholder). Turning OFF
/// is never intercepted.
struct WatchtowerAutovisorCard: View {
    @Environment(NTMSOrchestrator.self) private var store
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var messageDraft = ""
    @State private var attachments: [StagedAttachment] = []
    @State private var clippedTexts: [Clip] = []
    @State private var composerDraftID = UUID()
    @State private var goalDraft = ""
    @State private var hasSeeded = false
    @State private var goalSaveTask: Task<Void, Never>?
    @State private var lastSyncedGoal: String?
    @State private var memoryDraft = ""
    @State private var memorySaveTask: Task<Void, Never>?
    @State private var lastSyncedMemory: String?
    /// Mirrored from `AutovisorGoalComposer`'s improve stream — suspends this card's
    /// debounced goal autosave while the rewrite streams.
    @State private var isImprovingGoal = false
    @State private var stripWidth: CGFloat? = nil
    @AppStorage(UserDefaultsKeys.watchtowerAutovisorExpanded) private var isExpanded = false

    /// Below this width (e.g. 240pt Watchtower beside a 200pt sidebar), drop the inline
    /// goal summary and shorten `Goal & memory ▾` → `Goal ▾` so the power toggle never clips.
    nonisolated static let compactHeaderBreakpoint: CGFloat = 340

    nonisolated static func isCompactHeader(forWidth width: CGFloat?) -> Bool {
        WatchtowerLayout.isWidthBelow(width, breakpoint: compactHeaderBreakpoint)
    }

    private var isEnabled: Bool { store.workFolder?.settings.autovisorEnabled ?? false }
    private var driver: AutovisorDriver { store.workFolder?.settings.autovisorDriver ?? .builtInModel }
    private var needsSetup: Bool { store.autovisorRequiresSetupBeforeEnabling }

    private var presentation: WatchtowerAutovisorCardPresentation {
        _ = store.hostedMCPAgentsRevision
        _ = store.lastExternalAutovisorActivityAt
        return WatchtowerAutovisorCardPresentation.build(
            driver: driver,
            isEnabled: isEnabled,
            agents: store.hostedMCPAgentStore.agents,
            latestActivityAgentLabel: store.externalActivityLog.entries.last?.agentLabel
        )
    }

    private var canSubmit: Bool {
        !messageDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !attachments.isEmpty
            || !clippedTexts.isEmpty
    }

    private func canExpand(_ current: WatchtowerAutovisorCardPresentation) -> Bool {
        current.showsGoalSection || current.showsMemorySection || current.showsMessageComposer
    }

    var body: some View {
        if AutovisorPolicy.canEnable(hasRealWorkFolder: store.hasRealWorkFolder) {
            let current = presentation
            VStack(alignment: .leading, spacing: 0) {
                stripHeader(current)
                if isExpanded && canExpand(current) {
                    TerminalDivider()
                    card(current)
                        .background(Colors.surfaceCard)
                }
            }
            .background(Colors.surfacePrimary)
            .overlay(alignment: .bottom) {
                TerminalDivider()
            }
            .onAppear(perform: seed)
            .onChange(of: store.workFolder?.id) { _, _ in
                goalSaveTask?.cancel()
                memorySaveTask?.cancel()
                seed()
            }
            // Keep `isExpanded` intact when `isEnabled` flips false: `canExpand(current)`
            // already hides the drawer while disabled, so switching to a folder with
            // Autovisor off or hitting auto-off does not wipe the saved disclosure state.
            // The user edits goal here; nothing else writes it — but if it's
            // changed elsewhere (Settings), keep this editor in sync.
            .onChange(of: store.workFolder?.settings.autovisorGoal) { _, new in
                if let new {
                    lastSyncedGoal = new
                    if new != goalDraft { goalDraft = new }
                }
            }
            // Memory is also written by the manager (update_scratchpad) and from
            // Settings; re-seed the editor when the persisted value diverges from the
            // draft. The `new != memoryDraft` guard breaks the commit→seed loop — it
            // does NOT detect an in-progress edit, so a manager write can still replace
            // an unsaved draft (same live-sync tradeoff Settings accepts).
            .onChange(of: store.workFolder?.settings.autovisorMemory) { _, new in
                if let new {
                    lastSyncedMemory = new
                    if new != memoryDraft { memoryDraft = new }
                }
            }
        }
    }

    private var activeGoalText: String {
        hasSeeded ? goalDraft : (store.workFolder?.settings.autovisorGoal ?? "")
    }

    /// Human-readable one-line summary for the collapsed strip — never dumps a raw
    /// multi-paragraph preset system prompt across Watchtower.
    private var goalSummary: String {
        let goal = activeGoalText
        if let preset = AutovisorGoalPresets.matching(goal) {
            return preset.name
        }
        if AutovisorPolicy.goalIsUnset(goal) {
            return "No goal set"
        }
        let firstLine = goal
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty })
        return firstLine ?? "No goal set"
    }

    private var builtInSecondaryLabel: String {
        if isEnabled { return goalSummary }
        if AutovisorPolicy.goalIsUnset(activeGoalText) { return "No goal set" }
        return "Off"
    }

    private func handleToggleTap() {
        if !isEnabled && needsSetup {
            NotificationCenter.default.post(name: .navigateToAutovisor, object: nil)
            return
        }
        let next = !isEnabled
        Task { await store.setAutovisorEnabled(next) }
    }

    private var toggleCopy: (help: String, accessibilityHint: String) {
        if isEnabled {
            return ("Autovisor is on — click to turn off", "Turns Autovisor off")
        }
        if needsSetup {
            return ("Set up Autovisor — pick a goal first", "Opens the Autovisor setup pane")
        }
        return ("Autovisor is off — click to turn on", "Turns Autovisor on")
    }

    private var toggleHelpText: String { toggleCopy.help }
    private var toggleAccessibilityHint: String { toggleCopy.accessibilityHint }

    private func stripIconColor(for current: WatchtowerAutovisorCardPresentation) -> Color {
        if current.showsExternalDriverRow { return Colors.cyan }
        if current.isEnabled { return Colors.accent }
        return Colors.textSecondary
    }

    private func stripHeader(_ current: WatchtowerAutovisorCardPresentation) -> some View {
        let compact = Self.isCompactHeader(forWidth: stripWidth)
        let summaryHelp = current.showsExternalDriverRow ? current.driverHeadline : goalSummary
        return HStack(spacing: compact ? Spacing.xs : Spacing.xsPlus) {
            Image(systemName: AutovisorConstants.symbolName)
                .font(Typography.termSm)
                .foregroundStyle(stripIconColor(for: current))
                .accessibilityHidden(true)

            Text(current.showsExternalDriverRow ? "External" : "Autovisor")
                .font(Typography.termSm.weight(.medium))
                .foregroundStyle(current.isEnabled ? Colors.textPrimary : Colors.textSecondary)
                .lineLimit(1)
                .fixedSize()
                .help(summaryHelp)

            if !compact {
                Text("·")
                    .font(Typography.termSm)
                    .foregroundStyle(Colors.textSecondary)
                    .lineLimit(1)
                    .fixedSize()

                Text(current.showsExternalDriverRow ? current.agentLabel : builtInSecondaryLabel)
                    .font(Typography.termSm)
                    .foregroundStyle(Colors.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(summaryHelp)
            }

            Spacer(minLength: compact ? Spacing.xs : Spacing.small)

            if current.showsExternalDriverRow {
                Button {
                    NotificationCenter.default.post(name: .navigateToAutovisor, object: nil)
                } label: {
                    Text("Open →")
                        .font(Typography.termXs)
                        .foregroundStyle(Colors.accent)
                        .lineLimit(1)
                        .fixedSize()
                }
                .buttonStyle(.plain)
                .contentShape(Rectangle())
            } else if !current.isEnabled && needsSetup {
                Button {
                    NotificationCenter.default.post(name: .navigateToAutovisor, object: nil)
                } label: {
                    Text("Set up →")
                        .font(Typography.termXs)
                        .foregroundStyle(Colors.accent)
                        .lineLimit(1)
                        .fixedSize()
                }
                .buttonStyle(.plain)
                .contentShape(Rectangle())
            }

            if canExpand(current) {
                let expandLabel = (compact || current.showsExternalDriverRow)
                    ? "Goal ▾"
                    : "Goal & memory ▾"
                Button {
                    withAnimation(reduceMotion ? nil : Animations.quick) {
                        isExpanded.toggle()
                    }
                } label: {
                    Text(isExpanded ? "Hide ▴" : expandLabel)
                        .font(Typography.termXs)
                        .foregroundStyle(Colors.textSecondary)
                        .lineLimit(1)
                        .fixedSize()
                }
                .buttonStyle(.plain)
                .contentShape(Rectangle())
            }

            if !current.showsExternalDriverRow || current.showsPowerToggle {
                inlineToggle(isOn: current.isEnabled)
            }
        }
        .padding(.horizontal, compact ? Spacing.small : Spacing.medium)
        .frame(height: 32)
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .clipped()
        .background(Colors.surfacePrimary)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { newWidth in
            guard newWidth.isFinite, newWidth > 0 else { return }
            if abs((stripWidth ?? 0) - newWidth) > 0.5 {
                stripWidth = newWidth
            }
        }
    }

    private func inlineToggle(isOn: Bool) -> some View {
        Button(action: handleToggleTap) {
            Text(isOn ? TerminalGlyph.checkedBox : TerminalGlyph.uncheckedBox)
                .font(Typography.termXs.weight(.medium))
                .foregroundStyle(isOn ? Colors.accent : Colors.textSecondary)
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, Spacing.xs)
                .frame(minHeight: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(toggleHelpText)
        .accessibilityLabel("Autovisor")
        .accessibilityValue(isOn ? "On" : "Off")
        .accessibilityHint(toggleAccessibilityHint)
        .accessibilityAddTraits(isOn ? [.isSelected] : [])
    }

    private func card(_ current: WatchtowerAutovisorCardPresentation) -> some View {
        VStack(alignment: .leading, spacing: Spacing.xsPlus) {
            if current.showsGoalSection {
                goalSection
            }
            if current.showsMemorySection {
                memorySection
            }
            if current.showsMessageComposer {
                composer
            }
        }
        .padding(.horizontal, Spacing.medium)
        .padding(.vertical, Spacing.small)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private static let editorMaxLines = 8
    private static let memoryMinLines = 4
    private static let memoryFont: NSFont = .monospacedSystemFont(ofSize: 13, weight: .regular)

    private static var goalMaxHeight: CGFloat {
        ceil(EditableMessageTextView.height(lines: editorMaxLines, font: EditableMessageTextView.defaultFont))
    }

    private static let memoryLineHeight: CGFloat = ceil(NSLayoutManager().defaultLineHeight(for: memoryFont))

    private static var memoryMinContentHeight: CGFloat {
        memoryLineHeight * CGFloat(memoryMinLines)
    }

    private static var memoryMaxBoxHeight: CGFloat {
        memoryLineHeight * CGFloat(editorMaxLines) + InputSurface.Density.editor.verticalInset * 2
    }

    private var goalSection: some View {
        VStack(alignment: .leading, spacing: Spacing.xxs) {
            // Sibling of MonoLabel, not a child — MonoLabel combines its subtree
            // for accessibility, which would drop the button's action.
            HStack(spacing: Spacing.xs) {
                MonoLabel(text: "Goal", size: .xs)
                AutovisorGoalLintTip(goal: goalDraft, font: Typography.term2xs)
                Spacer(minLength: 0)
            }
            .infoTipHoverScope()
            // Quick Capture-style composer minus the send button. Capped to a whole
            // line count so a long goal scrolls internally without clipping mid-glyph.
            AutovisorGoalComposer(
                text: $goalDraft,
                isImproving: $isImprovingGoal,
                maxTextFieldHeight: Self.goalMaxHeight
            )
            // Suppress debounced autosave while the improve stream mutates
            // goalDraft; the trailing save fires once on stream end.
            .onChange(of: goalDraft) { _, newValue in
                guard !isImprovingGoal else { return }
                commitGoal(newValue)
            }
        }
        .onChange(of: isImprovingGoal) { _, improving in
            if improving {
                goalSaveTask?.cancel()
            } else {
                commitGoal(goalDraft)
            }
        }
    }

    private var memorySection: some View {
        VStack(alignment: .leading, spacing: Spacing.xxs) {
            MonoLabel(text: "Memory", size: .xs)
            TextEditor(text: $memoryDraft)
                .font(Typography.termBase)
                .inputSurface(.editor, minHeight: Self.memoryMinContentHeight)
                .frame(maxHeight: Self.memoryMaxBoxHeight)
                .onChange(of: memoryDraft) { _, newValue in commitMemory(newValue) }
        }
    }

    private var composer: some View {
        MessageComposer(
            text: $messageDraft,
            attachments: $attachments,
            clips: $clippedTexts,
            placeholder: "Message Autovisor…",
            canSubmit: canSubmit,
            isSubmitting: false,
            onSubmit: { send() },
            onStageAttachment: { url in store.stageAttachment(url: url, draftID: composerDraftID) },
            onRemoveAttachment: { attachment in store.removeStagedAttachment(attachment) },
            skillsProjectRoot: store.hasRealWorkFolder ? store.workFolderURL : nil
        )
    }

    private func seed() {
        let goal = store.workFolder?.settings.autovisorGoal ?? ""
        let memory = store.workFolder?.settings.autovisorMemory ?? ""
        lastSyncedGoal = goal
        lastSyncedMemory = memory
        goalDraft = goal
        memoryDraft = memory
        hasSeeded = true
    }

    private func scheduleDebouncedCommit(
        _ newValue: String,
        task: inout Task<Void, Never>?,
        lastSynced: inout String?,
        currentValue: @escaping @MainActor () -> String?,
        write: @escaping @MainActor (String) async -> Void
    ) {
        task?.cancel()
        if newValue == lastSynced { return }
        lastSynced = nil
        guard hasSeeded,
              let folderID = store.workFolder?.id,
              currentValue() != newValue else { return }
        task = Task {
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled, store.workFolder?.id == folderID else { return }
            if currentValue() != newValue {
                await write(newValue)
            }
        }
    }

    /// Debounced write-through to `settings.autovisorGoal` (mirrors the editor
    /// in AutovisorSettingsView). Skips initial/external `seed()` writes and pins
    /// the deferred commit to the originating work folder so mounting already
    /// expanded cannot overwrite newer edits or another folder after unmount.
    private func commitGoal(_ newValue: String) {
        scheduleDebouncedCommit(
            newValue,
            task: &goalSaveTask,
            lastSynced: &lastSyncedGoal,
            currentValue: { store.workFolder?.settings.autovisorGoal },
            write: { await store.updateAutovisorGoal($0) }
        )
    }

    /// Debounced write-through to `settings.autovisorMemory`. The manager writes
    /// here too via `update_scratchpad`; both funnel through `updateAutovisorMemory`.
    private func commitMemory(_ newValue: String) {
        scheduleDebouncedCommit(
            newValue,
            task: &memorySaveTask,
            lastSynced: &lastSyncedMemory,
            currentValue: { store.workFolder?.settings.autovisorMemory },
            write: { await store.updateAutovisorMemory($0) }
        )
    }

    private func send() {
        // Clear + confirm ONLY when the message was actually queued (e.g. the manager
        // task must exist) — otherwise leave the draft + staged files intact. Gating
        // logic lives in the pure, unit-tested `AutovisorComposerSend`.
        let outcome = AutovisorComposerSend.evaluate(
            text: messageDraft,
            hasAttachments: !attachments.isEmpty,
            hasClips: !clippedTexts.isEmpty,
            queue: { trimmed in store.sendMessageToAutovisor(trimmed, attachments: attachments, clippedTexts: clippedTexts.texts) }
        )
        guard outcome == .cleared else { return }
        messageDraft = ""
        attachments = []
        clippedTexts = []
        composerDraftID = UUID()   // fresh staging dir for the next message
        // "queued", not "delivered": the manager drains the queue on its next
        // iteration (matches TeamActivityComposer's wording for the same mechanism).
        store.lastInfoMessage = "Message queued for Autovisor."
    }
}
