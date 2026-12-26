import SwiftUI

// MARK: - Notification Type

/// Type of watchtower notification requiring Supervisor attention
nonisolated enum WatchtowerNotificationType {
    /// `toolCallID` is the identity of the `ask_supervisor` call that asked, taken
    /// from `StepToolCall.id` — a persisted `UUID`, so it survives a relaunch. It is
    /// what makes a dismissal target ONE question instead of "whatever this step is
    /// currently asking", which matters most in chat mode, where every assistant turn
    /// is another `ask_supervisor` call. Nil only on the escalation path, where the
    /// engine flips the waiting flag without appending a call.
    ///
    /// `isInquiry` says the role asked a QUESTIONNAIRE rather than a question, and the banner
    /// answers neither of them the same way: a form needs the card, and the card lives in the
    /// task. A `Bool` and not the questionnaire itself, because the banner renders none of it
    /// — the same shape, and the same reason, as `.bashApprovalNeeded` pointing at the
    /// Allow/Deny card instead of growing its own.
    case supervisorInput(
        stepID: String, question: String, role: Role, toolCallID: UUID?, isInquiry: Bool = false)
    case acceptance(stepID: String, roleID: String, roleName: String)
    case failed(stepID: String, role: Role, errorMessage: String?)
    case taskDone(taskID: Int, taskTitle: String)
    case timedOut(taskID: Int, taskTitle: String)
    /// A `bash` command is HELD awaiting Allow/Deny. The in-loop hold keeps the step
    /// `.running` (no `.needsSupervisorInput`), so for a BACKGROUND task this banner
    /// is the only Watchtower signal it's waiting. Informational pointer — the
    /// Allow/Deny/Always/Ask-AI card lives in the task's activity feed; the banner's
    /// open affordance navigates there.
    case bashApprovalNeeded(stepID: String, taskID: Int, command: String, role: Role, createdAt: Date)
    /// An MCP tool call is HELD awaiting Allow/Deny. Same shape and same reason as the
    /// bash case: the hold keeps the step `.running`, so for a BACKGROUND task this banner
    /// is the only Watchtower signal. Informational pointer — the card in the task's feed
    /// carries the whole arguments document, which is the thing that must be READ, and a
    /// banner is not where anything is read.
    case mcpApprovalNeeded(
        stepID: String, taskID: Int, toolName: String, serverName: String, role: Role,
        createdAt: Date)
    /// A native macOS integration call (Calendar, Reminders, Contacts — Autovisor only)
    /// is HELD awaiting Supervisor approval.
    case macOSApprovalNeeded(
        stepID: String, taskID: Int, integrationName: String, action: String, role: Role,
        createdAt: Date)
    /// A computer-use action (screen capture, click, typing, key press, scroll)
    /// is HELD awaiting Supervisor approval.
    case computerUseApprovalNeeded(
        stepID: String, taskID: Int, actionSummary: String, targetApp: String?, role: Role,
        createdAt: Date)

    func icon(isChatMode: Bool) -> String {
        if case .supervisorInput = self {
            return isChatMode ? "bubble.left.and.bubble.right" : "questionmark.bubble"
        }
        return nonInputIcon
    }

    private var nonInputIcon: String {
        switch self {
        case .supervisorInput: return "questionmark.bubble"
        case .acceptance: return "hand.raised.circle"
        case .failed: return "exclamationmark.triangle"
        case .taskDone: return "checkmark.circle"
        case .timedOut: return "clock.badge.exclamationmark"
        case .bashApprovalNeeded: return "terminal"
        case .mcpApprovalNeeded: return "server.rack"
        case .macOSApprovalNeeded: return "macwindow"
        case .computerUseApprovalNeeded: return "cursorarrow.rays"
        }
    }

    func color(isChatMode: Bool) -> Color {
        switch self {
        case .supervisorInput: return isChatMode ? Colors.info : Colors.gold
        case .acceptance: return Colors.purple
        case .failed: return Colors.error
        case .taskDone: return Colors.success
        case .timedOut: return Colors.warning
        case .bashApprovalNeeded, .mcpApprovalNeeded, .macOSApprovalNeeded,
             .computerUseApprovalNeeded:
            return Colors.warning
        }
    }

    func title(isChatMode: Bool) -> String {
        if let approvalTitle { return approvalTitle }
        switch self {
        case .supervisorInput(_, _, let role, _, _):
            return isChatMode ? "\(role.displayName) replied" : "\(role.displayName) needs your input"
        case .acceptance(_, _, let roleName):
            return "\(roleName) needs your review"
        case .failed(_, let role, _):
            return "\(role.displayName) encountered an error"
        case .taskDone(_, let taskTitle):
            return "\(taskTitle) completed"
        case .timedOut(_, let taskTitle):
            return "\(taskTitle) timed out"
        case .bashApprovalNeeded, .mcpApprovalNeeded, .macOSApprovalNeeded, .computerUseApprovalNeeded:
            return ""
        }
    }

    private var approvalTitle: String? {
        switch self {
        case .bashApprovalNeeded(_, _, _, let role, _):
            return "\(role.displayName) wants to run a command"
        case .mcpApprovalNeeded(_, _, let toolName, let serverName, let role, _):
            return "\(role.displayName) wants to call \(toolName) on \(serverName)"
        case .macOSApprovalNeeded(_, _, let integrationName, let action, let role, _):
            return "\(role.displayName) wants to run \(action) on \(integrationName)"
        case .computerUseApprovalNeeded(_, _, _, let targetApp, let role, _):
            let target = (targetApp?.isEmpty == false) ? targetApp! : "the screen"
            return "\(role.displayName) wants to control \(target)"
        case .supervisorInput, .acceptance, .failed, .taskDone, .timedOut:
            return nil
        }
    }

    /// Whether this notification surfaces an action *button* (answer / accept /
    /// review). `.failed` / `.timedOut` are informational — no inline action — so
    /// they're excluded here. `.bashApprovalNeeded` is a pointer: the rich Allow/Deny
    /// card lives in the task feed, so the banner only navigates (no inline action).
    var requiresAction: Bool {
        switch self {
        case .supervisorInput, .acceptance, .taskDone: return true
        case .failed, .timedOut, .bashApprovalNeeded, .mcpApprovalNeeded, .macOSApprovalNeeded,
             .computerUseApprovalNeeded:
            return false
        }
    }

    /// Whether this notification counts toward the "{N} tasks need you" headline.
    /// Distinct from `requiresAction`: it INCLUDES `.failed` / `.timedOut`,
    /// because a failed or timed-out task is unresolved and must be counted —
    /// otherwise the masthead reads "0 tasks need you" while a failure sits in
    /// the inbox. Every current notification needs attention; the explicit
    /// predicate keeps the headline honest if a purely-informational type is
    /// added later.
    var needsAttention: Bool {
        switch self {
        case .supervisorInput, .acceptance, .taskDone, .failed, .timedOut,
             .bashApprovalNeeded, .mcpApprovalNeeded, .macOSApprovalNeeded,
             .computerUseApprovalNeeded:
            return true
        }
    }

    /// Dismiss-set key WITHIN a task. `WatchtowerDismissKey` adds the task scope —
    /// this string alone is not a dismissal identity, because `stepID == roleID` and
    /// is therefore shared by every task on the same team.
    ///
    /// The three families the orchestrator retires event-wise — `.supervisorInput`,
    /// `.acceptance`, `.failed` — take their spelling from `WatchtowerDismissKey` (the
    /// `.supervisorInput` call-UUID / escalation-text fallback is documented on
    /// `supervisorInputTypeID`), because the two sides must never disagree on a key.
    /// `.taskDone` / `.timedOut` / `.bashApprovalNeeded` are spelled here: nothing
    /// retires them by key. `::` separator: step IDs never contain it.
    var dismissID: String {
        if let approvalDismissID { return approvalDismissID }
        switch self {
        case .supervisorInput(let stepID, let question, _, let toolCallID, _):
            return WatchtowerDismissKey.supervisorInputTypeID(
                stepID: stepID, toolCallID: toolCallID, question: question)
        case .acceptance(let stepID, _, _):
            return WatchtowerDismissKey.acceptanceTypeID(stepID: stepID)
        case .failed(let stepID, _, _):
            return WatchtowerDismissKey.failedTypeID(stepID: stepID)
        case .taskDone(let taskID, _): return String(taskID)
        case .timedOut(let taskID, _): return "timeout::\(taskID)"
        case .bashApprovalNeeded, .mcpApprovalNeeded, .macOSApprovalNeeded, .computerUseApprovalNeeded:
            return ""
        }
    }

    private var approvalDismissID: String? {
        switch self {
        case .bashApprovalNeeded(let stepID, let taskID, _, _, let createdAt):
            return "bash::\(taskID)::\(stepID)::\(createdAt.timeIntervalSince1970)"
        case .mcpApprovalNeeded(let stepID, let taskID, _, _, _, let createdAt):
            return "mcp::\(taskID)::\(stepID)::\(createdAt.timeIntervalSince1970)"
        case .macOSApprovalNeeded(let stepID, let taskID, _, _, _, let createdAt):
            return "macos::\(taskID)::\(stepID)::\(createdAt.timeIntervalSince1970)"
        case .computerUseApprovalNeeded(let stepID, let taskID, _, _, _, let createdAt):
            return "computer_use::\(taskID)::\(stepID)::\(createdAt.timeIntervalSince1970)"
        case .supervisorInput, .acceptance, .failed, .taskDone, .timedOut:
            return nil
        }
    }
}

