import SwiftUI

/// What the External Autovisor pane draws: the server and its agents, a banner per agent whose
/// tasks wait while it is offline, the agent's tasks, and the activity log. Pure — every fact
/// comes in as `ExternalAutovisorPanePresentation`, every action goes out as a closure.
///
/// The activity log is a terminal transcript, one line per call — `glyph title → result · #N ·
/// time` — in one card, in the shape of `ToolCallItemView`'s command line. It was a card per
/// call with a 13pt title, a subtitle that repeated the title and a chevron that opened the
/// subtitle again, until the design review of 2026-11-07: an agent polling every 50 s fills the
/// log with 70 identical cards an hour, and the one answer or close among them was invisible.
/// Like `ToolCallItemView`, a line opens its call in full — arguments and response — on a tap
/// (`onOpenFullCall`, 2026-11-08); there is no chevron. The card's header is the Watchtower's
/// own (`ActivityFilterBar`): a task filter, and a hide control that moves the one cutoff both
/// activity lists read.
struct ExternalAutovisorPaneContent: View {
    let presentation: ExternalAutovisorPanePresentation
    let onToggleAutovisor: @MainActor (Bool) -> Void
    let onOpenTask: @MainActor (Int) -> Void
    let onOpenExternalAgents: @MainActor () -> Void
    let onOpenFullCall: @MainActor (ExternalAutovisorFeedItem) -> Void
    let onSelectActivityTaskFilter: @MainActor (Int?) -> Void
    let onHideActivity: @MainActor () -> Void

    @State private var expandedPollGroupIDs: Set<UUID> = []
    @State private var overviewWidth: CGFloat = 0

    private static let verticalStackBreakpoint: CGFloat = 560

    var body: some View {
        let current = presentation
        VStack(spacing: 0) {
            sessionHeaderBar(current)

            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(current.offlineBanners) { banner in
                        offlineBannerStrip(banner)
                        TerminalDivider()
                    }

                    splitOverviewPane(current)
                    TerminalDivider()

                    activitySection(current.activity)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(NTMSBackground())
        }
        .navigationTitle("")
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
    }

    // MARK: - Session Header

    private func sessionHeaderBar(_ current: ExternalAutovisorPanePresentation) -> some View {
        let isReady = current.readiness.allowsWrites
        return HStack(alignment: .center, spacing: Spacing.m) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: Spacing.xs) {
                    Image(systemName: AutovisorConstants.symbolName)
                        .font(Typography.termMd)
                        .foregroundStyle(Colors.accent)
                    Text("External Autovisor")
                        .font(Typography.termLg)
                        .foregroundStyle(Colors.textPrimary)
                        .lineLimit(1)
                }

