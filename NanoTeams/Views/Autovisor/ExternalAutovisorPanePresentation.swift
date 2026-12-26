import Foundation

// MARK: - Presentation Models (Pure & Testable)

/// Pure presentation model for the Watchtower Autovisor card when switching between
/// `.builtInModel` and `.externalAgent` (§11, Ш21).
struct WatchtowerAutovisorCardPresentation: Equatable {
    let driver: AutovisorDriver
    let isEnabled: Bool
    let agentLabel: String
    let lastSeenText: String
    let driverHeadline: String
    let showsExternalDriverRow: Bool
    let showsPowerToggle: Bool
    let showsGoalSection: Bool
    let showsMemorySection: Bool
    let showsMessageComposer: Bool

    static func build(
        driver: AutovisorDriver,
        isEnabled: Bool,
        agents: [HostedMCPAgentRecord],
        latestActivityAgentLabel: String? = nil,
        now: Date = Date()
    ) -> WatchtowerAutovisorCardPresentation {
        let mostRecentAgent = agents.max { ($0.lastSeenAt ?? $0.createdAt) < ($1.lastSeenAt ?? $1.createdAt) }
        let label = mostRecentAgent?.label ?? latestActivityAgentLabel ?? "External Agent"
        let lastSeen: String
        if let seenAt = mostRecentAgent?.lastSeenAt {
            lastSeen = ExternalAutovisorPanePresentation.formatRelativeTimestamp(seenAt, now: now)
        } else {
            lastSeen = "never"
        }
        let headline = "Driven by \(label) · last seen \(lastSeen)"
        let isExternal = (driver == .externalAgent)
        return WatchtowerAutovisorCardPresentation(
            driver: driver,
            isEnabled: isEnabled,
            agentLabel: label,
            lastSeenText: lastSeen,
            driverHeadline: headline,
            showsExternalDriverRow: isExternal,
            showsPowerToggle: isExternal,
            showsGoalSection: isEnabled,
            showsMemorySection: !isExternal && isEnabled,
            showsMessageComposer: !isExternal && isEnabled
        )
    }
}

/// Banner model shown when an external agent's task is parked on a Supervisor question while the
/// owning agent is offline (§11, Ш21).
struct ExternalAutovisorOfflineBanner: Equatable, Identifiable {
    let id: UUID
    let agentID: UUID
    let agentLabel: String
    let offlineSince: Date?
    let sinceText: String
    let waitingTaskIDs: [Int]
    let waitingQuestionCount: Int
    let headline: String
    let detail: String
}

/// Connected/registered agent row in the `ExternalAutovisorPane` header.
struct ExternalAutovisorAgentPresenceItem: Equatable, Identifiable {
    let id: UUID
    let label: String
    let shortID: String
    let isPresent: Bool
    let hasActiveWait: Bool
    let lastSeenAt: Date?
    let statusText: String
}

/// External-agent task row in `ExternalAutovisorPane`.
struct ExternalAutovisorTaskRowItem: Equatable, Identifiable {
    let id: Int
    let title: String
    let status: TaskStatus
    let agentIdentity: AgentIdentity
    let isWaitingForAnswer: Bool
    let waitingQuestionCount: Int
}

/// Formatted feed card model derived from `ExternalAutovisorActivityRecord` (§11, Ш21).
struct ExternalAutovisorFeedItem: Equatable, Identifiable {
    enum Kind: String, Equatable {
        case createdTask
        case answeredQuestion
        case roleReview
        case taskControl
        case messaged
        case scheduled
        case folderContext
        case waitForEvents
        case error
        case other
    }

