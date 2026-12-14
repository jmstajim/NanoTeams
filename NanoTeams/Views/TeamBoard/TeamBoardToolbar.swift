import AppKit
import SwiftUI

// MARK: - Top-Bar Action Components

/// Action-button vars composed into the `TeamBoardTopBar`'s right cluster
/// (Pass 28 dropped the native `.toolbar` block — the in-view TopBar is now
/// the sole navbar). Each returns a `Button` with `Label("name",
/// systemImage: "…")`; the TopBar forces `.labelStyle(.iconOnly)` and the
/// flat `NavbarIconButtonStyle` via the env at its actions slot.
extension TeamBoardView {

    /// Single icon toggle in the top bar for showing/hiding the right Graph / Inspector pane.
    /// Reflects whether the rail is actually rendered (`isRendered`), and when the board is too
    /// narrow for the split (e.g. a 440pt window with sidebar open), collapses the sidebar so
    /// Chat + Graph immediately appear side by side.
    func rightPanelToggleButton(isRendered: Bool) -> some View {
        Button {
            let outcome = TeamBoardView.toggleRightPanel(
                isGraphPanelVisible: isGraphPanelVisible,
                availableWidth: boardWidth
            )
            withAnimation(reduceMotion ? nil : Animations.quick) {
                isGraphPanelVisible = outcome.nextGraphPanelVisible
            }
            if outcome.shouldCollapseSidebar {
                NotificationCenter.default.post(name: .toggleSidebar, object: nil)
            }
        } label: {
            if isRendered {
                Label("Hide Side Panel", systemImage: "sidebar.right")
                    .foregroundStyle(Colors.accent)
            } else {
                Label("Show Side Panel", systemImage: "sidebar.right")
            }
        }
        .help(isRendered ? "Hide side panel" : "Show side panel")
        .accessibilityAddTraits(isRendered ? [.isSelected] : [])
    }

    /// "Run now" — Autovisor board only.
    @ViewBuilder
    func autovisorRunNowButton(ctx: BoardContext) -> some View {
        if isAutovisorBoard, !ctx.isHistorical, let task {
            Button {
                Task { await store.startAutovisorPass(taskID: task.id, force: true) }
            } label: {
                Label("Run now", systemImage: "play")
            }
            .help("Run now — restart the Autovisor review pass immediately (abandons a pass in progress)")
        }
    }

    @ViewBuilder
    func acceptTaskButton(ctx: BoardContext) -> some View {
        if !ctx.isHistorical,
           let task,
           task.isReadyForFinalAcceptance {
            if ctx.team.requiresSupervisorFinalReview {
                Button {
                    isShowingFinalReviewSheet = true
                } label: {
                    Label("Review Task", systemImage: "eye.circle")
                        .foregroundStyle(Colors.purple)
                }
                .help("Open Supervisor Final Review")
            } else {
                Button {
                    Task { _ = await store.closeTask(taskID: task.id) }
                } label: {
                    Label("Accept Task", systemImage: "checkmark.circle")
                        .foregroundStyle(Colors.purple)
                }
                .help("Accept completed task and mark as Done")
            }
        }
    }

    @ViewBuilder
    func automationButton(ctx: BoardContext) -> some View {
        if !ctx.isHistorical, let task {
            let isActive = (task.recurrence?.isEnabled == true) || (task.runTimeoutSeconds != nil)
            Button {
                isShowingAutomationSheet = true
            } label: {
                Label("Automation", systemImage: "arrow.triangle.2.circlepath")
                    .foregroundStyle(isActive ? Colors.accent : Colors.textPrimary)
            }
            .help(automationHelpText(for: task))
        }
    }

    private func automationHelpText(for task: NTMSTask) -> String {
        var parts: [String] = []
        if let recurrence = task.recurrence, recurrence.isEnabled {
            parts.append("Repeat: \(recurrence.rule.summary)")
        }
        if let timeout = task.runTimeoutSeconds {
            parts.append("Timeout: \(Int((timeout / 60).rounded())) min")
        }
        return parts.isEmpty
            ? "Automation — repeat this task on a schedule or limit how long a run may take"
            : parts.joined(separator: " · ")
    }