                HStack(spacing: Spacing.xs) {
                    StatusGlyph(
                        glyph: isReady ? TerminalGlyph.done : TerminalGlyph.paused,
                        color: isReady ? Colors.success : Colors.warning,
                        font: Typography.termXs
                    )
                    Text(current.readiness.state.displayLabel)
                        .font(Typography.termXs.weight(.medium))
                        .foregroundStyle(isReady ? Colors.success : Colors.warning)
                        .lineLimit(1)
                        .fixedSize()
                    Text("·")
                        .font(Typography.termXs)
                        .foregroundStyle(Colors.textSecondary)
                        .accessibilityHidden(true)
                    Text(current.listenerStatusText)
                        .font(Typography.termXs)
                        .foregroundStyle(current.isServerListening ? Colors.textSecondary : Colors.warning)
                        .monospacedDigit()
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(current.listenerStatusText)
                }
            }
            .frame(minWidth: 0, alignment: .leading)

            Spacer(minLength: Spacing.s)

            HStack(spacing: Spacing.xs) {
                Button {
                    onOpenExternalAgents()
                } label: {
                    Label("External Agents", systemImage: "network")
                        .font(Typography.termXs)
                }
                .buttonStyle(.terminalGhostCompact)
                .fixedSize()

                Toggle("", isOn: Binding(
                    get: { current.isAutovisorEnabled },
                    set: { onToggleAutovisor($0) }
                ))
                .toggleStyle(.terminal)
                .labelsHidden()
                .fixedSize()
                .accessibilityLabel("External Autovisor")
                .help(current.isAutovisorEnabled ? "Turn off External Autovisor" : "Turn on External Autovisor")
            }
            .layoutPriority(1)
        }
        .padding(.horizontal, Spacing.m)
        .padding(.vertical, Spacing.xsPlus)
        .frame(minHeight: 44)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Colors.surfacePrimary)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Colors.borderSubtle.opacity(0.55))
                .frame(height: Spacing.hairline)
        }
    }

    // MARK: - Offline Waiting Banner

    private func offlineBannerStrip(_ banner: ExternalAutovisorOfflineBanner) -> some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            HStack(spacing: Spacing.s) {
                StatusGlyph(glyph: TerminalGlyph.review, color: Colors.warning)
                Text(banner.headline)
                    .font(Typography.termSm.weight(.medium))
                    .foregroundStyle(Colors.textPrimary)
                    .monospacedDigit()
                Spacer()
            }
            Text(banner.detail)
                .font(Typography.termXs)
                .foregroundStyle(Colors.textSecondary)
                .monospacedDigit()
            HStack(spacing: Spacing.xs) {
                ForEach(banner.waitingTaskIDs, id: \.self) { taskID in
                    Button {
                        onOpenTask(taskID)
                    } label: {
                        Text("Open #\(taskID)")
                            .font(Typography.termXs)
                            .monospacedDigit()
                    }
                    .buttonStyle(.terminalSecondary)
                }
            }
        }
        .padding(.horizontal, Spacing.m)
        .padding(.vertical, Spacing.xsPlus)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Colors.warningTint)
    }

    // MARK: - 1pt-Divided Agents & Managed Tasks Split

    private func splitOverviewPane(_ current: ExternalAutovisorPanePresentation) -> some View {
        let stacksVertically = overviewWidth > 0 && overviewWidth < Self.verticalStackBreakpoint
        return Group {
            if stacksVertically {
                VStack(alignment: .leading, spacing: 0) {
                    agentsPane(current.agents)
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                    TerminalDivider()
                    tasksPane(current.externalTasks, showsAgentTag: current.showsAgentTagOnTaskRows)
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                }
            } else {
                HStack(alignment: .top, spacing: 0) {
                    agentsPane(current.agents)
                        .frame(maxWidth: .infinity, alignment: .topLeading)

                    tasksPane(current.externalTasks, showsAgentTag: current.showsAgentTagOnTaskRows)
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                }
                .overlay(alignment: .center) {
                    Rectangle()
                        .fill(Colors.borderSubtle.opacity(0.55))
                        .frame(width: Spacing.hairline)
                }
            }
        }
        .background(Colors.surfaceCard)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { newWidth in
            if abs(newWidth - overviewWidth) >= 1 {
                overviewWidth = newWidth
            }
        }
    }

    private func agentsPane(_ agents: [ExternalAutovisorAgentPresenceItem]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            subPaneHeader("AGENTS", count: agents.count)
            TerminalDivider()

            if agents.isEmpty {
                Text("No external agents registered yet. Open Settings → External Agents to issue a token.")
                    .font(Typography.termXs)
                    .foregroundStyle(Colors.textSecondary)
                    .padding(Spacing.m)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                VStack(alignment: .leading, spacing: 1) {
                    ForEach(agents) { agent in
                        HStack(spacing: Spacing.s) {
                            StatusGlyph(
                                glyph: TerminalGlyph.bullet,
                                color: agent.isPresent ? Colors.success : Colors.textTertiary,
                                font: Typography.term2xs)
                            Image(systemName: HostedMCPConstants.symbolName)
                                .font(Typography.termXs)
                                .foregroundStyle(agent.isPresent ? Colors.accent : Colors.textTertiary)
                            Text(agent.label)
                                .font(Typography.termSm.weight(.medium))
                                .foregroundStyle(Colors.textPrimary)
                                .lineLimit(1)
                            Spacer(minLength: Spacing.xs)
                            Text(agent.statusText)
                                .font(Typography.termXs)
                                .foregroundStyle(agent.isPresent ? Colors.success : Colors.textSecondary)
                                .monospacedDigit()
                                .lineLimit(1)
                        }
                        .padding(.horizontal, Spacing.m)
                        .padding(.vertical, Spacing.xs)
                    }
                }
                .padding(.vertical, Spacing.xxs)
            }
        }
    }

    private func tasksPane(_ tasks: [ExternalAutovisorTaskRowItem], showsAgentTag: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            subPaneHeader("MANAGED TASKS", count: tasks.count)
            TerminalDivider()

            if tasks.isEmpty {
                Text("No tasks created by external agents in this work folder yet.")
                    .font(Typography.termXs)
                    .foregroundStyle(Colors.textSecondary)
                    .padding(Spacing.m)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                VStack(alignment: .leading, spacing: 1) {
                    ForEach(tasks) { item in
                        ExternalAutovisorTaskRow(
                            item: item,
                            showsAgentTag: showsAgentTag,
                            onOpen: { onOpenTask(item.id) }
                        )
                    }
                }
                .padding(.vertical, Spacing.xxs)
            }
        }
    }

    private func subPaneHeader(_ title: String, count: Int) -> some View {
        HStack(spacing: Spacing.xs) {
            Text(title)
                .font(Typography.termXs.weight(.semibold))
                .tracking(Typography.labelTracking)
                .foregroundStyle(Colors.textSecondary)
                .lineLimit(1)
            Text("\(count)")
                .font(Typography.termXs)
                .foregroundStyle(Colors.textSecondary)
                .monospacedDigit()
                .lineLimit(1)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Spacing.m)
        .frame(height: Spacing.paneHeaderHeight)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Colors.surfacePrimary)
    }

    // MARK: - Activity Transcript

    /// The Watchtower's Recent Activity log, row for row: the shared filter header, a divider,
    /// then the lines (with consecutive repetitive MCP polls folded into expandable rows).
    private func activitySection(_ activity: ExternalAutovisorActivitySelection) -> some View {
        let groupedEntries = ExternalAutovisorPanePresentation.groupConsecutivePolls(activity.items)
        let summarySubtitle: String = {
            if activity.items.isEmpty { return "0 calls" }
            if groupedEntries.count < activity.items.count {
                return "\(groupedEntries.count) rows · \(activity.items.count) calls"
            }
            return "\(activity.items.count) calls"
        }()

        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: Spacing.xs) {
                Text("TRANSCRIPT LOG")
                    .font(Typography.termXs.weight(.semibold))
                    .tracking(Typography.labelTracking)
                    .foregroundStyle(Colors.textSecondary)
                    .lineLimit(1)
                Text(summarySubtitle)
                    .font(Typography.termXs)
                    .foregroundStyle(Colors.textSecondary)
                    .monospacedDigit()
                    .lineLimit(1)
                Spacer(minLength: Spacing.xs)
                ActivityFilterBar(
                    options: activity.filterOptions,
                    selection: activity.taskFilter,
                    onSelect: onSelectActivityTaskFilter,
                    isHideDisabled: !activity.canHide,
                    onHide: onHideActivity
                )
                .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.horizontal, Spacing.m)
            .frame(height: Spacing.paneHeaderHeight)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Colors.surfacePrimary)
            TerminalDivider()

            if activity.items.isEmpty {
                Text(activity.emptyText)
                    .font(Typography.termXs)
                    .foregroundStyle(Colors.textSecondary)
                    .padding(Spacing.m)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Colors.surfacePrimary)
            } else {
                VStack(spacing: 1) {
                    ForEach(groupedEntries) { entry in
                        switch entry {
                        case .item(let item):
                            ExternalAutovisorActivityRow(
                                item: item,
                                onOpenFullCall: { onOpenFullCall(item) },
                                onOpenTask: onOpenTask)
                        case .pollGroup(let group):
                            ExternalAutovisorPollGroupRow(
                                group: group,
                                isExpanded: expandedPollGroupIDs.contains(group.id),
                                onToggle: { togglePollGroup(group.id) },
                                onOpenFullCall: onOpenFullCall,
                                onOpenTask: onOpenTask)
                        }
                    }
                }
                .padding(.vertical, Spacing.xxs)
                .background(Colors.surfacePrimary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func togglePollGroup(_ id: UUID) {
        if expandedPollGroupIDs.contains(id) {
            expandedPollGroupIDs.remove(id)
        } else {
            expandedPollGroupIDs.insert(id)
        }
    }
}

// MARK: - Task row

private struct ExternalAutovisorTaskRow: View {
    let item: ExternalAutovisorTaskRowItem
    let showsAgentTag: Bool
    let onOpen: @MainActor () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: onOpen) {
            HStack(spacing: Spacing.s) {
                Text("#\(item.id)")
                    .font(Typography.termXs)
                    .foregroundStyle(Colors.accent)
                    .monospacedDigit()
                    .fixedSize()
                Text(item.title)
                    .font(Typography.termSm.weight(.medium))
                    .foregroundStyle(Colors.textPrimary)
                    .lineLimit(1)
                if showsAgentTag {
                    TerminalStatusBadge.agent(label: item.agentIdentity.label, truncatesWhenNarrow: true)
                }
                Spacer(minLength: Spacing.xs)
                if item.isWaitingForAnswer {
                    TerminalStatusBadge(
                        glyph: TerminalGlyph.review,
                        label: "\(item.waitingQuestionCount) waiting",
                        color: Colors.warning,
                        bordered: false)
                }
                Text(item.status.displayLabel(isChatMode: false))
                    .font(Typography.termXs)
                    .foregroundStyle(Colors.textSecondary)
                    .lineLimit(1)
                    .fixedSize()
            }
            .padding(.horizontal, Spacing.m)
            .padding(.vertical, Spacing.xs)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(isHovered ? Colors.surfaceHover : Colors.surfaceCard)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .trackHover($isHovered)
    }
}

