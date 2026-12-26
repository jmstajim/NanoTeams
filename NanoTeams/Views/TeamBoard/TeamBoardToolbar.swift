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
    func autovisorRunNowButton(context: BoardContext) -> some View {
        if isAutovisorBoard, !context.isHistorical, let task {
            Button {
                Task { await store.startAutovisorPass(taskID: task.id, force: true) }
            } label: {
                Label("Run now", systemImage: "play")
            }
            .help("Run now — restart the Autovisor review pass immediately (abandons a pass in progress)")
        }
    }

    @ViewBuilder
    func acceptTaskButton(context: BoardContext) -> some View {
        if !context.isHistorical,
           let task,
           task.isReadyForFinalAcceptance {
            if context.team.requiresSupervisorFinalReview {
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
    func automationButton(context: BoardContext) -> some View {
        if !context.isHistorical, let task {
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
    func moreActionsMenu(context: BoardContext) -> some View {
        Button {
            isShowingMoreActions.toggle()
        } label: {
            Label("More", systemImage: "ellipsis")
        }
        .help("More actions")
        .terminalPopover(isPresented: $isShowingMoreActions, arrowEdge: .bottom) {
            MoreActionsPopoverContainer { expandedSection in
                moreActionsPopoverContent(context: context, expandedSection: expandedSection)
            }
        }
    }

    @ViewBuilder
    private func moreActionsPopoverContent(
        context: BoardContext,
        expandedSection: Binding<MoreActionsSection?>
    ) -> some View {
        if let task, !isAutovisorBoard {
            MoreActionsRow(title: "New Run", systemImage: "arrow.counterclockwise") {
                isShowingMoreActions = false
                Task {
                    await store.restartRun(taskID: task.id)
                }
            }
            .disabled(context.isHistorical)

            TerminalDivider(verticalPadding: Spacing.xs)
        }

        switchTeamPopoverSection(context: context, expandedSection: expandedSection)

        runHistoryPopoverSection(context: context, expandedSection: expandedSection)

        TerminalDivider(verticalPadding: Spacing.xs)

        MoreActionsRow(title: "Conversation Log", systemImage: "text.bubble") {
            isShowingMoreActions = false
            guard let taskID = task?.id, let runID = context.run?.id else { return }
            guard let url = store.conversationLogURL(taskID: taskID, runID: runID) else { return }
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
        .disabled(!runLogAvailability.conversation)

        MoreActionsRow(title: "Network Log", systemImage: "network") {
            isShowingMoreActions = false
            guard let taskID = task?.id, let runID = context.run?.id else { return }
            guard let url = store.networkLogURL(taskID: taskID, runID: runID) else { return }
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
        .disabled(!runLogAvailability.network)

        if let task, !task.attachmentPaths.isEmpty {
            TerminalDivider(verticalPadding: Spacing.xs)

            MoreActionsRow(title: "Source Files", systemImage: "paperclip") {
                isShowingMoreActions = false
                store.revealTaskAttachments(task)
            }
        }

        if let task, task.generatedTeam != nil {
            TerminalDivider(verticalPadding: Spacing.xs)

            MoreActionsRow(title: "Save Team...", systemImage: "square.and.arrow.down") {
                isShowingMoreActions = false
                Task { await store.saveGeneratedTeam(taskID: task.id) }
            }
        }

        if let task, store.needsTeamGeneration(taskID: task.id) {
            TerminalDivider(verticalPadding: Spacing.xs)

            MoreActionsRow(title: "Retry Team Generation", systemImage: "arrow.clockwise") {
                isShowingMoreActions = false
                Task { await store.retryTeamGeneration(taskID: task.id) }
            }
            .disabled(store.isGeneratingTeam(taskID: task.id))
        }
    }

    @ViewBuilder
    private func switchTeamPopoverSection(
        context: BoardContext,
        expandedSection: Binding<MoreActionsSection?>
    ) -> some View {
        let teams = (store.snapshot?.workFolder.teams ?? []).filter { !$0.isHiddenFromPickers }
        if Self.shouldOfferTeamSwitch(
            isAutovisorBoard: isAutovisorBoard,
            isHistoricalRun: context.isHistorical,
            activeTeamIsManagedSingleton: context.team.isManagedSingleton,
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
                        let isSelected = team.id == context.team.id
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

            TerminalDivider(verticalPadding: Spacing.xs)
        }
    }

    private func runIcon(isSelected: Bool, isActive: Bool, status: TaskStatus) -> String {
        if isSelected { return "checkmark.circle.fill" }
        if isActive { return "checkmark.circle" }
        return status.systemImageName
    }

    @ViewBuilder
    private func runHistoryPopoverSection(
        context: BoardContext,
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
                        let isSelected = run.id == context.run?.id
                        let timeString = run.createdAt.formatted(date: .omitted, time: .shortened)
                        let timedOutSuffix = run.timedOutAt != nil ? " (timed out)" : ""
                        let icon = runIcon(isSelected: isSelected, isActive: isActive, status: status)
                        MoreActionsSubRow(
                            title: "Run — \(status.displayLabel)\(timedOutSuffix) — \(timeString)",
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
                    .padding(.trailing, Spacing.small)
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

private struct MoreActionsRowChrome: ViewModifier {
    let leadingPadding: CGFloat
    let verticalPadding: CGFloat
    let isHovered: Bool
    @Binding var hoveredBinding: Bool

    func body(content: Content) -> some View {
        content
            .padding(.leading, leadingPadding)
            .padding(.trailing, Spacing.medium)
            .padding(.vertical, verticalPadding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(isHovered ? Colors.surfaceHover : .clear, ignoresSafeAreaEdges: [])
            .contentShape(Rectangle())
            .trackHover($hoveredBinding)
            .animationWithReduceMotion(Animations.quick, value: isHovered)
    }
}

private struct MoreActionsRowLabel<Trailing: View>: View {
    let systemImage: String
    let iconColor: Color
    let title: String
    let titleFont: Font
    let titleColor: Color
    let spacerMinLength: CGFloat
    let trailing: Trailing

    init(
        systemImage: String,
        iconColor: Color,
        title: String,
        titleFont: Font = Typography.termXs,
        titleColor: Color,
        spacerMinLength: CGFloat = 0,
        @ViewBuilder trailing: () -> Trailing = { EmptyView() }
    ) {
        self.systemImage = systemImage
        self.iconColor = iconColor
        self.title = title
        self.titleFont = titleFont
        self.titleColor = titleColor
        self.spacerMinLength = spacerMinLength
        self.trailing = trailing()
    }

    var body: some View {
        HStack(spacing: Spacing.small) {
            Image(systemName: systemImage)
                .font(Typography.termXs)
                .foregroundStyle(iconColor)
                .frame(width: 14, alignment: .center)
                .accessibilityHidden(true)
            Text(title)
                .font(titleFont)
                .foregroundStyle(titleColor)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: spacerMinLength)
            trailing
        }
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
            MoreActionsRowLabel(
                systemImage: systemImage,
                iconColor: isEnabled ? Colors.textSecondary : Colors.textTertiary,
                title: title,
                titleColor: isEnabled ? Colors.textPrimary : Colors.textTertiary
            )
            .modifier(MoreActionsRowChrome(
                leadingPadding: Spacing.medium,
                verticalPadding: Spacing.xsPlus,
                isHovered: isEnabled && isHovered,
                hoveredBinding: $isHovered
            ))
        }
        .buttonStyle(.plain)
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
            MoreActionsRowLabel(
                systemImage: systemImage,
                iconColor: isExpanded ? Colors.accent : Colors.textSecondary,
                title: title,
                titleFont: Typography.termXs.weight(isExpanded ? .semibold : .regular),
                titleColor: Colors.textPrimary,
                spacerMinLength: Spacing.xs
            ) {
                Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                    .font(Typography.term2xs)
                    .foregroundStyle(Colors.textSecondary)
                    .accessibilityHidden(true)
            }
            .modifier(MoreActionsRowChrome(
                leadingPadding: Spacing.medium,
                verticalPadding: Spacing.xsPlus,
                isHovered: isHovered,
                hoveredBinding: $isHovered
            ))
        }
        .buttonStyle(.plain)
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
            .modifier(MoreActionsRowChrome(
                leadingPadding: Spacing.xl,
                verticalPadding: Spacing.xs,
                isHovered: isHovered,
                hoveredBinding: $isHovered
            ))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isHighlighted ? [.isSelected] : [])
    }
}