    let id: UUID
    let createdAt: Date
    let timestampText: String
    let kind: Kind
    let agentLabel: String
    let tool: String
    let title: String
    /// Whether the title already says what the arguments say — `read log of #1` carries
    /// `task=#1`; `wait_for_events` and `folder_status` carry nothing but their name.
    let titleNarratesArguments: Bool
    /// Substantive outcome shown after `→` when present (e.g. `"3 events"`, `"96 B"`,
    /// `"the task is closed"`). `nil` when the service recorded nothing beyond success/failure —
    /// color on the title already conveys success (green) or failure (red), so redundant `→ ok` /
    /// `→ error` tails are omitted. For `"ok (N B)"`, the `"ok"` wrapper is stripped so only
    /// `"N B"` remains (matching `readArtifact`). An answer's summary keeps no answer text, by
    /// design (`ExternalAutovisorActivityRecord`); the answer in full is one tap away (`hasFullCall`).
    let resultText: String?
    let argumentsSummary: String
    let taskID: Int?
    let taskBadgeText: String?
    let isError: Bool
    /// Whether the call in full — arguments and response — is on disk, so the row opens it
    /// (`detailWindow`). `false` for a row recorded before 2026-11-08, for one whose task was
    /// deleted, and in a preview of either.
    let hasFullCall: Bool

    /// Something the agent DID to a task or to the folder — create, answer, review, control,
    /// message, schedule, replace the Work Folder Context, or fail trying — as opposed to a poll
    /// or a read. The row draws an action in medium weight and a plain read/poll in regular weight;
    /// title color carries outcome status (green/red), like `ToolCallItemView`.
    var isAgentAction: Bool {
        switch kind {
        case .createdTask, .answeredQuestion, .roleReview, .taskControl, .messaged, .scheduled, .folderContext,
             .error: true
        case .waitForEvents, .other: false
        }
    }

    /// The arguments on the row after the tool name (`wait_for_events timeout=50s`) — only
    /// where the title does not already say them. `read log of #1` followed by `task=#1` and
    /// then the `#1` link said the task three times (review, 2026-11-07).
    var inlineArgumentsText: String? {
        guard !titleNarratesArguments, !argumentsSummary.isEmpty else { return nil }
        return argumentsSummary
    }

    /// The title's tooltip: the title, and — where the title narrates the arguments only in
    /// part (a schedule's cadence, a create's team and title) — the arguments too. The chevron
    /// that showed them went on 2026-11-08, when a tap began opening the whole call; a row with
    /// no full call still has this.
    var titleHelpText: String {
        guard titleNarratesArguments, !argumentsSummary.isEmpty else { return title }
        return "\(title)\n\(argumentsSummary)"
    }

    /// The window a tap opens: the call in full, loaded there from
    /// `ExternalAutovisorActivityLog.fullCall(id:)`.
    var detailWindow: ActivityDetailWindow {
        .externalAgentCall(id: id, toolName: tool, isError: isError, createdAt: createdAt)
    }

    static func from(
        record: ExternalAutovisorActivityRecord,
        hasFullCall: Bool,
        now: Date = Date()
    ) -> ExternalAutovisorFeedItem {
        let timeText = ExternalAutovisorPanePresentation.formatRelativeTimestamp(record.createdAt, now: now)
        let taskBadge = record.taskID.map { "#\($0)" }
        let formatted = formatTitleAndKind(for: record)
        return ExternalAutovisorFeedItem(
            id: record.id,
            createdAt: record.createdAt,
            timestampText: timeText,
            kind: formatted.kind,
            agentLabel: record.agentLabel,
            tool: record.tool,
            title: formatted.title,
            titleNarratesArguments: formatted.narratesArguments,
            resultText: resultText(for: record, kind: formatted.kind),
            argumentsSummary: record.argumentsSummary,
            taskID: record.taskID,
            taskBadgeText: taskBadge,
            isError: !record.ok,
            hasFullCall: hasFullCall
        )
    }

    private static func resultText(for record: ExternalAutovisorActivityRecord, kind: Kind) -> String? {
        let outcome = record.outcomeSummary.trimmingCharacters(in: .whitespaces)
        guard record.ok else {
            return failureResultText(errorCode: record.errorCode, outcome: outcome)
        }
        return successResultText(record: record, kind: kind, outcome: outcome)
    }