// MARK: - Collapsed Poll Group row

private struct ExternalAutovisorPollGroupRow: View {
    let group: ExternalAutovisorPollGroup
    let isExpanded: Bool
    let onToggle: @MainActor () -> Void
    let onOpenFullCall: @MainActor (ExternalAutovisorFeedItem) -> Void
    let onOpenTask: @MainActor (Int) -> Void

    @State private var isHovered = false

    var body: some View {
        VStack(spacing: 0) {
            Button(action: onToggle) {
                HStack(spacing: Spacing.xs) {
                    DisclosureChevron(isExpanded: isExpanded)

                    StatusGlyph(
                        glyph: TerminalGlyph.queued,
                        color: Colors.textTertiary,
                        font: Typography.termXs
                    )

                    Text(group.toolSummary)
                        .font(Typography.termXs.weight(.medium))
                        .foregroundStyle(Colors.toolSuccess)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    Text(isExpanded ? "[- collapse]" : "[+\(group.count) poll checks]")
                        .font(Typography.termXs.weight(.medium))
                        .foregroundStyle(Colors.accent)
                        .monospacedDigit()
                        .lineLimit(1)
                        .fixedSize()

                    Spacer(minLength: Spacing.xs)

                    Text(group.newestTimestampText)
                        .font(Typography.termXs)
                        .lineLimit(1)
                        .fixedSize()
                        .monospacedDigit()
                        .foregroundStyle(Colors.textSecondary)
                }
                .padding(.vertical, Spacing.xs)
                .padding(.horizontal, Spacing.s)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(isHovered ? Colors.surfaceHover : Colors.surfaceElevatedSubtle)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .trackHover($isHovered)
            .accessibilityLabel(
                isExpanded
                    ? "Collapse \(group.count) poll checks (\(group.toolSummary))"
                    : "Expand \(group.count) poll checks (\(group.toolSummary))"
            )
            .accessibilityValue(ToolCallCardModel.Status.success.accessibilityStatusText)

            if isExpanded {
                VStack(spacing: 1) {
                    ForEach(group.items) { item in
                        ExternalAutovisorActivityRow(
                            item: item,
                            onOpenFullCall: { onOpenFullCall(item) },
                            onOpenTask: onOpenTask)
                    }
                }
                .padding(.vertical, Spacing.xxs)
                .overlay(alignment: .leading) {
                    Rectangle()
                        .fill(Colors.borderSubtle)
                        .frame(width: Spacing.hairline)
                }
            }
        }
    }
}

// MARK: - Activity row

/// One call, one line: `glyph title → result · #N · time`. A tap anywhere on the line opens the
/// call in full when it is on disk (`item.hasFullCall`); only such a line lights on hover, so the
/// highlight says which lines open. A row of its own so hover state is per row and the pane's
/// body does not re-evaluate on every mouse move.
struct ExternalAutovisorActivityRow: View {
    let item: ExternalAutovisorFeedItem
    let onOpenFullCall: @MainActor () -> Void
    let onOpenTask: @MainActor (Int) -> Void

