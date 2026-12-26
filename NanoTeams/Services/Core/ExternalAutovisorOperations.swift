import Foundation

/// Names of every MCP tool NanoTeams exposes to external Autovisor agents (§8.1).
/// Shared tools keep the exact names used by the in-app manager so `NextHint` suggestions
/// remain valid across both surfaces.
nonisolated enum ExternalAutovisorToolNames {
    static let folderStatus = "folder_status"
    static let listTeams = "list_teams"
    static let listTasks = ToolNames.listTasks
    static let taskStatus = ToolNames.taskStatus
    static let createManagedTask = ToolNames.createManagedTask
    static let controlTask = ToolNames.controlTask
    static let manageRole = ToolNames.manageRole
    static let answerTaskQuestion = ToolNames.answerTaskQuestion
    static let messageTask = ToolNames.messageTask
    static let scheduleTask = ToolNames.scheduleTask
    /// Published since 2026-11-13 (decision A3, revised): the person allows it per agent.
    static let setWorkFolderContext = ToolNames.setWorkFolderContext
    static let waitForEvents = ToolNames.waitForEvents
    static let taskResult = "task_result"
    static let readArtifact = "read_artifact"
    static let taskLog = "task_log"
    static let taskChanges = "task_changes"

    static let all: [String] = [
        folderStatus,
        listTeams,
        listTasks,
        taskStatus,
        createManagedTask,
        controlTask,
        manageRole,
        answerTaskQuestion,
        messageTask,
        scheduleTask,
        setWorkFolderContext,
        waitForEvents,
        taskResult,
        readArtifact,
        taskLog,
        taskChanges,
    ]
}

/// Namespace for external Autovisor operation constants and warnings (§8.1).
nonisolated enum ExternalAutovisorOperations {
    /// runtime-prompt
    static let llmUnreachableWarning = "LLM server is unreachable. Tasks may not execute until the server is online."

    /// The warning on a `set_timeout` reply when the task's last run is not going and began longer
    /// ago than the new value: the watchdog measures a continuation of that run from its start
    /// (`NTMSOrchestrator.evaluateRunTimeouts`), so continuing it pauses at the next tick (review R4).
    /// runtime-prompt
    static let continuationPausesAtOnceWarning =
        "This task's last run is not going and began longer ago than the new timeout. Continuing it (request_changes or restart) is measured from that start, so the watchdog pauses it at its next tick; a new run counts from its own start."
}

/// A refusal of an external Autovisor call, with the code an agent branches on and the call to
/// make next. The validation helpers return it; `errorResult` is the envelope.
nonisolated struct ExternalAutovisorError: Error, Sendable {
    let code: ToolErrorCode
    let message: String
    let details: [String: String]?
    let next: NextHint?
    /// The round whose start snapshot `task_changes` found missing — for the handler, which may
    /// hold the reason (`Run.snapshotFailures`). Never on the wire.
    var missingRoundStart: Int?

    init(_ message: String, code: ToolErrorCode = .commandFailed, details: [String: String]? = nil, next: NextHint? = nil) {
        self.code = code
        self.message = message
        self.details = details
        self.next = next
        self.missingRoundStart = nil
    }

    func errorResult(toolName: String, args: [String: Any]) -> ToolExecutionResult {
        makeErrorResult(toolName: toolName, args: args, code: code, message: message, details: details, next: next)
    }

    /// No top-level task with this id in the open folder — `list_tasks` lists the ones there are.
    static func taskNotFound(_ taskID: Int) -> ExternalAutovisorError {
        ExternalAutovisorError(
            LLMExecutionService.taskStatusNotFoundMessage(taskID: taskID),
            code: .taskNotFound,
            next: ExternalNextCall.taskIDs.hint())
    }

    /// The task is somebody else's. Nothing this agent may change there, but `task_status` answers
    /// for any task in the folder — with what is not this agent's left out. Until 2026-11-12 this
    /// named no next call at all (F6 L1), against the instructions' "refused calls carry a next
    /// suggestion".
    static func notOwner(_ taskID: Int) -> ExternalAutovisorError {
        ExternalAutovisorError(
            NTMSOrchestrator.foreignTaskRefusalMessage(taskID: taskID),
            code: .notOwner,
            next: ExternalNextCall.foreignTask.hint(taskID: taskID))
    }

    /// The folder changed while the call ran — `FOLDER_CHANGED`, the one code the external surface
    /// gives this case (N16 of the F6 acceptance: seven sites said `COMMAND_FAILED`, two said
    /// `FOLDER_CHANGED`, for the same sentence), and `folder_status` next (F6 L1).
    static var folderChanged: ExternalAutovisorError {
        ExternalAutovisorError(
            DeferredCallReplies.folderChanged, code: .folderChanged, next: ExternalNextCall.folderChanged.hint())
    }

    /// The folder changed after `create_managed_task` had CREATED its task: `FOLDER_CHANGED`, with
    /// the task in the message and in `details.task_id`. Until 2026-11-12 (E1 review R2) this was
    /// the plain folder-changed refusal, whose next call said "nothing was done in the one this
    /// call named" — and an agent without a `request_key` that believed it created the task again.
    static func folderChangedAfterCreation(taskID: Int) -> ExternalAutovisorError {
        ExternalAutovisorError(
            NTMSOrchestrator.createdBeforeFolderChangedMessage(taskID: taskID),
            code: .folderChanged,
            details: ["task_id": "\(taskID)"],
            next: ExternalNextCall.folderChanged.hint())
    }

    /// This refusal, with `hint` as its next call when it names none.
    func namingNext(_ hint: NextHint) -> ExternalAutovisorError {
        guard next == nil else { return self }
        var named = ExternalAutovisorError(message, code: code, details: details, next: hint)
        named.missingRoundStart = missingRoundStart
        return named
    }
}

extension BashExecutionMode {
    nonisolated var wireMode: String {
        switch self {
        case .off: "off"
        case .manual: "manual"
        case .semiAutomatic: "semi_automatic"
        case .auto: "auto"
        }
    }
}

extension ComputerUseMode {
    nonisolated var wireMode: String {
        switch self {
        case .off: "off"
        case .manual: "manual"
        case .semiAutomatic: "semi_automatic"
        case .auto: "auto"
        }
    }
}

extension MCPApprovalMode {
    nonisolated var wireMode: String {
        switch self {
        case .manual: "manual"
        case .semiAutomatic: "semi_automatic"
        case .auto: "auto"
        }
    }
}

/// Per-family approval availability for tasks running under the external Autovisor (§10.3).
/// Computed directly from `ApprovalGatedAvailability` and `MCPPermissionService.runsUnattended`
/// with `humanPresent: false`.
nonisolated struct ExternalAutovisorApprovals: Codable, Hashable, Sendable {
    struct BashApproval: Codable, Hashable, Sendable {
        var mode: String
        var availability: String
        var reason: String?
        var allow_rules: [String]
        var what_the_person_must_do: String?
    }

    struct FamilyApproval: Codable, Hashable, Sendable {
        var mode: String
        var availability: String
        var reason: String?
        var what_the_person_must_do: String?
    }

    struct MCPServerApproval: Codable, Hashable, Sendable {
        var slug: String
        var name: String
        var status: String
        var approval_mode: String
        var trusted: Bool
        var unattended_tools: [String]
        var withheld_tools: [String]
        var cross_server_transfer: String
    }

    struct MCPApprovals: Codable, Hashable, Sendable {
        var servers: [MCPServerApproval]
    }

    var bash: BashApproval
    var computer_use: FamilyApproval
    var mcp: MCPApprovals

    static func evaluate(
        bashMode: BashExecutionMode,
        bashAllowRules: [String] = [],
        computerUseMode: ComputerUseMode,
        mcpServers: [MCPGrantCatalogue.Server]
    ) -> ExternalAutovisorApprovals {
        let bashAvail = ApprovalGatedAvailability.forBash(mode: bashMode, humanPresent: false)
        let cuAvail = ApprovalGatedAvailability.forComputerUse(mode: computerUseMode, humanPresent: false)

        let servers = mcpServers.map { server -> MCPServerApproval in
            var unattended: [String] = []
            var withheld: [String] = []
            for tool in server.reviewedTools {
                if tool.runsUnattended {
                    unattended.append(tool.modelFacingName)
                } else {
                    withheld.append(tool.modelFacingName)
                }
            }
            let serverCrossTransfer = server.approvalMode == .auto
                ? "auto"
                : ToolErrorCode.approvalUnavailable.rawValue
            return MCPServerApproval(
                slug: server.slug.rawValue,
                name: MCPTextSanitizer.singleLine(server.displayName),
                status: server.status.displayLabel,
                approval_mode: server.approvalMode.wireMode,
                trusted: server.isTrusted,
                unattended_tools: unattended,
                withheld_tools: withheld,
                cross_server_transfer: serverCrossTransfer
            )
        }

        return ExternalAutovisorApprovals(
            bash: mapBash(mode: bashMode, availability: bashAvail, allowRules: bashAllowRules),
            computer_use: mapFamily(mode: computerUseMode.wireMode, availability: cuAvail),
            mcp: MCPApprovals(servers: servers)
        )
    }

    private static func mapBash(
        mode: BashExecutionMode,
        availability: ApprovalGatedAvailability,
        allowRules: [String]
    ) -> BashApproval {
        switch availability {
        case .available:
            return BashApproval(
                mode: mode.wireMode,
                availability: "available",
                reason: nil,
                allow_rules: allowRules,
                what_the_person_must_do: nil
            )
        case .readOnlyUnattended:
            return BashApproval(
                mode: mode.wireMode,
                availability: "read_only_and_allow_rules",
                reason: nil,
                allow_rules: allowRules,
                what_the_person_must_do: nil
            )
        case .withheld(.switchedOff):
            return BashApproval(
                mode: mode.wireMode,
                availability: "withheld",
                reason: "switched_off",
                allow_rules: allowRules,
                what_the_person_must_do: bashWhatThePersonMustDo(for: .switchedOff)
            )
        case .withheld(.noApprover):
            return BashApproval(
                mode: mode.wireMode,
                availability: "withheld",
                reason: "no_approver",
                allow_rules: allowRules,
                what_the_person_must_do: bashWhatThePersonMustDo(for: .noApprover)
            )
        }
    }

    /// What the person must do for bash to run with nobody to approve it. Unmarked until
    /// 2026-11-12 (F6 T3), under a registry row named for no builder.
    /// runtime-prompt
    static func bashWhatThePersonMustDo(for reason: ApprovalGatedAvailability.Reason) -> String {
        switch reason {
        case .switchedOff:
            return "Enable the bash tool in NanoTeams with Semi-automatic or Auto execution mode."
        case .noApprover:
            return "Change the bash execution mode in NanoTeams to Auto (or Semi-automatic with allow-rules for needed commands) so commands can run without interactive confirmation."
        }
    }

    /// What the person must do for computer use to run with nobody to approve it — the same
    /// field bash's withheld availability carries, which the `folder_status` description promises
    /// for every withheld family (review R5, 2026-11-12).
    /// runtime-prompt
    static func computerUseWhatThePersonMustDo(for reason: ApprovalGatedAvailability.Reason) -> String {
        switch reason {
        case .switchedOff:
            return "Enable computer use in NanoTeams with Semi-automatic or Auto mode."
        case .noApprover:
            return "Change the computer use mode in NanoTeams to Auto (or Semi-automatic for read-only actions) so actions can run without interactive confirmation."
        }
    }

    private static func mapFamily(
        mode: String,
        availability: ApprovalGatedAvailability
    ) -> FamilyApproval {
        switch availability {
        case .available:
            return FamilyApproval(mode: mode, availability: "available", reason: nil, what_the_person_must_do: nil)
        case .readOnlyUnattended:
            return FamilyApproval(
                mode: mode, availability: "read_only_unattended", reason: nil, what_the_person_must_do: nil)
        case .withheld(.switchedOff):
            return FamilyApproval(
                mode: mode, availability: "withheld", reason: "switched_off",
                what_the_person_must_do: computerUseWhatThePersonMustDo(for: .switchedOff))
        case .withheld(.noApprover):
            return FamilyApproval(
                mode: mode, availability: "withheld", reason: "no_approver",
                what_the_person_must_do: computerUseWhatThePersonMustDo(for: .noApprover))
        }
    }
}