    private static func failureResultText(errorCode: String?, outcome: String) -> String? {
        // `summarizeExternalOutcome` writes "CODE: message" or the bare code.
        // Failure is already conveyed by red ink + `failed (CODE)` in the title.
        if let code = errorCode, !code.isEmpty {
            if outcome == code { return nil }
            let prefix = code + ":"
            if outcome.hasPrefix(prefix) {
                let message = outcome.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
                return message.isEmpty ? nil : message
            }
        }
        if outcome.isEmpty || outcome.caseInsensitiveCompare("error") == .orderedSame {
            return nil
        }
        return outcome
    }

    private static func successResultText(
        record: ExternalAutovisorActivityRecord,
        kind: Kind,
        outcome: String
    ) -> String? {
        if kind == .waitForEvents, outcome.isEmpty, let count = record.eventCount {
            // A wait's result is its count even where nothing else was recorded.
            switch count {
            case 0: return "no events"
            case 1: return "1 event"
            default: return "\(count) events"
            }
        }
        if outcome.isEmpty || outcome.caseInsensitiveCompare("ok") == .orderedSame {
            return nil
        }
        if outcome.hasPrefix("ok ("), outcome.hasSuffix(")") {
            let inner = outcome.dropFirst(4).dropLast().trimmingCharacters(in: .whitespaces)
            return inner.isEmpty ? nil : inner
        }
        return outcome
    }

    /// The row's title and kind, and whether that title already narrates the call's
    /// arguments. A failure's title names the tool and the task; a plain call's names the tool
    /// alone — the two shapes that leave the arguments to the row.
    private static func formatTitleAndKind(
        for record: ExternalAutovisorActivityRecord
    ) -> (title: String, kind: Kind, narratesArguments: Bool) {
        let narrated = narrate(record)
        // Three titles say nothing of the arguments: a failure's (tool and task only), a
        // wait's, and the default `<agent> → <tool>` of a read with no sentence of its own.
        let bare = narrated.kind == .error || narrated.kind == .waitForEvents || narrated.isDefaultTitle
        return (narrated.title, narrated.kind, !bare)
    }

    private static func narrate(
        _ record: ExternalAutovisorActivityRecord
    ) -> (title: String, kind: Kind, isDefaultTitle: Bool) {
        let taskPart = record.taskID.map { "#\($0)" } ?? "task"
        if !record.ok {
            let code = record.errorCode ?? "ERROR"
            let onTask = record.taskID.map { " on #\($0)" } ?? ""
            return ("\(record.agentLabel) → \(record.tool)\(onTask) failed (\(code))", .error, false)
        }

        if let narrated = narrateTaskMutation(record, taskPart: taskPart) {
            return narrated
        }
        if let narrated = narrateTaskCommunicationOrContext(record, taskPart: taskPart) {
            return narrated
        }
        return narrateTaskRead(record, taskPart: taskPart)
    }

    private static func nonEmptyOrNil(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        return value
    }

    private static func narrateTaskMutation(
        _ record: ExternalAutovisorActivityRecord,
        taskPart: String
    ) -> (title: String, kind: Kind, isDefaultTitle: Bool)? {
        switch record.tool {
        case ExternalAutovisorToolNames.createManagedTask:
            let teamPart = nonEmptyOrNil(record.teamName).map { " on \($0)" } ?? ""
            let titlePart = nonEmptyOrNil(record.taskTitle).map { ": \($0)" } ?? ""
            return ("\(record.agentLabel) → created \(taskPart)\(teamPart)\(titlePart)", .createdTask, false)

        case ExternalAutovisorToolNames.manageRole:
            return narrateManageRole(record, taskPart: taskPart)

        case ExternalAutovisorToolNames.controlTask:
            return narrateControlTask(record, taskPart: taskPart)

        default:
            return nil
        }
    }