    nonisolated static func shouldOfferTeamSwitch(
        isAutovisorBoard: Bool,
        isHistoricalRun: Bool,
        activeTeamIsManagedSingleton: Bool,
        selectableTeamCount: Int
    ) -> Bool {
        !isAutovisorBoard
            && !isHistoricalRun
            && !activeTeamIsManagedSingleton
            && selectableTeamCount > 1
    }

    /// Top-bar overflow actions (`⋯`) presented in a square terminal popover rather than
    /// a nested SwiftUI `Menu`. On macOS 15/26, nested SwiftUI `Menu` submenus under
    /// `.menuStyle(.borderlessButton)` + `.navbarIconCell()` hover/live-observation updates
    /// drop tracking and dismiss when moving the pointer onto the expanded submenu; inline
    /// collapsible sections inside a single `.terminalPopover` stay open and clickable reliably.
    func moreActionsMenu(ctx: BoardContext) -> some View {
        Button {
            isShowingMoreActions.toggle()
        } label: {
            Label("More", systemImage: "ellipsis")
        }
        .help("More actions")
        .terminalPopover(isPresented: $isShowingMoreActions, arrowEdge: .bottom) {
            MoreActionsPopoverContainer { expandedSection in
                moreActionsPopoverContent(ctx: ctx, expandedSection: expandedSection)
            }
        }
    }