// MARK: - Orchestrator External Operations (§8.1)

extension NTMSOrchestrator {

    /// Whether a run in this derived status is still going — the runs `set_timeout` measures a
    /// new value against (F6 C7).
    nonisolated static func runIsStillGoing(_ status: TaskStatus) -> Bool {
        switch status {
        case .running, .paused, .needsSupervisorInput: true
        case .waiting, .needsSupervisorAcceptance, .failed, .done: false
        }
    }

    /// The refusal of a `set_timeout` value at or below the elapsed time of a run still going.
    /// runtime-prompt
    nonisolated static func timeoutNotPastElapsedMessage(elapsedSeconds: Int) -> String {
        "New timeout must exceed elapsed run time (\(elapsedSeconds)s)."
    }

    /// runtime-prompt
    nonisolated static func foreignTaskRefusalMessage(taskID: Int) -> String {
        "Task #\(taskID) was not created by this agent. Only tasks created by this agent can be modified or inspected in detail."
    }

    /// What `set_work_folder_context` answers an agent the person has not allowed to replace the
    /// Work Folder Context: the fact, with the remedy beside it in `details.what_the_person_must_do`
    /// — the shape of a readiness refusal (`contextReplacementNotAllowedRemedy`).
    /// runtime-prompt
    nonisolated static let contextReplacementNotAllowedMessage =
        "This agent may not replace the work folder context: the person has not allowed it, and only they can. Nothing was changed."

    /// runtime-prompt
    nonisolated static let contextReplacementNotAllowedRemedy =
        "Allow this agent to replace the Work Folder Context in NanoTeams."

    /// The refusal of a `set_work_folder_context` whose text carries characters that change how it
    /// displays (`hiddenScalars`), after "Argument 'content' ". Refused, not cleaned: the person
    /// reads this text in Settings and a reading role reads it in its prompt, and an override or a
    /// directional mark stored in it would show the one a line the other does not read.
    /// runtime-prompt
    nonisolated static func contextHiddenCharactersDetail(count: Int, first: Unicode.Scalar, position: Int) -> String {
        let code = String(format: "U+%04X", first.value)
        let noun = count == 1 ? "character" : "characters"
        return "carries \(count) \(noun) that change how text displays — bidi controls, directional marks, tag characters or control characters, "
            + "the first \(code) at position \(position); nothing was written. Remove them and send the text again."
    }

    /// The refusal of an `expected_revision` that is not a string, after "Argument
    /// 'expected_revision' ".
    /// runtime-prompt
    nonisolated static let contextRevisionNotARevisionDetail =
        "must be the revision the work folder context was read with, as a string."

    /// What the prompt seam would remove from `text` (`MCPTextSanitizer.sanitizeDisplayedData`) —
    /// how many scalars, the first, and its 1-based position among the text's scalars — or `nil`
    /// when it removes nothing. The sanitizer only removes, so the kept text is a subsequence of
    /// the original and the first scalar where the two part is the first one removed.
    nonisolated static func hiddenScalars(in text: String) -> (count: Int, first: Unicode.Scalar, position: Int)? {
        let clean = MCPTextSanitizer.sanitizeDisplayedData(text)
        guard clean != text else { return nil }
        let original = Array(text.unicodeScalars)
        let kept = Array(clean.unicodeScalars)
        var index = 0
        while index < kept.count, original[index] == kept[index] { index += 1 }
        guard index < original.count else { return nil }
        return (original.count - kept.count, original[index], index + 1)
    }

    /// The argument `set_work_folder_context` carries the agent's read of the context in
    /// (`ProjectSettings.contextRevision`). Required: without it no write could tell a text the
    /// agent read from one the person typed since.
    nonisolated static let expectedRevisionKey = "expected_revision"

    /// The task `agentID` created with `requestKey`, read off the folder's index rows — the key is
    /// stored on the task, so it outlives the process and a folder switch. A deleted task frees
    /// its key; another agent's key is not this one's.
    nonisolated static func taskCreated(forRequestKey requestKey: String, by agentID: UUID, in rows: [TaskSummary]) -> Int? {
        rows.first { row in
            guard row.requestKey == requestKey, case .externalAgent(let identity)? = row.origin else { return false }
            return identity.id == agentID
        }?.id
    }

    /// runtime-prompt
    nonisolated static func requestInProgressMessage(requestKey: String) -> String {
        "A create with request_key '\(requestKey)' is still under way; its task appears in list_tasks with this request_key once it is created."
    }

    /// The reply to a create the folder change overtook after the task existed: which task, that
    /// what came after the creation may be missing, and that creating it again makes a second.
    /// runtime-prompt
    nonisolated static func createdBeforeFolderChangedMessage(taskID: Int) -> String {
        "Task #\(taskID) was created in the folder this call named, which closed before the call finished: "
            + "what the call asked for after the creation (attachments, a timeout, a schedule, the start) "
            + "may not have been done. The task stays in that folder; task_status reads it there once that "
            + "folder is open again, and creating it again makes a second task."
    }

    /// runtime-prompt
    nonisolated static func alreadyCreatedIdempotentMessage(taskID: Int, requestKey: String) -> String {
        "Task #\(taskID) was already created for request_key '\(requestKey)'."
    }

    /// The note beside `task_result`'s `changed_files`. Until 2026-11-12 (F6 T11) it sent the agent
    /// to `git status` / `git diff` — useless in a folder without git, and against the instructions,
    /// which send it to `task_changes`, the snapshot of every change in the pass.
    /// runtime-prompt
    nonisolated static let changedFilesBashNote =
        "Only files written with the team's file tools are listed. Changes made through bash are not: "
            + "task_changes shows every change to the work folder during a pass, bash included."

    /// Executes one external Autovisor MCP tool call on `@MainActor`, keeping the error/info
    /// banners the CALL raises off the person's screen, so all its refusals are delivered
    /// exclusively via the returned NanoTeams JSON envelope (§8.1, Ш13). Scoped to the call's own
    /// task tree (`suppressingBanners`): a banner any other task raises while the call is in
    /// flight — an agent in `wait_for_events` always has one — is the person's, and stays.
    func executeExternalAutovisorTool(
        name: String,
        args: [String: Any],
        agent: AgentIdentity,
        sessionID: String? = nil,
        now: Date = MonotonicClock.shared.now(),
        isCancelled: @Sendable () -> Bool = { Task.isCancelled }
    ) async -> ToolExecutionResult {
        noteExternalAutovisorActivity(now: now)
        return await suppressingBanners {
            await executeExternalAutovisorToolSuppressed(
                name: name, args: args, agent: agent, sessionID: sessionID, now: now, isCancelled: isCancelled)
        }
    }