    private static func narrateManageRole(
        _ record: ExternalAutovisorActivityRecord,
        taskPart: String
    ) -> (title: String, kind: Kind, isDefaultTitle: Bool) {
        let rolePart = nonEmptyOrNil(record.roleID) ?? "role"
        switch record.action {
        case "accept":
            return ("\(record.agentLabel) → accepted \(rolePart) on \(taskPart)", .roleReview, false)
        case "request_changes":
            return ("\(record.agentLabel) → requested changes from \(rolePart) on \(taskPart)", .roleReview, false)
        default:
            let verb = record.action ?? "updated"
            return ("\(record.agentLabel) → \(verb) \(rolePart) on \(taskPart)", .roleReview, false)
        }
    }

    private static func narrateControlTask(
        _ record: ExternalAutovisorActivityRecord,
        taskPart: String
    ) -> (title: String, kind: Kind, isDefaultTitle: Bool) {
        switch record.action {
        case "close":
            return ("\(record.agentLabel) → closed \(taskPart)", .taskControl, false)
        case "pause":
            return ("\(record.agentLabel) → paused \(taskPart)", .taskControl, false)
        case "resume":
            return ("\(record.agentLabel) → resumed \(taskPart)", .taskControl, false)
        case "restart_role":
            let rolePart = nonEmptyOrNil(record.roleID).map { " \($0)" } ?? ""
            return ("\(record.agentLabel) → restarted role\(rolePart) on \(taskPart)", .taskControl, false)
        default:
            let verb = record.action ?? "controlled"
            return ("\(record.agentLabel) → \(verb) \(taskPart)", .taskControl, false)
        }
    }

    private static func narrateTaskCommunicationOrContext(
        _ record: ExternalAutovisorActivityRecord,
        taskPart: String
    ) -> (title: String, kind: Kind, isDefaultTitle: Bool)? {
        switch record.tool {
        case ExternalAutovisorToolNames.answerTaskQuestion:
            // The answer's text is the row's RESULT (`resultText`), where it truncates on its
            // own; in the title it pushed the task link and the time off the row.
            let rolePart = nonEmptyOrNil(record.roleID) ?? "role"
            return ("\(rolePart) asked → \(record.agentLabel) answered", .answeredQuestion, false)

        case ExternalAutovisorToolNames.waitForEvents:
            // The count is the result (`resultText`), not the name of what was done.
            return ("\(record.agentLabel) → wait_for_events", .waitForEvents, false)

        case ExternalAutovisorToolNames.messageTask:
            if let roleID = nonEmptyOrNil(record.roleID) {
                return ("\(record.agentLabel) → messaged \(roleID) on \(taskPart)", .messaged, false)
            }
            return ("\(record.agentLabel) → messaged \(taskPart)", .messaged, false)

        case ExternalAutovisorToolNames.scheduleTask:
            return ("\(record.agentLabel) → scheduled \(taskPart)", .scheduled, false)

        case ExternalAutovisorToolNames.setWorkFolderContext:
            // A sentence, as a schedule's is: the length (`characters=N`) is in the title's
            // tooltip, and the text itself in the full call the row opens.
            return ("\(record.agentLabel) → replaced the Work Folder Context", .folderContext, false)

        default:
            return nil
        }
    }

    private static func narrateTaskRead(
        _ record: ExternalAutovisorActivityRecord,
        taskPart: String
    ) -> (title: String, kind: Kind, isDefaultTitle: Bool) {
        switch record.tool {
        case ExternalAutovisorToolNames.taskResult:
            return ("\(record.agentLabel) → read result of \(taskPart)", .other, false)
        case ExternalAutovisorToolNames.readArtifact:
            let artifact = record.artifactNames.first ?? "artifact"
            return ("\(record.agentLabel) → read artifact \(artifact) on \(taskPart)", .other, false)
        case ExternalAutovisorToolNames.taskLog:
            return ("\(record.agentLabel) → read log of \(taskPart)", .other, false)
        case ExternalAutovisorToolNames.taskStatus:
            return ("\(record.agentLabel) → checked \(taskPart)", .other, false)
        default:
            return ("\(record.agentLabel) → \(record.tool)", .other, true)
        }
    }
}