// MARK: - Run + Watchtower Notification (Information Expert)

// MARK: - Watchtower Notification (task-scoped wrapper)

/// Wraps a `WatchtowerNotificationType` with the originating task context,
/// enabling multi-task notification display in the Watchtower.
nonisolated struct WatchtowerNotification: Identifiable {
    let taskID: Int
    let taskTitle: String
    let isChatMode: Bool
    let type: WatchtowerNotificationType

    /// Task-scoped dismissal identity. `type.dismissID` alone is NOT an identity —
    /// see `WatchtowerDismissKey`.
    var dismissKey: WatchtowerDismissKey {
        WatchtowerDismissKey(taskID: taskID, typeID: type.dismissID)
    }

    var id: String { dismissKey.storageKey }

    /// Count for the "{N} tasks need you" headline — notifications needing the
    /// Supervisor's attention, INCLUDING failed / timed-out (see
    /// `WatchtowerNotificationType.needsAttention`). Pure + testable.
    static func needsYouCount(_ notifications: [WatchtowerNotification]) -> Int {
        notifications.count(where: \.type.needsAttention)
    }
}

// MARK: - Run + All Watchtower Notifications

nonisolated extension Run {
    /// Returns ALL Watchtower notifications for this run (not just highest-priority).
    /// Dismissal filtering is handled by the caller (view state concern).
    func allWatchtowerNotifications(
        task: NTMSTask,
        teamRoles: [TeamRoleDefinition],
        bashApprovals: [BashApprovalRequest] = [],
        mcpApprovals: [MCPApprovalRequest] = [],
        macOSApprovals: [MacOSApprovalRequest] = [],
        computerUseApprovals: [ComputerUseApprovalRequest] = []
    ) -> [WatchtowerNotificationType] {
        var notifications: [WatchtowerNotificationType] = []
        var seenStepIDs: Set<String> = []
        let isChatMode = task.isChatMode

        appendBashAndMCPApprovals(
            taskID: task.id,
            bashApprovals: bashApprovals,
            mcpApprovals: mcpApprovals,
            into: &notifications
        )
        appendIntegrationApprovals(
            taskID: task.id,
            macOSApprovals: macOSApprovals,
            computerUseApprovals: computerUseApprovals,
            into: &notifications
        )
        appendSupervisorInputNotifications(
            taskID: task.id,
            seenStepIDs: &seenStepIDs,
            into: &notifications
        )
        if !isChatMode {
            appendAcceptanceNotifications(
                teamRoles: teamRoles,
                seenStepIDs: &seenStepIDs,
                into: &notifications
            )
        }
        appendFailedAndTaskLifecycleNotifications(
            task: task,
            isChatMode: isChatMode,
            seenStepIDs: seenStepIDs,
            into: &notifications
        )
        return notifications
    }

    private func appendBashAndMCPApprovals(
        taskID: Int,
        bashApprovals: [BashApprovalRequest],
        mcpApprovals: [MCPApprovalRequest],
        into notifications: inout [WatchtowerNotificationType]
    ) {
        // Held `bash` commands (cross-task discoverable). The step is `.running` while
        // the gate awaits, so this never collides with the input/acceptance/failed
        // loops below (those need other statuses) — append directly. Role resolved
        // from the holding step so the title can name it.
        for request in bashApprovals where request.taskID == taskID {
            let role = steps.first(where: { $0.id == request.stepID })?.role ?? Role.fromID(request.stepID)
            notifications.append(.bashApprovalNeeded(
                stepID: request.stepID, taskID: request.taskID, command: request.command,
                role: role, createdAt: request.createdAt))
        }

        // Held MCP calls, for the same reason and by the same rule.
        for request in mcpApprovals where request.taskID == taskID {
            let role = steps.first(where: { $0.id == request.stepID })?.role ?? Role.fromID(request.stepID)
            notifications.append(.mcpApprovalNeeded(
                stepID: request.stepID, taskID: request.taskID, toolName: request.toolTitle,
                serverName: request.serverDisplayName, role: role, createdAt: request.createdAt))
        }
    }

    private func appendIntegrationApprovals(
        taskID: Int,
        macOSApprovals: [MacOSApprovalRequest],
        computerUseApprovals: [ComputerUseApprovalRequest],
        into notifications: inout [WatchtowerNotificationType]
    ) {
        guard !macOSApprovals.isEmpty || !computerUseApprovals.isEmpty else { return }
        let roleByStepID = Dictionary(steps.map { ($0.id, $0.role) }, uniquingKeysWith: { first, _ in first })
        for request in macOSApprovals where request.taskID == taskID {
            let role = roleByStepID[request.stepID] ?? Role.fromID(request.stepID)
            notifications.append(.macOSApprovalNeeded(
                stepID: request.stepID, taskID: request.taskID,
                integrationName: request.integration.displayName, action: request.action,
                role: role, createdAt: request.createdAt))
        }
        for request in computerUseApprovals where request.taskID == taskID {
            let role = roleByStepID[request.stepID] ?? Role.fromID(request.stepID)
            notifications.append(.computerUseApprovalNeeded(
                stepID: request.stepID, taskID: request.taskID,
                actionSummary: request.actionSummary, targetApp: request.targetApp,
                role: role, createdAt: request.createdAt))
        }
    }

    private func appendSupervisorInputNotifications(
        taskID: Int,
        seenStepIDs: inout Set<String>,
        into notifications: inout [WatchtowerNotificationType]
    ) {
        // One producer for all three surfaces, so the banner, the composer chip and the
        // Quick Capture panel cannot describe different questions.
        for question in SupervisorQuestionInbox.pending(taskID: taskID, steps: steps) {
            notifications.append(.supervisorInput(
                stepID: question.stepID, question: question.headline, role: question.role,
                toolCallID: question.askCallID, isInquiry: question.inquiry != nil))
            seenStepIDs.insert(question.stepID)
        }
    }

    private func appendAcceptanceNotifications(
        teamRoles: [TeamRoleDefinition],
        seenStepIDs: inout Set<String>,
        into notifications: inout [WatchtowerNotificationType]
    ) {
        // Acceptance needed (skip in chat mode; skip steps already shown above).
        // The gate set comes from `AcceptanceService` rather than being re-spelled here.
        for roleID in AcceptanceService.actionableAcceptanceGates(run: self) {
            let roleName = teamRoles.first { $0.id == roleID }?.name ?? Role.fromID(roleID).displayName
            if let step = steps.last(where: { $0.effectiveRoleID == roleID }),
               !seenStepIDs.contains(step.id) {
                notifications.append(.acceptance(stepID: step.id, roleID: roleID, roleName: roleName))
                seenStepIDs.insert(step.id)
            }
        }
    }

    private func appendFailedAndTaskLifecycleNotifications(
        task: NTMSTask,
        isChatMode: Bool,
        seenStepIDs: Set<String>,
        into notifications: inout [WatchtowerNotificationType]
    ) {
        for step in steps where step.status == .failed && !seenStepIDs.contains(step.id) {
            notifications.append(.failed(stepID: step.id, role: step.role, errorMessage: nil))
        }
        if !isChatMode && task.isReadyForFinalAcceptance {
            notifications.append(.taskDone(taskID: task.id, taskTitle: task.title))
        }
        if latestPauseIsItsTimeout && task.derivedStatusFromActiveRun() == .paused {
            notifications.append(.timedOut(taskID: task.id, taskTitle: task.title))
        }
    }
}