    private func executeExternalAutovisorToolSuppressed(
        name: String,
        args: [String: Any],
        agent: AgentIdentity,
        sessionID: String?,
        now: Date,
        isCancelled: @Sendable () -> Bool
    ) async -> ToolExecutionResult {
        let lifecycle = currentFolderLifecycle
        let actor = AutovisorActor.externalAgent(agent, session: sessionID)
        let startedAt = ContinuousClock.now

        let preCallWaitingRoleID: String? = {
            guard name == ExternalAutovisorToolNames.answerTaskQuestion,
                  let taskID = try? requiredInt(args, "task_id")
            else {
                return nil
            }
            if let explicit = extractString(args, "role_id")?
                .trimmingCharacters(in: .whitespacesAndNewlines),
               !explicit.isEmpty
            {
                return explicit
            }
            return loadedTask(taskID)?.answerableSupervisorSteps.first?.effectiveRoleID
        }()

        let result: ToolExecutionResult
        if let refusal = HostedMCPCatalog.undeclaredArgumentsRefusal(toolName: name, args: args) {
            result = refusal
        } else {
            result = await dispatchExternalAutovisorTool(
                name: name, args: args, agent: agent, actor: actor,
                sessionID: sessionID, now: now, within: lifecycle, isCancelled: isCancelled
            )
        }

        let delivered = deliveredToExternalAgent(result, toolName: name, args: args, within: lifecycle)
        let elapsed = ContinuousClock.now - startedAt
        let durationMs = Double(elapsed.components.seconds) * 1_000.0
            + Double(elapsed.components.attoseconds) / 1_000_000_000_000_000.0
        recordExternalAutovisorActivity(
            tool: name,
            args: args,
            agent: agent,
            preCallRoleID: preCallWaitingRoleID,
            result: delivered,
            durationMs: durationMs,
            now: now,
            cancelled: isCancelled(),
            within: lifecycle
        )
        // Activity again at the END, on the clock the call began on, so a long call — a wait above
        // all — counts from when the agent got its answer, not from when it asked. Only in the
        // folder the call was for: a call that outlived its folder is no activity in the next.
        if isCurrentFolderLifecycle(lifecycle) {
            noteExternalAutovisorActivity(now: now.addingTimeInterval(durationMs / 1_000))
        }
        return delivered
    }

    /// The envelope as it leaves for the agent: a refusal that names no next call given the one its
    /// code answers (`ExternalNextCall.ensuringNext`, F6 L1), then its `next` hint fitted to the
    /// hosted tool it names (`HostedMCPNextHintCompletion`). The `folder_id` filled in is the one this call carried and
    /// PROVED — checked again here by the `validateActiveFolderID` its handler ran, in the lifecycle
    /// the call began in, so an id the call omitted or failed, or a folder that changed under it, is
    /// never supplied for it. Every hint-bearing handler ran that same check first, so the two agree.
    private func deliveredToExternalAgent(
        _ handled: ToolExecutionResult,
        toolName: String,
        args: [String: Any],
        within lifecycle: WorkFolderLifecycle
    ) -> ToolExecutionResult {
        let result = ExternalNextCall.ensuringNext(handled, toolName: toolName, args: args)
        let proven = try? validateActiveFolderID(from: args, required: true, within: lifecycle).get().folderID
        let completed = HostedMCPNextHintCompletion.completing(result.outputJSON, provenFolderID: proven)
        guard completed != result.outputJSON else { return result }
        var delivered = result
        delivered.outputJSON = completed
        return delivered
    }

    // MARK: - Validation Helpers

    /// The call's `folder_id` against the folder NanoTeams has open, in the lifecycle the call
    /// began in. The refusal is typed (`ExternalFolderRefusal`), so its code, message and next
    /// call are chosen by case and not read back out of a string.
    func validateActiveFolderID(
        from args: [String: Any],
        required: Bool,
        within lifecycle: WorkFolderLifecycle
    ) -> Result<(folderID: String, snapshot: WorkFolderContext), ExternalFolderRefusal> {
        let snap = snapshot
        if let refusal = ExternalFolderRefusal.classify(
            providedFolderID: extractString(args, "folder_id"),
            required: required,
            isFolderTransitionInProgress: isFolderTransitionInProgress,
            isLifecycleCurrent: isCurrentFolderLifecycle(lifecycle),
            isFolderInUseByAnotherProcess: workFolderHeldByAnotherProcess != nil,
            hasRealWorkFolder: hasRealWorkFolder,
            openFolderID: snap?.projection.id.uuidString
        ) {
            return .failure(refusal)
        }
        // `classify` refuses a missing snapshot as `.noWorkFolder`; this only unwraps it.
        guard let snap else { return .failure(.noWorkFolder) }
        return .success((snap.projection.id.uuidString, snap))
    }

    func loadAndVerifyOwnedTask(
        taskID: Int,
        folderID: String,
        agent: AgentIdentity,
        within lifecycle: WorkFolderLifecycle
    ) async -> Result<NTMSTask, ExternalAutovisorError> {
        if taskID == autovisorTaskID {
            return .failure(.taskNotFound(taskID))
        }
        await ensureTaskLoaded(taskID)
        guard hasRealWorkFolder,
              !isFolderTransitionInProgress,
              isCurrentFolderLifecycle(lifecycle),
              snapshot?.projection.id.uuidString.caseInsensitiveCompare(folderID) == .orderedSame
        else {
            return .failure(.folderChanged)
        }
        guard let task = loadedTask(taskID), task.parentTaskID == nil else {
            return .failure(.taskNotFound(taskID))
        }
        guard case .externalAgent(let owner) = task.origin, owner.id == agent.id else {
            return .failure(.notOwner(taskID))
        }
        return .success(task)
    }

    private func folderChangedToolError(toolName: String, args: [String: Any]) -> ToolExecutionResult {
        ExternalAutovisorError.folderChanged.errorResult(toolName: toolName, args: args)
    }

    /// The answer to a call the decoder read as another tool's command: `AutovisorToolDecoding` and
    /// the handler that asked it drifted apart. Unreachable while the two agree — loud in DEBUG, and
    /// in release an error that names what happened rather than a folder change that did not.
    private func decodedAsAnotherCommandError(
        toolName: String,
        args: [String: Any],
        command: AutovisorCommand
    ) -> ToolExecutionResult {
        assertionFailure("\(toolName) decoded as \(command)")
        return makeErrorResult(
            toolName: toolName,
            args: args,
            code: .commandFailed,
            message: "Internal error: the server decoded this \(toolName) call as a different command, "
                + "so nothing was done. Retrying the same call will not help."
        )
    }

    /// A write refused by readiness. The Autovisor off — or driven by the built-in model — is
    /// `AUTOVISOR_OFF`, with the state in `details.readiness` and `folder_status` next, which says
    /// who switched it and when; a folder that is opening or absent stays `COMMAND_FAILED`, the
    /// code `ExternalFolderRefusal` answers the same states with.
    nonisolated static func readinessRefusalResult(
        state: ExternalAutovisorReadiness.State,
        refusal: ExternalAutovisorReadiness.Refusal,
        toolName: String,
        args: [String: Any]
    ) -> ToolExecutionResult {
        switch refusal {
        case .autovisorDisabled, .builtInDriver:
            return makeErrorResult(
                toolName: toolName,
                args: args,
                code: .autovisorOff,
                message: refusal.message,
                details: ["readiness": state.rawValue],
                next: ExternalNextCall.autovisorOff.hint())
        case .folderTransition, .folderInUse, .noWorkFolder:
            return makeErrorResult(
                toolName: toolName, args: args, code: .commandFailed, message: refusal.message,
                next: ExternalNextCall.folderNotReady.hint())
        }
    }

    private func validateExternalWritePreconditions(
        toolName: String,
        args: [String: Any],
        within lifecycle: WorkFolderLifecycle
    ) -> Result<(folderID: String, snapshot: WorkFolderContext), ToolExecutionResult> {
        // A state that refuses is a state with a `Refusal` (`ExternalAutovisorReadiness.State.refusal`,
        // `nil` for `.ready` alone — which is what `allowsWrites` says), so the gate reads the
        // refusal itself. The fact AND the fix: every refusing state carries both, and this path
        // once sent only the fact — the agent could tell its user that something was off but not
        // which switch ends it, while the app held the sentence one field away. The instructions
        // promise "a refused call says why; follow its next suggestion"; without the remedy there
        // is no suggestion to follow. Until 2026-11-08 the message was read as an optional with a
        // fallback no refusing state could produce.
        let state = externalAutovisorReadiness.state
        if let refusal = state.refusal {
            return .failure(Self.readinessRefusalResult(state: state, refusal: refusal, toolName: toolName, args: args))
        }
        switch validateActiveFolderID(from: args, required: true, within: lifecycle) {
        case .failure(let refusal):
            return .failure(refusal.errorResult(toolName: toolName, args: args))
        case .success(let validated):
            return .success(validated)
        }
    }

    private func dispatchExternalAutovisorTool(
        name: String,
        args: [String: Any],
        agent: AgentIdentity,
        actor: AutovisorActor,
        sessionID: String?,
        now: Date,
        within lifecycle: WorkFolderLifecycle,
        isCancelled: @Sendable () -> Bool
    ) async -> ToolExecutionResult {
        if let readResult = await dispatchExternalReadTool(
            name: name, args: args, agent: agent, actor: actor,
            sessionID: sessionID, now: now, within: lifecycle
        ) {
            return readResult
        }
        if let writeResult = await dispatchExternalWriteTool(
            name: name, args: args, agent: agent, actor: actor,
            now: now, within: lifecycle, isCancelled: isCancelled
        ) {
            return writeResult
        }
        return makeErrorResult(
            toolName: name, args: args, code: .invalidArgs,
            message: "Unknown external Autovisor tool '\(name)'.",
            next: ExternalNextCall.unknownTool.hint()
        )
    }