    @State private var isHovered = false

    /// Outcome status color matching `ToolCallItemView`: calibrated green on success, red on
    /// error, clean text with no row tint fill. Agent actions still stand out via `.medium` weight.
    private var titleColor: Color {
        item.isError ? Colors.toolError : Colors.toolSuccess
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.xs) {
            StatusGlyph(
                glyph: Self.glyph(for: item.kind),
                color: item.isError ? Colors.toolError : Colors.textTertiary,
                font: Typography.termXs
            )

            // The title keeps its width; the arguments and the result truncate first — the
            // title says what happened, the rest is detail.
            // Each one-line text carries itself as its tooltip: what truncates can be read. The
            // title's also carries the arguments it narrates only in part.
            Text(item.title)
                .font(item.isAgentAction ? Typography.termXs.weight(.medium) : Typography.termXs)
                .foregroundStyle(titleColor)
                .lineLimit(1)
                .truncationMode(.tail)
                .layoutPriority(1)
                .help(item.titleHelpText)

            if let arguments = item.inlineArgumentsText {
                Text(arguments)
                    .font(Typography.termXs)
                    .foregroundStyle(Colors.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(arguments)
            }

            if let result = item.resultText {
                Text("→")
                    .font(Typography.termXs)
                    .foregroundStyle(Colors.textTertiary)
                    .accessibilityHidden(true)
                Text(result)
                    .font(Typography.termXs)
                    .foregroundStyle(item.isError ? Colors.toolError : Colors.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(result)
            }

            Spacer(minLength: Spacing.xs)

            // The trailing facts never shrink: the task link and the time are what a reader
            // scans the column for.
            if let taskID = item.taskID, let badge = item.taskBadgeText {
                Button {
                    onOpenTask(taskID)
                } label: {
                    Text(badge)
                        .font(Typography.termXs)
                        .monospacedDigit()
                        .foregroundStyle(Colors.accent)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .fixedSize()
                .accessibilityLabel("Open task \(badge)")
            }

            Text(item.timestampText)
                .font(Typography.termXs)
                .lineLimit(1)
                .fixedSize()
                .monospacedDigit()
                .foregroundStyle(Colors.textSecondary)
        }
        // Padding, hover fill, hit shape and tap on ONE view: the band that lights is the band
        // that opens (CLAUDE.md #12 — a hit area is its cell, not its glyphs). The `#N` button
        // inside keeps its own clicks: a child's gesture wins over its parent's.
        .padding(.vertical, Spacing.xs)
        .padding(.horizontal, Spacing.s)
        .background(isHovered && item.hasFullCall ? Colors.surfaceHover : Color.clear)
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .onTapGesture {
            if item.hasFullCall { onOpenFullCall() }
        }
        .modifier(OpenableRowAccessibility(
            isOpenable: item.hasFullCall,
            statusText: item.isError
                ? ToolCallCardModel.Status.error.accessibilityStatusText
                : ToolCallCardModel.Status.success.accessibilityStatusText,
            taskID: item.taskID,
            taskBadge: item.taskBadgeText,
            onOpen: onOpenFullCall,
            onOpenTask: onOpenTask))
    }

    /// The row's sigil: what kind of thing the agent did, in the terminal's own vocabulary.
    static func glyph(for kind: ExternalAutovisorFeedItem.Kind) -> String {
        switch kind {
        case .createdTask: "+"
        case .answeredQuestion: TerminalGlyph.prompt
        case .roleReview: TerminalGlyph.done
        case .taskControl: TerminalGlyph.working
        case .messaged: TerminalGlyph.prompt
        case .scheduled: TerminalGlyph.revision
        case .folderContext: TerminalGlyph.revision
        case .waitForEvents: TerminalGlyph.queued
        case .error: TerminalGlyph.failed
        case .other: "$"
        }
    }
}

/// One VoiceOver element per line. A line that opens its call is a button whose default action
/// opens it; the nested `#N` link, merged into the line, comes back as a named action — the
/// shape of `WatchtowerFeatureTipCard`, the other tappable container holding a button.
private struct OpenableRowAccessibility: ViewModifier {
    let isOpenable: Bool
    let statusText: String
    let taskID: Int?
    let taskBadge: String?
    let onOpen: @MainActor () -> Void
    let onOpenTask: @MainActor (Int) -> Void

    /// Branchless on `isOpenable`, which flips when the row's task is deleted: the line keeps its
    /// identity and only loses the trait, the hint and what its default action does.
    func body(content: Content) -> some View {
        taskAction(on: content.accessibilityElement(children: .combine))
            .accessibilityValue(statusText)
            .accessibilityAddTraits(isOpenable ? .isButton : [])
            .accessibilityHint(Text(isOpenable ? "Opens the full request and response" : ""))
            .accessibilityAction {
                if isOpenable { onOpen() }
            }
    }

    @ViewBuilder
    private func taskAction(on view: some View) -> some View {
        if let taskID, let taskBadge {
            view.accessibilityAction(named: Text("Open task \(taskBadge)")) { onOpenTask(taskID) }
        } else {
            view
        }
    }
}