/// Complete pure presentation state for `ExternalAutovisorPane` (§11, Ш21).
struct ExternalAutovisorPanePresentation: Equatable {
    let listenerStatusText: String
    let isServerListening: Bool
    let isAutovisorEnabled: Bool
    let readiness: ExternalAutovisorReadiness
    let agents: [ExternalAutovisorAgentPresenceItem]
    let offlineBanners: [ExternalAutovisorOfflineBanner]
    /// The activity card: the rows shown, its filter and its empty line.
    let activity: ExternalAutovisorActivitySelection
    let externalTasks: [ExternalAutovisorTaskRowItem]

    /// A task row names its agent only when the name tells the agents apart. With one agent
    /// registered the tag repeated the header on every row (design review 2026-11-07).
    var showsAgentTagOnTaskRows: Bool { agents.count > 1 }

    static func build(
        listenerState: HostedMCPListenerState,
        externalAgentsEnabled: Bool,
        configuredPort: UInt16,
        isAutovisorEnabled: Bool,
        readiness: ExternalAutovisorReadiness,
        agentRecords: [HostedMCPAgentRecord],
        isAgentPresent: (UUID) -> Bool,
        hasActiveWait: (UUID) -> Bool,
        taskSummaries: [TaskSummary],
        loadedTask: (Int) -> NTMSTask?,
        activityEntries: [ExternalAutovisorActivityRecord],
        fullCallIDs: Set<UUID>,
        activityTaskFilter: Int?,
        activityClearedUpTo: Date?,
        now: Date = Date()
    ) -> ExternalAutovisorPanePresentation {
        let statusText = ExternalAgentsSettingsPresentation.formatListenerStatus(
            enabled: externalAgentsEnabled,
            configuredPort: configuredPort,
            state: listenerState
        )
        let isListening = if case .listening = listenerState, externalAgentsEnabled { true } else { false }
        let agentItems = makeAgentPresenceItems(
            agentRecords: agentRecords,
            isAgentPresent: isAgentPresent,
            hasActiveWait: hasActiveWait,
            now: now
        )
        let taskSnapshot = makeExternalTasksAndWaiting(
            taskSummaries: taskSummaries,
            loadedTask: loadedTask,
            isAgentPresent: isAgentPresent
        )
        let banners = makeOfflineBanners(
            waitingByAgentID: taskSnapshot.waitingByAgentID,
            agentRecords: agentRecords,
            now: now
        )
        let activity = ExternalAutovisorActivitySelection.make(
            entries: activityEntries,
            fullCallIDs: fullCallIDs,
            tasks: taskSnapshot.tasks,
            taskFilter: activityTaskFilter,
            clearedUpTo: activityClearedUpTo,
            now: now
        )

        return ExternalAutovisorPanePresentation(
            listenerStatusText: statusText,
            isServerListening: isListening,
            isAutovisorEnabled: isAutovisorEnabled,
            readiness: readiness,
            agents: agentItems,
            offlineBanners: banners,
            activity: activity,
            externalTasks: taskSnapshot.tasks
        )
    }

    private struct WaitingAgentGroup {
        let identity: AgentIdentity
        var taskIDs: [Int] = []
        var questionCount = 0
    }

    private static func makeAgentPresenceItems(
        agentRecords: [HostedMCPAgentRecord],
        isAgentPresent: (UUID) -> Bool,
        hasActiveWait: (UUID) -> Bool,
        now: Date
    ) -> [ExternalAutovisorAgentPresenceItem] {
        agentRecords.map { record in
            let present = isAgentPresent(record.id)
            let waiting = hasActiveWait(record.id)
            let status = agentStatusText(isPresent: present, hasActiveWait: waiting, lastSeenAt: record.lastSeenAt, now: now)
            return ExternalAutovisorAgentPresenceItem(
                id: record.id,
                label: record.label,
                shortID: record.shortID,
                isPresent: present,
                hasActiveWait: waiting,
                lastSeenAt: record.lastSeenAt,
                statusText: status
            )
        }
    }