    private func dispatchExternalReadTool(
        name: String,
        args: [String: Any],
        agent: AgentIdentity,
        actor: AutovisorActor,
        sessionID: String?,
        now: Date,
        within lifecycle: WorkFolderLifecycle
    ) async -> ToolExecutionResult? {
        if let result = await dispatchExternalFolderAndListReadTool(
            name: name, args: args, agent: agent, actor: actor, now: now, within: lifecycle
        ) {
            return result
        }
        return await dispatchExternalTaskDetailReadTool(
            name: name, args: args, agent: agent, sessionID: sessionID, within: lifecycle
        )
    }

    private func dispatchExternalFolderAndListReadTool(
        name: String,
        args: [String: Any],
        agent: AgentIdentity,
        actor: AutovisorActor,
        now: Date,
        within lifecycle: WorkFolderLifecycle
    ) async -> ToolExecutionResult? {
        switch name {
        case ExternalAutovisorToolNames.folderStatus:
            return await handleExternalFolderStatus(args: args, agent: agent, actor: actor, now: now)
        case ExternalAutovisorToolNames.listTeams:
            return handleExternalListTeams(args: args, within: lifecycle)
        case ExternalAutovisorToolNames.listTasks:
            return handleExternalListTasks(args: args, agent: agent, now: now, within: lifecycle)
        case ExternalAutovisorToolNames.taskStatus:
            return await handleExternalTaskStatus(args: args, agent: agent, now: now, within: lifecycle)
        default:
            return nil
        }
    }

    private func dispatchExternalTaskDetailReadTool(
        name: String,
        args: [String: Any],
        agent: AgentIdentity,
        sessionID: String?,
        within lifecycle: WorkFolderLifecycle
    ) async -> ToolExecutionResult? {
        switch name {
        case ExternalAutovisorToolNames.waitForEvents:
            return await handleExternalWaitForEvents(args: args, agent: agent, sessionID: sessionID)
        case ExternalAutovisorToolNames.taskResult:
            return await handleExternalTaskResult(args: args, agent: agent, within: lifecycle)
        case ExternalAutovisorToolNames.readArtifact:
            return await handleExternalReadArtifact(args: args, agent: agent, within: lifecycle)
        case ExternalAutovisorToolNames.taskLog:
            return await handleExternalTaskLog(args: args, agent: agent, within: lifecycle)
        case ExternalAutovisorToolNames.taskChanges:
            return await handleExternalTaskChanges(args: args, agent: agent, within: lifecycle)
        default:
            return nil
        }
    }

    private func dispatchExternalWriteTool(
        name: String,
        args: [String: Any],
        agent: AgentIdentity,
        actor: AutovisorActor,
        now: Date,
        within lifecycle: WorkFolderLifecycle,
        isCancelled: @Sendable () -> Bool
    ) async -> ToolExecutionResult? {
        switch name {
        case ExternalAutovisorToolNames.createManagedTask:
            return await handleExternalCreateManagedTask(
                args: args, agent: agent, actor: actor, now: now, within: lifecycle, isCancelled: isCancelled
            )
        case ExternalAutovisorToolNames.setWorkFolderContext:
            return await handleExternalSetWorkFolderContext(
                args: args, agent: agent, actor: actor, within: lifecycle, isCancelled: isCancelled
            )
        case ExternalAutovisorToolNames.controlTask,
             ExternalAutovisorToolNames.manageRole,
             ExternalAutovisorToolNames.answerTaskQuestion,
             ExternalAutovisorToolNames.messageTask:
            return await handleExternalSharedWriteTool(
                name: name, args: args, agent: agent, actor: actor, within: lifecycle
            )
        case ExternalAutovisorToolNames.scheduleTask:
            return await handleExternalScheduleTask(
                args: args, agent: agent, actor: actor, within: lifecycle
            )
        default:
            return nil
        }
    }

    // MARK: - Write Operations

    private struct CreateTaskResponse: Codable {
        var folder_id: String
        var status: String
        var task_id: Int
        var message: String
    }

    private struct ParsedCreateTaskOptions {
        let runTimeoutSeconds: TimeInterval?
        let recurrence: TaskRecurrence?
        let attachments: [String]
    }

    private func handleExternalCreateManagedTask(
        args: [String: Any],
        agent: AgentIdentity,
        actor: AutovisorActor,
        now: Date,
        within lifecycle: WorkFolderLifecycle,
        isCancelled: @Sendable () -> Bool
    ) async -> ToolExecutionResult {
        let toolName = ExternalAutovisorToolNames.createManagedTask
        let folderID: String
        let snap: WorkFolderContext
        switch validateExternalWritePreconditions(toolName: toolName, args: args, within: lifecycle) {
        case .failure(let errorResult): return errorResult
        case .success(let validated): (folderID, snap) = (validated.folderID, validated.snapshot)
        }
        guard case .success(let decoded) = AutovisorToolDecoding.decode(
            tool: toolName, args: args, surface: .externalMCP
        ), case .createManagedTask(let title, let brief, let teamID) = decoded else {
            return decodeFailureOrMismatchResult(toolName: toolName, args: args)
        }
        let requestKey = Self.nonEmptyRequestKey(from: args)
        if let retryResult = idempotentCreateRetryResult(
            toolName: toolName, args: args, agent: agent, folderID: folderID,
            requestKey: requestKey, tasks: snap.tasksIndex.tasks
        ) {
            return retryResult
        }
        let options: ParsedCreateTaskOptions
        switch parseCreateTaskOptions(toolName: toolName, args: args) {
        case .failure(let errorResult): return errorResult
        case .success(let parsed): options = parsed
        }
        return await executeReservedTaskCreation(
            toolName: toolName, args: args, folderID: folderID, title: title, brief: brief,
            teamID: teamID, options: options, agent: agent, actor: actor,
            snapshot: snap, requestKey: requestKey, now: now, within: lifecycle, isCancelled: isCancelled
        )
    }

    private func executeReservedTaskCreation(
        toolName: String,
        args: [String: Any],
        folderID: String,
        title: String,
        brief: String,
        teamID: String?,
        options: ParsedCreateTaskOptions,
        agent: AgentIdentity,
        actor: AutovisorActor,
        snapshot snap: WorkFolderContext,
        requestKey: String?,
        now: Date,
        within lifecycle: WorkFolderLifecycle,
        isCancelled: @Sendable () -> Bool
    ) async -> ToolExecutionResult {
        let reservation: AutovisorCreationLedger.Reservation
        switch reserveCreateSlot(toolName: toolName, args: args, agent: agent, actor: actor, snapshot: snap, requestKey: requestKey, now: now) {
        case .failure(let errorResult): return errorResult
        case .success(let reserved): reservation = reserved
        }
        var slotCommitted = false
        defer { if !slotCommitted { autovisorCreationLedger.rollback(reservation) } }
        let resolvedTeamID: NTMSID?
        switch await resolveCreateTeamSelection(
            toolName: toolName, args: args, teamID: teamID, snapshot: snap, lifecycle: lifecycle, isCancelled: isCancelled
        ) {
        case .failure(let errorResult): return errorResult
        case .success(let selectedID): resolvedTeamID = selectedID
        }
        let createdID: Int
        switch await performExternalTaskCreation(
            toolName: toolName, args: args, title: title, brief: brief, teamID: resolvedTeamID,
            agent: agent, requestKey: requestKey, within: lifecycle
        ) {
        case .failure(let errorResult): return errorResult
        case .success(let identifier): createdID = identifier
        }
        slotCommitted = true
        commitCreation(reservation, now: now)
        autovisorSeenTaskIDs.insert(createdID)
        return await finalizeCreatedManagedTask(
            toolName: toolName, args: args, folderID: folderID, createdID: createdID,
            title: title, options: options, within: lifecycle
        )
    }

    private func decodeFailureOrMismatchResult(toolName: String, args: [String: Any]) -> ToolExecutionResult {
        switch AutovisorToolDecoding.decode(tool: toolName, args: args, surface: .externalMCP) {
        case .failure(let failure): return failure.result
        case .success(let decoded): return decodedAsAnotherCommandError(toolName: toolName, args: args, command: decoded)
        }
    }