    @ViewBuilder
    private func moreActionsPopoverContent(
        ctx: BoardContext,
        expandedSection: Binding<MoreActionsSection?>
    ) -> some View {
        if let task, !isAutovisorBoard {
            MoreActionsRow(title: "New Run", systemImage: "arrow.counterclockwise") {
                isShowingMoreActions = false
                Task {
                    await store.restartRun(taskID: task.id)
                }
            }
            .disabled(ctx.isHistorical)

            moreActionsDivider
        }

        switchTeamPopoverSection(ctx: ctx, expandedSection: expandedSection)

        runHistoryPopoverSection(ctx: ctx, expandedSection: expandedSection)

        moreActionsDivider

        MoreActionsRow(title: "Conversation Log", systemImage: "text.bubble") {
            isShowingMoreActions = false
            guard let taskID = task?.id, let runID = ctx.run?.id else { return }
            guard let url = store.conversationLogURL(taskID: taskID, runID: runID) else { return }
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
        .disabled(!runLogAvailability.conversation)

        MoreActionsRow(title: "Network Log", systemImage: "network") {
            isShowingMoreActions = false
            guard let taskID = task?.id, let runID = ctx.run?.id else { return }
            guard let url = store.networkLogURL(taskID: taskID, runID: runID) else { return }
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
        .disabled(!runLogAvailability.network)

        if let task, !task.attachmentPaths.isEmpty {
            moreActionsDivider

            MoreActionsRow(title: "Source Files", systemImage: "paperclip") {
                isShowingMoreActions = false
                store.revealTaskAttachments(task)
            }
        }

        if let task, task.generatedTeam != nil {
            moreActionsDivider

            MoreActionsRow(title: "Save Team...", systemImage: "square.and.arrow.down") {
                isShowingMoreActions = false
                Task { await store.saveGeneratedTeam(taskID: task.id) }
            }
        }

        if let task, store.needsTeamGeneration(taskID: task.id) {
            moreActionsDivider

            MoreActionsRow(title: "Retry Team Generation", systemImage: "arrow.clockwise") {
                isShowingMoreActions = false
                Task { await store.retryTeamGeneration(taskID: task.id) }
            }
            .disabled(store.isGeneratingTeam(taskID: task.id))
        }
    }

    private var moreActionsDivider: some View {
        TerminalDivider()
            .padding(.vertical, Spacing.xs)
    }

    @ViewBuilder
    private func switchTeamPopoverSection(
        ctx: BoardContext,
        expandedSection: Binding<MoreActionsSection?>
    ) -> some View {
        let teams = (store.snapshot?.workFolder.teams ?? []).filter { !$0.isHiddenFromPickers }
        if Self.shouldOfferTeamSwitch(
            isAutovisorBoard: isAutovisorBoard,
            isHistoricalRun: ctx.isHistorical,
            activeTeamIsManagedSingleton: ctx.team.isManagedSingleton,
            selectableTeamCount: teams.count
        ) {
            let isExpanded = expandedSection.wrappedValue == .switchTeam
            MoreActionsDisclosureRow(
                title: "Switch Team",
                systemImage: "person.2.badge.gearshape",
                isExpanded: isExpanded
            ) {
                withAnimation(reduceMotion ? nil : Animations.quick) {
                    expandedSection.wrappedValue = isExpanded ? nil : .switchTeam
                }
            }

            if isExpanded {
                moreActionsSublist(itemCount: teams.count) {
                    ForEach(teams) { team in
                        let isSelected = team.id == ctx.team.id
                        MoreActionsSubRow(
                            title: "\(team.name) (\(team.memberCount) members)",
                            leadingSystemImage: isSelected ? "checkmark" : nil,
                            isHighlighted: isSelected
                        ) {
                            isShowingMoreActions = false
                            Task { await store.switchTeam(to: team.id) }
                        }
                    }
                }
            }

            moreActionsDivider
        }
    }

    @ViewBuilder
    private func runHistoryPopoverSection(
        ctx: BoardContext,
        expandedSection: Binding<MoreActionsSection?>
    ) -> some View {
        let isExpanded = expandedSection.wrappedValue == .runHistory
        MoreActionsDisclosureRow(
            title: "Run History",
            systemImage: "clock.arrow.circlepath",
            isExpanded: isExpanded
        ) {
            withAnimation(reduceMotion ? nil : Animations.quick) {
                expandedSection.wrappedValue = isExpanded ? nil : .runHistory
            }
        }

        if isExpanded {
            if let task, !task.runs.isEmpty {
                let runs = Array(task.runs.reversed())
                moreActionsSublist(itemCount: runs.count) {
                    ForEach(runs) { run in
                        let status = run.derivedStatus()
                        let isActive = run.id == task.runs.last?.id
                        let isSelected = run.id == ctx.run?.id
                        let timeStr = run.createdAt.formatted(date: .omitted, time: .shortened)
                        let timedOutSuffix = run.timedOutAt != nil ? " (timed out)" : ""
                        let icon = isSelected
                            ? "checkmark.circle.fill"
                            : (isActive ? "checkmark.circle" : status.systemImageName)
                        MoreActionsSubRow(
                            title: "Run — \(status.displayLabel)\(timedOutSuffix) — \(timeStr)",
                            leadingSystemImage: icon,
                            isHighlighted: isSelected
                        ) {
                            store.selectedRunID = run.id
                            isShowingMoreActions = false
                        }
                    }
                }
            } else {
                Text("No runs yet")
                    .font(Typography.termXs)
                    .foregroundStyle(Colors.textSecondary)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, Spacing.xl)
                    .padding(.trailing, Spacing.s)
                    .padding(.vertical, Spacing.xs)
                    .background(Colors.surfaceElevatedSubtle, ignoresSafeAreaEdges: [])
            }
        }
    }

    @ViewBuilder
    private func moreActionsSublist<Content: View>(
        itemCount: Int,
        @ViewBuilder content: () -> Content
    ) -> some View {
        if itemCount > 6 {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    content()
                }
            }
            .frame(height: 180)
            .background(Colors.surfaceElevatedSubtle, ignoresSafeAreaEdges: [])
        } else {
            VStack(alignment: .leading, spacing: 0) {
                content()
            }
            .background(Colors.surfaceElevatedSubtle, ignoresSafeAreaEdges: [])
        }
    }
}