    private static func agentStatusText(isPresent: Bool, hasActiveWait: Bool, lastSeenAt: Date?, now: Date) -> String {
        if isPresent && hasActiveWait { return "Online · listening (wait_for_events)" }
        if isPresent {
            return lastSeenAt.map { "Online · last seen \(formatRelativeTimestamp($0, now: now))" } ?? "Online"
        }
        return lastSeenAt.map { "Offline · last seen \(formatRelativeTimestamp($0, now: now))" } ?? "Offline · never connected"
    }

    private static func makeExternalTasksAndWaiting(
        taskSummaries: [TaskSummary],
        loadedTask: (Int) -> NTMSTask?,
        isAgentPresent: (UUID) -> Bool
    ) -> (tasks: [ExternalAutovisorTaskRowItem], waitingByAgentID: [UUID: WaitingAgentGroup]) {
        var externalTaskItems: [ExternalAutovisorTaskRowItem] = []
        var waitingByAgentID: [UUID: WaitingAgentGroup] = [:]
        for summary in taskSummaries {
            let hydrated = loadedTask(summary.id)
            guard case .externalAgent(let identity) = (hydrated?.origin ?? summary.origin) else { continue }
            let waitingCount = pendingQuestionCount(for: summary, hydrated: hydrated)
            let isWaiting = waitingCount > 0
            externalTaskItems.append(
                ExternalAutovisorTaskRowItem(
                    id: summary.id,
                    title: summary.title,
                    status: summary.status,
                    agentIdentity: identity,
                    isWaitingForAnswer: isWaiting,
                    waitingQuestionCount: waitingCount
                )
            )
            guard isWaiting && !isAgentPresent(identity.id) else { continue }
            var group = waitingByAgentID[identity.id] ?? WaitingAgentGroup(identity: identity)
            group.taskIDs.append(summary.id)
            group.questionCount += waitingCount
            waitingByAgentID[identity.id] = group
        }
        return (externalTaskItems, waitingByAgentID)
    }

    private static func pendingQuestionCount(for summary: TaskSummary, hydrated: NTMSTask?) -> Int {
        let isClosed = hydrated != nil ? (hydrated?.closedAt != nil) : (summary.status == .done)
        guard !isClosed else { return 0 }
        if let hydrated { return hydrated.answerableSupervisorSteps.count }
        return summary.isWaitingForSupervisor ? max(1, summary.pendingSupervisorQuestionCount ?? 1) : 0
    }

    private static func makeOfflineBanners(
        waitingByAgentID: [UUID: WaitingAgentGroup],
        agentRecords: [HostedMCPAgentRecord],
        now: Date
    ) -> [ExternalAutovisorOfflineBanner] {
        let agentRecordByID = Dictionary(uniqueKeysWithValues: agentRecords.map { ($0.id, $0) })
        return waitingByAgentID.values
            .sorted { $0.identity.label.localizedCaseInsensitiveCompare($1.identity.label) == .orderedAscending }
            .map { group in
                let lastSeen = agentRecordByID[group.identity.id]?.lastSeenAt
                let sinceText = lastSeen.map { formatRelativeTimestamp($0, now: now) } ?? "never"
                let taskList = group.taskIDs.map { "#\($0)" }.joined(separator: ", ")
                return ExternalAutovisorOfflineBanner(
                    id: group.identity.id,
                    agentID: group.identity.id,
                    agentLabel: group.identity.label,
                    offlineSince: lastSeen,
                    sinceText: sinceText,
                    waitingTaskIDs: group.taskIDs,
                    waitingQuestionCount: group.questionCount,
                    headline: "Agent offline since \(sinceText) — tasks are waiting",
                    detail: "\(group.identity.label) is offline while \(taskList) wait for a Supervisor answer."
                )
            }
    }