    nonisolated private static func nonEmptyRequestKey(from args: [String: Any]) -> String? {
        guard let raw = (args["request_key"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty
        else { return nil }
        return raw
    }

    private func idempotentCreateRetryResult(
        toolName: String,
        args: [String: Any],
        agent: AgentIdentity,
        folderID: String,
        requestKey: String?,
        tasks: [TaskSummary]
    ) -> ToolExecutionResult? {
        guard let requestKey else { return nil }
        if autovisorCreationLedger.isRequestInFlight(requestKey, for: agent.id) {
            return makeErrorResult(
                toolName: toolName, args: args, code: .requestInProgress,
                message: Self.requestInProgressMessage(requestKey: requestKey),
                next: ExternalNextCall.requestInProgress.hint()
            )
        }
        guard let existingID = Self.taskCreated(forRequestKey: requestKey, by: agent.id, in: tasks) else {
            return nil
        }
        return makeSuccessResult(
            toolName: toolName, args: args,
            data: CreateTaskResponse(
                folder_id: folderID, status: "already_created", task_id: existingID,
                message: Self.alreadyCreatedIdempotentMessage(taskID: existingID, requestKey: requestKey)
            )
        )
    }

    private func parseCreateTaskOptions(
        toolName: String,
        args: [String: Any]
    ) -> Result<ParsedCreateTaskOptions, ToolExecutionResult> {
        let runTimeoutSeconds: TimeInterval?
        switch parseCreateRunTimeoutSeconds(toolName: toolName, args: args) {
        case .failure(let errorResult): return .failure(errorResult)
        case .success(let timeout): runTimeoutSeconds = timeout
        }
        let parsedRecurrence: TaskRecurrence?
        switch parseCreateRecurrence(toolName: toolName, args: args) {
        case .failure(let errorResult): return .failure(errorResult)
        case .success(let recurrence): parsedRecurrence = recurrence
        }
        guard let rootURL = workFolderURL else {
            return .failure(folderChangedToolError(toolName: toolName, args: args))
        }
        switch validateExternalAttachmentPaths(from: args, workFolderRoot: rootURL) {
        case .failure(let error):
            return .failure(makeErrorResult(toolName: toolName, args: args, code: .invalidArgs, message: error.message))
        case .success(let relativePaths):
            return .success(ParsedCreateTaskOptions(
                runTimeoutSeconds: runTimeoutSeconds, recurrence: parsedRecurrence, attachments: relativePaths
            ))
        }
    }

    private func parseCreateRunTimeoutSeconds(
        toolName: String,
        args: [String: Any]
    ) -> Result<TimeInterval?, ToolExecutionResult> {
        guard let rawTimeout = args["run_timeout_seconds"] else { return .success(nil) }
        guard let seconds = optionalInt(["v": rawTimeout], "v"), seconds >= 0 else {
            return .failure(makeErrorResult(
                toolName: toolName, args: args, code: .invalidArgs,
                message: "Invalid parameter 'run_timeout_seconds': must be an integer >= 0."
            ))
        }
        return .success(seconds > 0 ? TimeInterval(seconds) : nil)
    }

    private func parseCreateRecurrence(
        toolName: String,
        args: [String: Any]
    ) -> Result<TaskRecurrence?, ToolExecutionResult> {
        switch Self.parseFlatSchedule(from: args, allowsClear: false) {
        case .failure(let error):
            return .failure(makeErrorResult(toolName: toolName, args: args, code: .invalidArgs, message: error.message))
        case .success(let scheduleOp):
            if case .set(let recurrence) = scheduleOp { return .success(recurrence) }
            return .success(nil)
        }
    }

    private func reserveCreateSlot(
        toolName: String,
        args: [String: Any],
        agent: AgentIdentity,
        actor: AutovisorActor,
        snapshot snap: WorkFolderContext,
        requestKey: String?,
        now: Date
    ) -> Result<AutovisorCreationLedger.Reservation, ToolExecutionResult> {
        let tuning = snap.workFolder.settings.autovisorTuning
        switch autovisorCreationLedger.tryReserveSlot(
            for: actor, tuning: tuning, runningCount: runningTopLevelTaskCount(for: actor),
            openExternalCount: openExternalTaskCount(for: agent.id), requestKey: requestKey, now: now
        ) {
        case .success(let reserved):
            return .success(reserved)
        case .failure(let rejection):
            return .failure(creationLimitErrorResult(toolName: toolName, args: args, agent: agent, rejection: rejection, now: now))
        }
    }

    private func creationLimitErrorResult(
        toolName: String,
        args: [String: Any],
        agent: AgentIdentity,
        rejection: AutovisorCreationLedger.RejectionReason,
        now: Date
    ) -> ToolExecutionResult {
        let reply: AutovisorReply
        var details: [String: String]
        switch rejection {
        case .tooManyRunning(let count, let limit):
            reply = .tooManyRunning(count: count)
            details = ["limit": "running", "count": "\(count)", "max": "\(limit)"]
        case .tooManyOpenTasks(let count, let limit):
            reply = .openTaskLimitReached(count: count, limit: limit)
            details = ["limit": "open", "count": "\(count)", "max": "\(limit)"]
        case .windowCreationLimitReached(let limit, let windowMinutes):
            reply = .creationWindowLimitReached(limit: limit, windowMinutes: windowMinutes)
            details = ["limit": "window", "max": "\(limit)", "window_minutes": "\(windowMinutes)"]
            if let reopensAt = autovisorCreationLedger.externalWindowReopensAt(
                for: agent.id, windowMinutes: windowMinutes, now: now
            ) {
                details["retry_at"] = JSONCoderFactory.iso8601Formatter.string(from: reopensAt)
            }
        case .reviewCreationLimitReached(let limit):
            reply = .creationLimitReached(limit: limit)
            details = ["limit": "review", "max": "\(limit)"]
        }
        return makeErrorResult(
            toolName: toolName, args: args, code: .limitReached, message: reply.text,
            details: details, next: ExternalNextCall.limitReached.hint()
        )
    }

    private func resolveCreateTeamSelection(
        toolName: String,
        args: [String: Any],
        teamID: String?,
        snapshot snap: WorkFolderContext,
        lifecycle: WorkFolderLifecycle,
        isCancelled: @Sendable () -> Bool
    ) async -> Result<NTMSID?, ToolExecutionResult> {
        let allTeams = snap.workFolder.teams
        let activeTeam = snap.workFolder.activeTeam
        let teamPolicy = AutovisorTeamPolicy(settings: snap.workFolder.settings)
        let resolution = teamPolicy.classify(teamID: teamID, allTeams: allTeams, activeTeam: activeTeam)
        if let message = teamPolicy.failureMessage(
            for: resolution,
            allTeams: allTeams,
            omitPathIsViable: Self.isOmitTeamPathViable(activeTeam: activeTeam, teamPolicy: teamPolicy),
            surface: .externalMCP
        ) {
            return .failure(makeErrorResult(
                toolName: toolName, args: args, code: .teamRefused, message: message,
                next: ExternalNextCall.teams.hint()
            ))
        }
        if isCancelled() {
            return .failure(makeCancelledResult(toolName: toolName, argumentsJSON: encodeArgsToJSON(args)))
        }
        return await resolveApprovedTeamResolution(
            resolution, toolName: toolName, args: args, lifecycle: lifecycle, isCancelled: isCancelled
        )
    }

    private func resolveApprovedTeamResolution(
        _ resolution: AutovisorTeamPolicy.ManagedTeamResolution,
        toolName: String,
        args: [String: Any],
        lifecycle: WorkFolderLifecycle,
        isCancelled: @Sendable () -> Bool
    ) async -> Result<NTMSID?, ToolExecutionResult> {
        switch resolution {
        case .generated:
            let generatedID = await ensureGeneratedTeamID()
            guard isCurrentFolderLifecycle(lifecycle) else {
                return .failure(folderChangedToolError(toolName: toolName, args: args))
            }
            if isCancelled() {
                return .failure(makeCancelledResult(toolName: toolName, argumentsJSON: encodeArgsToJSON(args)))
            }
            return .success(generatedID)
        case .team(let id):
            return .success(id)
        default:
            return .success(nil)
        }
    }

    private func performExternalTaskCreation(
        toolName: String,
        args: [String: Any],
        title: String,
        brief: String,
        teamID: NTMSID?,
        agent: AgentIdentity,
        requestKey: String?,
        within lifecycle: WorkFolderLifecycle
    ) async -> Result<Int, ToolExecutionResult> {
        let (creation, creationError) = await surfacingError {
            await createTask(
                title: title, supervisorTask: brief, preferredTeamID: teamID, makeActive: false,
                origin: .externalAgent(agent), requestKey: requestKey, within: lifecycle
            )
        }
        switch creation {
        case .created(let id):
            return .success(id)
        case .folderChanged:
            return .failure(folderChangedToolError(toolName: toolName, args: args))
        case .notCreated:
            return .failure(makeErrorResult(
                toolName: toolName, args: args, code: .commandFailed,
                message: creationError ?? AutovisorReply.creationFailed.text
            ))
        }
    }

    private func finalizeCreatedManagedTask(
        toolName: String,
        args: [String: Any],
        folderID: String,
        createdID: Int,
        title: String,
        options: ParsedCreateTaskOptions,
        within lifecycle: WorkFolderLifecycle
    ) async -> ToolExecutionResult {
        func createdThenFolderChanged() -> ToolExecutionResult {
            ExternalAutovisorError.folderChangedAfterCreation(taskID: createdID).errorResult(toolName: toolName, args: args)
        }
        await ensureTaskLoaded(createdID)
        guard isCurrentFolderLifecycle(lifecycle) else { return createdThenFolderChanged() }
        guard await applyCreatedTaskOptions(createdID: createdID, options: options, within: lifecycle) else {
            return createdThenFolderChanged()
        }
        let outcome = await startOrDescribeCreatedTask(
            createdID: createdID, title: title, recurrence: options.recurrence, within: lifecycle
        )
        guard let (status, messageText) = outcome else { return createdThenFolderChanged() }
        var warnings: [String] = []
        if (await llmReachability()).reachable == false {
            warnings.append(ExternalAutovisorOperations.llmUnreachableWarning)
        }
        return makeSuccessResult(
            toolName: toolName, args: args,
            data: CreateTaskResponse(folder_id: folderID, status: status, task_id: createdID, message: messageText),
            meta: ToolResultMeta(warnings: warnings)
        )
    }

    private func applyCreatedTaskOptions(
        createdID: Int,
        options: ParsedCreateTaskOptions,
        within lifecycle: WorkFolderLifecycle
    ) async -> Bool {
        guard !options.attachments.isEmpty || options.runTimeoutSeconds != nil || options.recurrence != nil else {
            return true
        }
        await mutateTask(taskID: createdID) { task in
            if !options.attachments.isEmpty { task.attachmentPaths = options.attachments }
            if let timeout = options.runTimeoutSeconds { task.runTimeoutSeconds = timeout }
            if var recurrence = options.recurrence {
                recurrence.reschedule(after: Date())
                task.recurrence = recurrence
            }
        }
        return isCurrentFolderLifecycle(lifecycle)
    }

    private func startOrDescribeCreatedTask(
        createdID: Int,
        title: String,
        recurrence: TaskRecurrence?,
        within lifecycle: WorkFolderLifecycle
    ) async -> (status: String, message: String)? {
        if case let .once(date)? = recurrence?.rule {
            return ("created_scheduled", AutovisorReply.createdScheduled(taskID: createdID, title: title, runAt: date).text)
        }
        if let refusal = externalAutovisorReadiness.state.refusal {
            return ("created_not_started", AutovisorReply.createdNotStarted(taskID: createdID, title: title, reason: refusal.message).text)
        }
        let startError = await surfacingError { await startRun(taskID: createdID) }.error
        guard isCurrentFolderLifecycle(lifecycle) else { return nil }
        let started = (loadedTask(createdID)?.runs.isEmpty == false) || isGeneratingTeam(taskID: createdID)
        let reply: AutovisorReply = started
            ? .createdAndStarted(taskID: createdID, title: title)
            : .createdNotStarted(taskID: createdID, title: title, reason: startError)
        return (started ? "created_and_started" : "created_not_started", reply.text)
    }

    private func validateExternalAttachmentPaths(
        from args: [String: Any],
        workFolderRoot: URL
    ) -> Result<[String], ExternalAutovisorError> {
        guard let rawValue = args["attachments"] else { return .success([]) }
        guard let rawList = rawValue as? [Any] else {
            return .failure(.init("Invalid parameter 'attachments': expected an array of relative file paths."))
        }
        let paths = NTMSPaths(workFolderRoot: workFolderRoot)
        let resolver = SandboxPathResolver(workFolderRoot: workFolderRoot, internalDir: paths.nanoteamsDir)
        let resolvedRoot = workFolderRoot.resolvingSymlinksInPath().standardizedFileURL
        let resolvedNanoteams = paths.nanoteamsDir.resolvingSymlinksInPath().standardizedFileURL

        var result: [String] = []
        for item in rawList {
            switch validateSingleExternalAttachment(
                item, paths: paths, resolver: resolver,
                resolvedRoot: resolvedRoot, resolvedNanoteams: resolvedNanoteams
            ) {
            case .failure(let error): return .failure(error)
            case .success(let relativePath): result.append(relativePath)
            }
        }
        return .success(result)
    }

    private func validateSingleExternalAttachment(
        _ item: Any,
        paths: NTMSPaths,
        resolver: SandboxPathResolver,
        resolvedRoot: URL,
        resolvedNanoteams: URL
    ) -> Result<String, ExternalAutovisorError> {
        guard let rawPath = (item as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawPath.isEmpty
        else {
            return .failure(.init("Invalid parameter 'attachments': every attachment path must be a non-empty string."))
        }
        if rawPath.hasPrefix("/") || rawPath.hasPrefix("~") {
            return .failure(.init(SandboxPathError.absolutePathNotAllowed(rawPath).message))
        }
        let candidateURL: URL
        do {
            candidateURL = try resolver.resolveFileURL(relativePath: rawPath)
        } catch let error as SandboxPathError {
            return .failure(.init(error.message))
        } catch {
            return .failure(.init(error.localizedDescription))
        }
        let symlinkResolved = candidateURL.resolvingSymlinksInPath().standardizedFileURL
        let relative = paths.relativePathFromProjectRoot(for: symlinkResolved)
        guard symlinkResolved != resolvedRoot,
              !relative.isEmpty,
              SandboxPathResolver.isWithin(candidate: symlinkResolved, container: resolvedRoot),
              !SandboxPathResolver.isWithin(candidate: symlinkResolved, container: resolvedNanoteams)
        else {
            return .failure(.init(SandboxPathError.outsideSandbox(rawPath).message))
        }
        var isDir: ObjCBool = false
        guard fileManager.fileExists(atPath: symlinkResolved.path, isDirectory: &isDir),
              !isDir.boolValue
        else {
            return .failure(.init("Attachment file not found: \(rawPath)"))
        }
        return .success(relative)
    }

    private func handleExternalSharedWriteTool(
        name: String,
        args: [String: Any],
        agent: AgentIdentity,
        actor: AutovisorActor,
        within lifecycle: WorkFolderLifecycle
    ) async -> ToolExecutionResult {
        let folderID: String
        switch validateExternalWritePreconditions(toolName: name, args: args, within: lifecycle) {
        case .failure(let errorResult):
            return errorResult
        case .success(let validated):
            folderID = validated.folderID
        }

        var argsForDecode = args
        argsForDecode.removeValue(forKey: "folder_id")
        let command: AutovisorCommand
        switch AutovisorToolDecoding.decode(tool: name, args: argsForDecode, surface: .externalMCP) {
        case .failure(let failure):
            return failure.result
        case .success(let decoded):
            command = decoded
        }
        guard let action = command.autovisorAction, let targetTaskID = action.targetTaskID else {
            return decodedAsAnotherCommandError(toolName: name, args: args, command: command)
        }

        switch await loadAndVerifyOwnedTask(
            taskID: targetTaskID,
            folderID: folderID,
            agent: agent,
            within: lifecycle
        ) {
        case .failure(let error):
            return error.errorResult(toolName: name, args: args)
        case .success:
            break
        }

        let result = await performAutovisorAction(action, as: actor, within: lifecycle)
        if result.ok {
            struct WriteOKData: Codable {
                var folder_id: String
                var status: String
                var message: String
                var task_id: Int?
                var timeout: AutovisorTimeoutInfo?
            }

            return makeSuccessResult(
                toolName: name,
                args: args,
                data: WriteOKData(
                    folder_id: folderID,
                    status: result.outcome?.rawValue ?? "ok",
                    message: result.message,
                    task_id: result.createdTaskID ?? targetTaskID,
                    timeout: result.timeout
                ),
                next: result.next,
                meta: ToolResultMeta(warnings: result.warnings)
            )
        }
        return makeErrorResult(
            toolName: name,
            args: args,
            code: Self.externalCode(for: result.failure),
            message: result.message,
            details: result.errorDetails ?? Self.externalDetails(for: result.failure),
            next: result.next ?? Self.externalNext(for: result.failure, taskID: targetTaskID, call: args)
        )
    }

    /// The code a refused action carries to an external agent: its cause where the action named
    /// one, `COMMAND_FAILED` for every other refusal.
    nonisolated static func externalCode(for failure: AutovisorActionFailure?) -> ToolErrorCode {
        switch failure {
        case .taskNotFound?: .taskNotFound
        case .roleNotFound?: .roleNotFound
        case .notWaiting?: .notWaiting
        case .limitReached?: .limitReached
        case .pausedByPerson?: .pausedByPerson
        case .contextChanged?: .conflict
        case .invalidArgs?: .invalidArgs
        case nil: .commandFailed
        }
    }

    /// What a refused action's code says beside its message: the pause that stands, for a verb
    /// the person's Pause refused — the reason `task_status` and the `paused` event give.
    nonisolated static func externalDetails(for failure: AutovisorActionFailure?) -> [String: String]? {
        switch failure {
        case .pausedByPerson?: ["pause_reason": AutovisorPauseReason.byPerson.rawValue]
        case .taskNotFound?, .roleNotFound?, .notWaiting?, .limitReached?, .contextChanged?,
             .invalidArgs?, nil: nil
        }
    }

    /// The call after a refusal the action gave no next call for: whoever got to a question first
    /// is in `task_log`'s `from`; a task id that names nothing is answered by `list_tasks`.
    ///
    /// `call` is the refused call's own arguments: the hint sends again what its case carries
    /// (`ExternalNextCall.carriedArguments`) and the tool it names declares.
    nonisolated static func externalNext(
        for failure: AutovisorActionFailure?, taskID: Int, call: [String: Any] = [:]
    ) -> NextHint {
        let next: ExternalNextCall = switch failure {
        case .notWaiting?: .whoSpoke
        case .taskNotFound?: .taskIDs
        case .roleNotFound?: .roles
        case .limitReached?: .limitReached
        case .pausedByPerson?: .personsResume
        case .contextChanged?: .currentContext
        case .invalidArgs?: .timeout
        case nil: .taskState
        }
        return next.hint(taskID: taskID, call: call)
    }

    /// `set_work_folder_context` from an external agent: the action the built-in manager's tool
    /// performs (`performAutovisorAction(.setWorkFolderContext)`), behind the checks a writer from
    /// outside needs for a text the person's own tasks read too (decision A3, revised 2026-11-13).
    /// Before this handler runs, the dispatcher has refused an undeclared argument by name
    /// (`HostedMCPCatalog.undeclaredArgumentsRefusal`), ahead of readiness and the switch, as for
    /// every tool. Then, in order, each refusing with nothing written:
    /// 1. readiness and `folder_id`, as for every write (`validateExternalWritePreconditions`);
    /// 2. the person's switch for this agent (`NOT_ALLOWED`), before anything else it sent is read;
    /// 3. the shared decoder: `content` a string, not empty;
    /// 4. characters that change how text displays (`hiddenScalars`);
    /// 5. an `expected_revision` that is missing or no string;
    /// 6. a call the agent withdrew while it waited for the main actor (`CANCELLED`).
    /// The revision itself is compared inside the write (`updateWorkFolderContext`) — `CONFLICT`
    /// when the text moved — and a folder that changed under the call is `FOLDER_CHANGED`.
    private func handleExternalSetWorkFolderContext(
        args: [String: Any],
        agent: AgentIdentity,
        actor: AutovisorActor,
        within lifecycle: WorkFolderLifecycle,
        isCancelled: @Sendable () -> Bool
    ) async -> ToolExecutionResult {
        let toolName = ExternalAutovisorToolNames.setWorkFolderContext
        let folderID: String
        switch validateExternalWritePreconditions(toolName: toolName, args: args, within: lifecycle) {
        case .failure(let errorResult):
            return errorResult
        case .success(let validated):
            folderID = validated.folderID
        }
        guard externalAgentMayReplaceWorkFolderContext(agent) else {
            return makeErrorResult(
                toolName: toolName,
                args: args,
                code: .notAllowed,
                message: Self.contextReplacementNotAllowedMessage,
                details: ["what_the_person_must_do": Self.contextReplacementNotAllowedRemedy])
        }

        var argsForDecode = args
        argsForDecode.removeValue(forKey: "folder_id")
        let expectedRaw = argsForDecode.removeValue(forKey: Self.expectedRevisionKey)
        let validatedInput: (content: String, expectedRevision: String)
        switch validateContextWriteInput(
            toolName: toolName, args: args, argsForDecode: argsForDecode, expectedRaw: expectedRaw
        ) {
        case .failure(let errorResult): return errorResult
        case .success(let input): validatedInput = input
        }
        if isCancelled() {
            return makeCancelledResult(toolName: toolName, argumentsJSON: encodeArgsToJSON(args))
        }
        let result = await performAutovisorAction(
            .setWorkFolderContext(content: validatedInput.content, expectedRevision: validatedInput.expectedRevision),
            as: actor, within: lifecycle
        )
        guard isCurrentFolderLifecycle(lifecycle) else {
            return folderChangedToolError(toolName: toolName, args: args)
        }
        return formatSetWorkFolderContextResult(result, folderID: folderID, toolName: toolName, args: args)
    }

    private func validateContextWriteInput(
        toolName: String,
        args: [String: Any],
        argsForDecode: [String: Any],
        expectedRaw: Any?
    ) -> Result<(content: String, expectedRevision: String), ToolExecutionResult> {
        let content: String
        switch decodeContextReplacementContent(toolName: toolName, args: args, argsForDecode: argsForDecode) {
        case .failure(let errorResult): return .failure(errorResult)
        case .success(let decodedContent): content = decodedContent
        }
        switch parseExpectedContextRevision(raw: expectedRaw, toolName: toolName, args: args) {
        case .failure(let errorResult): return .failure(errorResult)
        case .success(let revision): return .success((content, revision))
        }
    }

    private func decodeContextReplacementContent(
        toolName: String,
        args: [String: Any],
        argsForDecode: [String: Any]
    ) -> Result<String, ToolExecutionResult> {
        let command: AutovisorCommand
        switch AutovisorToolDecoding.decode(tool: toolName, args: argsForDecode, surface: .externalMCP) {
        case .failure(let failure):
            return .failure(failure.result)
        case .success(let decoded):
            command = decoded
        }
        guard case .setWorkFolderContext(let content) = command else {
            return .failure(decodedAsAnotherCommandError(toolName: toolName, args: args, command: command))
        }
        if let hidden = Self.hiddenScalars(in: content) {
            return .failure(ToolErrorHandler.envelope(
                for: ToolArgumentError.invalidValue(
                    key: "content",
                    detail: Self.contextHiddenCharactersDetail(
                        count: hidden.count, first: hidden.first, position: hidden.position)),
                toolName: toolName,
                args: args))
        }
        return .success(content)
    }

    private func parseExpectedContextRevision(
        raw expectedRaw: Any?,
        toolName: String,
        args: [String: Any]
    ) -> Result<String, ToolExecutionResult> {
        switch expectedRaw {
        case let raw as String where !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty:
            return .success(raw.trimmingCharacters(in: .whitespacesAndNewlines))
        case nil, is NSNull, is String:
            return .failure(makeErrorResult(
                toolName: toolName,
                args: args,
                code: .invalidArgs,
                message: ToolArgumentError.missingRequired(Self.expectedRevisionKey).localizedDescription,
                next: ExternalNextCall.currentContext.hint()))
        default:
            return .failure(ToolErrorHandler.envelope(
                for: ToolArgumentError.invalidValue(
                    key: Self.expectedRevisionKey, detail: Self.contextRevisionNotARevisionDetail),
                toolName: toolName,
                args: args))
        }
    }

    private func formatSetWorkFolderContextResult(
        _ result: AutovisorActionResult,
        folderID: String,
        toolName: String,
        args: [String: Any]
    ) -> ToolExecutionResult {
        if result.ok {
            struct ContextWriteData: Codable {
                var folder_id: String
                var status: String
                var message: String
            }
            return makeSuccessResult(
                toolName: toolName,
                args: args,
                data: ContextWriteData(folder_id: folderID, status: "ok", message: result.message))
        }
        return makeErrorResult(
            toolName: toolName,
            args: args,
            code: Self.externalCode(for: result.failure),
            message: result.message,
            details: Self.externalDetails(for: result.failure),
            next: result.failure == .contextChanged ? ExternalNextCall.currentContext.hint() : result.next)
    }

    private func handleExternalScheduleTask(
        args: [String: Any],
        agent: AgentIdentity,
        actor: AutovisorActor,
        within lifecycle: WorkFolderLifecycle
    ) async -> ToolExecutionResult {
        let toolName = ExternalAutovisorToolNames.scheduleTask
        let folderID: String
        switch validateExternalWritePreconditions(toolName: toolName, args: args, within: lifecycle) {
        case .failure(let errorResult):
            return errorResult
        case .success(let validated):
            folderID = validated.folderID
        }
        guard let taskID = try? requiredInt(args, "task_id") else {
            return makeErrorResult(
                toolName: toolName,
                args: args,
                code: .invalidArgs,
                message: "Missing required parameter: task_id",
                next: ExternalNextCall.taskIDs.hint()
            )
        }

        let scheduleNext = ExternalNextCall.schedule.hint(taskID: taskID)
        let scheduleOp: FlatScheduleOperation
        switch parseRequestedScheduleOperation(toolName: toolName, args: args, scheduleNext: scheduleNext) {
        case .failure(let errorResult): return errorResult
        case .success(let parsed): scheduleOp = parsed
        }
        switch await loadAndVerifyOwnedTask(
            taskID: taskID, folderID: folderID, agent: agent, within: lifecycle
        ) {
        case .failure(let error): return error.errorResult(toolName: toolName, args: args)
        case .success: break
        }
        return await applyParsedSchedule(
            scheduleOp, taskID: taskID, folderID: folderID,
            toolName: toolName, args: args, actor: actor,
            within: lifecycle, scheduleNext: scheduleNext
        )
    }

    private func parseRequestedScheduleOperation(
        toolName: String,
        args: [String: Any],
        scheduleNext: NextHint
    ) -> Result<FlatScheduleOperation, ToolExecutionResult> {
        switch Self.parseFlatSchedule(from: args, allowsClear: true) {
        case .failure(let error):
            return .failure(makeErrorResult(
                toolName: toolName, args: args, code: .invalidArgs, message: error.message, next: scheduleNext))
        case .success(let parsed):
            if case .none = parsed {
                return .failure(makeErrorResult(
                    toolName: toolName, args: args, code: .invalidArgs,
                    message: "Specify a schedule (repeat_every_minutes, repeat_daily_at, repeat_monthly_day, run_once_at) or clear: true.",
                    next: scheduleNext
                ))
            }
            return .success(parsed)
        }
    }

    private struct ScheduleData: Codable {
        var folder_id: String
        var status: String
        var task_id: Int
        var message: String
    }

    private func applyParsedSchedule(
        _ scheduleOp: FlatScheduleOperation,
        taskID: Int,
        folderID: String,
        toolName: String,
        args: [String: Any],
        actor: AutovisorActor,
        within lifecycle: WorkFolderLifecycle,
        scheduleNext: NextHint
    ) async -> ToolExecutionResult {
        switch Self.scheduleApplication(for: scheduleOp) {
        case .refuse(let message):
            return makeErrorResult(
                toolName: toolName, args: args, code: .invalidArgs, message: message, next: scheduleNext)
        case .setInterval(let intervalMinutes):
            let result = await performAutovisorAction(
                .scheduleTask(taskID: taskID, intervalMinutes: intervalMinutes),
                as: actor,
                within: lifecycle
            )
            guard result.ok else {
                return makeErrorResult(
                    toolName: toolName, args: args, code: .commandFailed, message: result.message, next: scheduleNext)
            }
            return makeSuccessResult(
                toolName: toolName,
                args: args,
                data: ScheduleData(folder_id: folderID, status: "ok", task_id: taskID, message: result.message)
            )
        case .setRecurrence(let recurrence):
            await setTaskRecurrence(taskID: taskID, recurrence: recurrence)
            guard isCurrentFolderLifecycle(lifecycle) else { return folderChangedToolError(toolName: toolName, args: args) }
            if let persisted = loadedTask(taskID)?.recurrence {
                return makeSuccessResult(
                    toolName: toolName,
                    args: args,
                    data: ScheduleData(
                        folder_id: folderID,
                        status: "ok",
                        task_id: taskID,
                        message: "Task #\(taskID) scheduled (\(persisted.rule.summary))."
                    )
                )
            }
        }
        return makeErrorResult(
            toolName: toolName,
            args: args,
            code: .commandFailed,
            message: AutovisorReply.scheduleNotStored(taskID: taskID).text,
            next: scheduleNext
        )
    }

    // MARK: - Flat Schedule Parsing

    enum FlatScheduleOperation {
        case none
        case clear
        case set(TaskRecurrence)
    }

    /// What `schedule_task` applies for a parsed schedule: an interval in minutes through the
    /// shared action (`0` clears the schedule), any other recurrence directly, or a refusal.
    nonisolated enum ScheduleApplication: Equatable {
        case setInterval(minutes: Int)
        case setRecurrence(TaskRecurrence)
        case refuse(message: String)
    }

    /// `.none` — a call that names no schedule — is refused by the argument check before the
    /// ownership check, and refused here again, so that no reordering of the two lets such a call
    /// clear the schedule in place (it did, as `case .none, .clear: intervalMinutes = 0`, until
    /// 2026-11-07). A pure function so that this second refusal, unreachable through the tool
    /// today, is tested directly.
    nonisolated static func scheduleApplication(for operation: FlatScheduleOperation) -> ScheduleApplication {
        switch operation {
        case .none:
            return .refuse(message: "No schedule specified.")
        case .clear:
            return .setInterval(minutes: 0)
        case .set(let recurrence):
            if case .interval(let seconds) = recurrence.rule {
                return .setInterval(minutes: max(1, Int(seconds / 60)))
            }
            return .setRecurrence(recurrence)
        }
    }

    nonisolated static func parseFlatSchedule(
        from args: [String: Any],
        allowsClear: Bool
    ) -> Result<FlatScheduleOperation, ExternalAutovisorError> {
        if let early = validateFlatScheduleFlags(args: args, allowsClear: allowsClear) {
            return early
        }
        if let minutes = optionalInt(args, "repeat_every_minutes") {
            return .success(.set(TaskRecurrence(rule: .interval(seconds: TimeInterval(minutes * 60)))))
        }
        if let monthlyDay = optionalInt(args, "repeat_monthly_day") {
            return parseMonthlySchedule(monthlyDay: monthlyDay, args: args)
        }
        if let dailyAt = extractString(args, "repeat_daily_at") {
            return parseDailySchedule(dailyAt: dailyAt, args: args)
        }
        if let onceAt = extractString(args, "run_once_at") {
            return parseRunOnceSchedule(onceAt: onceAt)
        }
        return .success(.none)
    }

    nonisolated private struct FlatScheduleFlags {
        let hasInterval: Bool
        let hasMonthly: Bool
        let hasDaily: Bool
        let hasOnce: Bool
        let hasWeekdays: Bool

        var hasAnyScheduleField: Bool {
            hasInterval || hasMonthly || hasDaily || hasOnce || hasWeekdays
        }

        var kindCount: Int {
            [hasInterval, hasMonthly, hasDaily, hasOnce].count(where: { $0 })
        }

        static func parse(from args: [String: Any]) -> FlatScheduleFlags {
            let hasMonthly = optionalInt(args, "repeat_monthly_day") != nil
            return FlatScheduleFlags(
                hasInterval: optionalInt(args, "repeat_every_minutes") != nil,
                hasMonthly: hasMonthly,
                hasDaily: extractString(args, "repeat_daily_at") != nil && !hasMonthly,
                hasOnce: extractString(args, "run_once_at") != nil,
                hasWeekdays: args["repeat_weekdays"] != nil && !(args["repeat_weekdays"] is NSNull)
            )
        }
    }

    nonisolated private static func validateFlatScheduleFlags(
        args: [String: Any],
        allowsClear: Bool
    ) -> Result<FlatScheduleOperation, ExternalAutovisorError>? {
        if let rawMinutes = optionalInt(args, "repeat_every_minutes"), rawMinutes < 1 {
            return .failure(.init("Schedule interval must be >= 1 minute.", code: .invalidArgs))
        }
        let flags = FlatScheduleFlags.parse(from: args)
        if allowsClear && optionalBool(args, "clear") {
            return flags.hasAnyScheduleField
                ? .failure(.init("Conflict: 'clear' cannot be combined with schedule fields.", code: .invalidArgs))
                : .success(.clear)
        }
        if let weekdaysError = validateWeekdaysCompatibility(
            hasWeekdays: flags.hasWeekdays, hasMonthly: flags.hasMonthly, args: args
        ) {
            return .failure(weekdaysError)
        }
        if flags.kindCount > 1 {
            return .failure(.init("Multiple schedule kinds specified: specify only one recurrence type (interval, daily, monthly, or once) or clear: true.", code: .invalidArgs))
        }
        return nil
    }

    nonisolated private static func validateWeekdaysCompatibility(
        hasWeekdays: Bool,
        hasMonthly: Bool,
        args: [String: Any]
    ) -> ExternalAutovisorError? {
        guard hasWeekdays else { return nil }
        if hasMonthly {
            return .init("Invalid 'repeat_weekdays': weekdays can only be specified for daily recurrence, not monthly.", code: .invalidArgs)
        }
        if extractString(args, "repeat_daily_at") == nil {
            return .init("Invalid 'repeat_weekdays': weekdays can only be specified together with 'repeat_daily_at'.", code: .invalidArgs)
        }
        return nil
    }

    nonisolated private static func parseMonthlySchedule(
        monthlyDay: Int,
        args: [String: Any]
    ) -> Result<FlatScheduleOperation, ExternalAutovisorError> {
        guard (1...31).contains(monthlyDay) else {
            return .failure(.init("Invalid 'repeat_monthly_day': must be in 1...31.", code: .invalidArgs))
        }
        let timeString = extractString(args, "repeat_daily_at") ?? "09:00"
        guard let (hour, minute) = parseHourMinute(timeString) else {
            return .failure(.init("Invalid 'repeat_daily_at': expected HH:mm in 24-hour format.", code: .invalidArgs))
        }
        return .success(.set(TaskRecurrence(rule: .monthlyAt(day: monthlyDay, hour: hour, minute: minute))))
    }

    nonisolated private static func parseDailySchedule(
        dailyAt: String,
        args: [String: Any]
    ) -> Result<FlatScheduleOperation, ExternalAutovisorError> {
        guard let (hour, minute) = parseHourMinute(dailyAt) else {
            return .failure(.init("Invalid 'repeat_daily_at': expected HH:mm in 24-hour format.", code: .invalidArgs))
        }
        let calendarWeekdays: Set<Int>
        if let rawWeekdays = args["repeat_weekdays"] {
            switch parseCalendarWeekdays(rawWeekdays) {
            case .failure(let error): return .failure(error)
            case .success(let days): calendarWeekdays = days
            }
        } else {
            calendarWeekdays = []
        }
        return .success(.set(TaskRecurrence(rule: .dailyAt(hour: hour, minute: minute, weekdays: calendarWeekdays))))
    }

    nonisolated private static func parseCalendarWeekdays(
        _ rawWeekdays: Any
    ) -> Result<Set<Int>, ExternalAutovisorError> {
        guard let array = rawWeekdays as? [Any] else {
            return .failure(.init("Invalid 'repeat_weekdays': expected an array of integers in 1...7.", code: .invalidArgs))
        }
        guard !array.isEmpty else {
            return .failure(.init("Invalid 'repeat_weekdays': weekday array must not be empty.", code: .invalidArgs))
        }
        var calendarWeekdays: Set<Int> = []
        for item in array {
            guard let isoDay = optionalInt(["v": item], "v"), (1...7).contains(isoDay) else {
                return .failure(.init("Invalid 'repeat_weekdays': weekday values must be integers in 1...7.", code: .invalidArgs))
            }
            calendarWeekdays.insert((isoDay % 7) + 1)
        }
        return .success(calendarWeekdays)
    }

    nonisolated private static func parseRunOnceSchedule(
        onceAt: String
    ) -> Result<FlatScheduleOperation, ExternalAutovisorError> {
        guard let date = parseRunOnceDate(onceAt) else {
            return .failure(.init("Invalid 'run_once_at': expected an ISO-8601 timestamp.", code: .invalidArgs))
        }
        guard date > Date() else {
            return .failure(.init("Invalid 'run_once_at': timestamp is in the past.", code: .invalidArgs))
        }
        return .success(.set(TaskRecurrence(rule: .once(date: date))))
    }

    nonisolated private static func parseRunOnceDate(_ raw: String) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = iso.date(from: trimmed) { return date }

        iso.formatOptions = [.withInternetDateTime]
        if let date = iso.date(from: trimmed) { return date }

        let localIso = ISO8601DateFormatter()
        localIso.formatOptions = [.withFullDate, .withTime, .withColonSeparatorInTime]
        localIso.timeZone = TimeZone.current
        if let date = localIso.date(from: trimmed) { return date }

        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.timeZone = TimeZone.current
        for format in ["yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd'T'HH:mm", "yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd HH:mm"] {
            df.dateFormat = format
            if let date = df.date(from: trimmed) { return date }
        }
        return nil
    }

    nonisolated private static func parseHourMinute(_ raw: String) -> (Int, Int)? {
        let parts = raw.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ":")
        guard parts.count == 2,
              let hour = Int(parts[0]),
              let minute = Int(parts[1]),
              (0...23).contains(hour),
              (0...59).contains(minute)
        else { return nil }
        return (hour, minute)
    }
}