// MARK: - More Actions Popover Chrome

private enum MoreActionsSection: Hashable {
    case switchTeam
    case runHistory
}

private struct MoreActionsPopoverContainer<Content: View>: View {
    let content: (Binding<MoreActionsSection?>) -> Content
    @State private var expandedSection: MoreActionsSection? = nil

    init(@ViewBuilder content: @escaping (Binding<MoreActionsSection?>) -> Content) {
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            content($expandedSection)
        }
        .padding(.vertical, Spacing.xs)
        .frame(width: 264)
        .fontDesign(.monospaced)
        .labelStyle(.titleAndIcon)
        .buttonStyle(.plain)
    }
}

private struct MoreActionsRow: View {
    let title: String
    let systemImage: String
    let action: () -> Void

    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: Spacing.s) {
                Image(systemName: systemImage)
                    .font(Typography.termXs)
                    .foregroundStyle(isEnabled ? Colors.textSecondary : Colors.textTertiary)
                    .frame(width: 14, alignment: .center)
                    .accessibilityHidden(true)
                Text(title)
                    .font(Typography.termXs)
                    .foregroundStyle(isEnabled ? Colors.textPrimary : Colors.textTertiary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, Spacing.m)
            .padding(.vertical, Spacing.xsPlus)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(isEnabled && isHovered ? Colors.surfaceHover : .clear, ignoresSafeAreaEdges: [])
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .trackHover($isHovered)
        .animationWithReduceMotion(Animations.quick, value: isHovered)
    }
}

private struct MoreActionsDisclosureRow: View {
    let title: String
    let systemImage: String
    let isExpanded: Bool
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: Spacing.s) {
                Image(systemName: systemImage)
                    .font(Typography.termXs)
                    .foregroundStyle(isExpanded ? Colors.accent : Colors.textSecondary)
                    .frame(width: 14, alignment: .center)
                    .accessibilityHidden(true)
                Text(title)
                    .font(Typography.termXs.weight(isExpanded ? .semibold : .regular))
                    .foregroundStyle(Colors.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: Spacing.xs)
                Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                    .font(Typography.term2xs)
                    .foregroundStyle(Colors.textSecondary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, Spacing.m)
            .padding(.vertical, Spacing.xsPlus)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(isHovered ? Colors.surfaceHover : .clear, ignoresSafeAreaEdges: [])
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .trackHover($isHovered)
        .animationWithReduceMotion(Animations.quick, value: isHovered)
        .accessibilityAddTraits(isExpanded ? [.isSelected] : [])
    }
}

private struct MoreActionsSubRow: View {
    let title: String
    let leadingSystemImage: String?
    let isHighlighted: Bool
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: Spacing.xs) {
                Group {
                    if let leadingSystemImage {
                        Image(systemName: leadingSystemImage)
                            .font(Typography.term2xs.weight(.semibold))
                            .foregroundStyle(isHighlighted ? Colors.accent : Colors.textSecondary)
                    } else {
                        Color.clear
                    }
                }
                .frame(width: 14, height: 14, alignment: .center)
                .accessibilityHidden(true)

                Text(title)
                    .font(Typography.termXs.weight(isHighlighted ? .semibold : .regular))
                    .monospacedDigit()
                    .foregroundStyle(isHighlighted ? Colors.textPrimary : Colors.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 0)
            }
            .padding(.leading, Spacing.xl)
            .padding(.trailing, Spacing.m)
            .padding(.vertical, Spacing.xs)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(isHovered ? Colors.surfaceHover : .clear, ignoresSafeAreaEdges: [])
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .trackHover($isHovered)
        .animationWithReduceMotion(Animations.quick, value: isHovered)
        .accessibilityAddTraits(isHighlighted ? [.isSelected] : [])
    }
}