    static func formatRelativeTimestamp(_ date: Date, now: Date = Date()) -> String {
        let delta = max(0, Int(now.timeIntervalSince(date)))
        if delta < 5 { return "just now" }
        if delta < 60 { return "\(delta)s ago" }
        let minutes = delta / 60
        if minutes < 60 { return "\(minutes)m ago" }
        let hours = minutes / 60
        if hours < 24 { return "\(hours)h ago" }
        let days = hours / 24
        return "\(days)d ago"
    }

    // MARK: - View-Presentation MCP Poll Collapsing (O(N))

    /// Tools classified as repetitive poll / passive status checks for visual transcript grouping.
    private static let pollCheckTools: Set<String> = [
        ExternalAutovisorToolNames.waitForEvents,
        ExternalAutovisorToolNames.folderStatus,
        ExternalAutovisorToolNames.listTasks,
        ExternalAutovisorToolNames.taskStatus,
        ExternalAutovisorToolNames.listTeams,
    ]

    /// Whether a feed row is a non-error poll or status check eligible for consecutive collapsing.
    static func isCollapsiblePollCheck(_ item: ExternalAutovisorFeedItem) -> Bool {
        !item.isError && !item.isAgentAction && pollCheckTools.contains(item.tool)
    }

    /// Collapses consecutive runs of 2+ repetitive poll/status rows in a single linear `O(N)` pass
    /// for visual presentation while keeping `ExternalAutovisorActivitySelection.items` unchanged.
    static func groupConsecutivePolls(
        _ items: [ExternalAutovisorFeedItem]
    ) -> [ExternalAutovisorTranscriptEntry] {
        var result: [ExternalAutovisorTranscriptEntry] = []
        result.reserveCapacity(items.count)

        var buffer: [ExternalAutovisorFeedItem] = []
        var orderedTools: [String] = []
        var seenTools: Set<String> = []

        func flushBuffer() {
            guard !buffer.isEmpty else { return }
            if buffer.count == 1 {
                result.append(.item(buffer[0]))
            } else if let newest = buffer.first, let oldest = buffer.last {
                result.append(.pollGroup(ExternalAutovisorPollGroup(
                    id: oldest.id,
                    items: buffer,
                    toolSummary: orderedTools.joined(separator: " · "),
                    newestTimestampText: newest.timestampText,
                    oldestTimestampText: oldest.timestampText
                )))
            }
            buffer.removeAll(keepingCapacity: true)
            orderedTools.removeAll(keepingCapacity: true)
            seenTools.removeAll(keepingCapacity: true)
        }

        for item in items {
            if isCollapsiblePollCheck(item) {
                buffer.append(item)
                if seenTools.insert(item.tool).inserted {
                    orderedTools.append(item.tool)
                }
            } else {
                flushBuffer()
                result.append(.item(item))
            }
        }
        flushBuffer()
        return result
    }
}

/// Visual presentation model for a collapsed run of consecutive MCP poll / status check rows.
struct ExternalAutovisorPollGroup: Equatable, Identifiable {
    /// Stable identity anchored on the oldest item in the run so newly appended polls at the top
    /// of the newest-first transcript preserve expand/collapse state.
    let id: UUID
    let items: [ExternalAutovisorFeedItem]
    let toolSummary: String
    let newestTimestampText: String
    let oldestTimestampText: String

    var count: Int { items.count }
}

/// One visual entry in the External Autovisor live transcript: either a single call row or a
/// collapsible group of consecutive poll/status checks.
enum ExternalAutovisorTranscriptEntry: Equatable, Identifiable {
    case item(ExternalAutovisorFeedItem)
    case pollGroup(ExternalAutovisorPollGroup)

    var id: UUID {
        switch self {
        case .item(let item): item.id
        case .pollGroup(let group): group.id
        }
    }
}
