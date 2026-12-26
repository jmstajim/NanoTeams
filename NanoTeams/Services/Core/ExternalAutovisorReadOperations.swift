import Foundation

// MARK: - Orchestrator External Read & Detail Operations (§8.1)

extension NTMSOrchestrator {

    /// What the LOCAL team reads that the brief did not tell it. The Work Folder Context — the
    /// person's text, or an agent's they allowed — rides the system prompt of every role on a
    /// team whose template carries it, under
    /// `## Work folder`, and the built-in manager's own prompt orders it to check that the
    /// context will serve a new team BEFORE creating the task — "afterwards is too late for that
    /// task". An external agent could make no such judgement: it either repeated the project's
    /// durable facts in the brief, spending the small local window on text already in the
    /// prompt, or left them out assuming the team had them. `nil` when nobody has written one.
    ///
    /// `stale` carried a `what_the_person_must_do` beside it until 2026-11-13, sending the agent
    /// to ask the person for an update: an agent the person allows may now replace the text
    /// itself (`set_work_folder_context`), and one they do not is told so by that tool.
    nonisolated struct WorkFolderContextInfo: Codable, Sendable {
        var text: String?
        /// Names the stored text `text` shows (`ProjectSettings.contextRevision`) — what
        /// `set_work_folder_context` requires back as `expected_revision`. Published with the text
        /// and never without it: a revision read with no text is a write permit for a text nobody
        /// read, so `include_context: false` drops both.
        var revision: String?
        var updated_at: String?
        var stale: Bool?
        /// The files whose FULL text is pasted into every role's prompt, versus the ones a
        /// role only sees listed and may read for itself. The person promotes and demotes
        /// them by hand, so "the team has the same conventions I do" is an assumption the
        /// agent could not check.
        var injected_instruction_files: [String]
        var listed_instruction_files: [String]
    }
    /// The inactivity deadline. Under this driver the Autovisor's auto-off counts from the END
    /// of the agent's last call and a wait in progress holds it off
    /// (`evaluateAutovisorAutoDisable`); when it fires every write is refused until a person
    /// turns the Autovisor back on by hand. Turning it on, or handing it to the agent, starts the
    /// count afresh (`restartExternalInactivityCount`) — a base no agent reads here, since the
    /// read is itself a call and moves the base to its own end, which is why the description
    /// names only the call. The app tells the PERSON both halves; this field is how the agent
    /// learns them. `nil` when the person switched auto-off off.
    nonisolated struct AutoOffInfo: Codable, Sendable {
        var after_seconds: Int
        var at: String?
    }

    nonisolated struct ExternalOriginDTO: Codable, Hashable, Sendable {
        var kind: String
        var label: String?
    }

    nonisolated static func externalOriginDTO(
        for origin: TaskOrigin?,
        agentID: UUID
    ) -> (dto: ExternalOriginDTO, mine: Bool) {
        switch origin {
        case nil:
            return (ExternalOriginDTO(kind: "human", label: nil), false)
        case .builtInAutovisor?:
            return (ExternalOriginDTO(kind: "autovisor", label: nil), false)
        case .externalAgent(let identity)?:
            return (
                ExternalOriginDTO(
                    kind: "agent",
                    label: MCPTextSanitizer.singleLine(identity.label)
                ),
                identity.id == agentID
            )
        }
    }

    // MARK: - folder_status helpers

    /// The prompt slot the agent SHARES with the team but could not read. Sanitized like every
    /// other person-authored field that crosses this seam.
    private func workFolderContextInfo(
        snapshot snap: WorkFolderContext?,
        includeContext: Bool = true
    ) -> WorkFolderContextInfo? {
        let raw = (snap?.workFolder.settings.context ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let instructions = agentInstructions ?? .empty
        let injected = instructions.injectedFiles.map(\.relativePath)
        let listed = instructions.items.map(\.relativePath).filter { !injected.contains($0) }
        guard let stored = snap?.workFolder.settings else { return nil }
        guard includeContext || hasWorkFolderContextMetadata(
            raw: raw, injected: injected, listed: listed, updatedAt: stored.contextUpdatedAt
        ) else { return nil }
        return .init(
            text: includeContext ? MCPTextSanitizer.sanitizeDisplayedData(raw) : nil,
            revision: includeContext ? stored.contextRevision : nil,
            updated_at: stored.contextUpdatedAtStamp,
            stale: contextStaleness(updatedAt: stored.contextUpdatedAt),
            injected_instruction_files: injected.map(MCPTextSanitizer.singleLine),
            listed_instruction_files: listed.map(MCPTextSanitizer.singleLine))
    }

    private func contextStaleness(updatedAt: Date?) -> Bool? {
        guard let maxMTime = searchIndexCoordinator?.maxProjectFileMTime, let updatedAt else {
            return nil
        }
        return maxMTime > updatedAt
    }

    private func hasWorkFolderContextMetadata(
        raw: String,
        injected: [String],
        listed: [String],
        updatedAt: Date?
    ) -> Bool {
        !raw.isEmpty || !injected.isEmpty || !listed.isEmpty || updatedAt != nil
    }

    /// The deadline only when one is actually armed: auto-off on AND the Autovisor running.
    private func autoOffInfo(
        snapshot snap: WorkFolderContext?
    ) -> AutoOffInfo? {
        let activation = snap?.workFolder.settings.autovisorActivation
        guard let activation, activation.autoDisableEnabled else { return nil }
        return .init(
            after_seconds: Int(activation.autoDisableAfterSeconds),
            at: autovisorAutoDisableAt.map { JSONCoderFactory.iso8601Formatter.string(from: $0) })
    }

    // MARK: - 1. folder_status

    func handleExternalFolderStatus(
        args: [String: Any],
        agent: AgentIdentity,
        actor: AutovisorActor,
        now: Date
    ) async -> ToolExecutionResult {
        let toolName = ExternalAutovisorToolNames.folderStatus
        let includeContext = optionalBool(args, "include_context", default: true)
        let snap = (hasRealWorkFolder && !isFolderTransitionInProgress) ? snapshot : nil
        let folderID = snap?.projection.id.uuidString ?? ""
        // A folder another NanoTeams process holds still names its path: it is the fact the agent
        // checks its project against, and the refusal is about that folder.
        let path = (snap != nil || workFolderHeldByAnotherProcess != nil) ? workFolderURL?.path : nil
        let name = snap.map { MCPTextSanitizer.singleLine($0.projection.name) }
        let readiness = externalAutovisorReadiness
        let driver = (snap?.workFolder.settings.autovisorDriver ?? .builtInModel).rawValue

        let rawGoal = (snap?.workFolder.settings.autovisorGoal ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let goal = Self.sanitizedFolderGoal(rawGoal)
        let rawMemory = (snap?.workFolder.settings.autovisorMemory ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let memory = Self.sanitizedFolderMemory(rawMemory)

        let tuning = snap?.workFolder.settings.autovisorTuning ?? .default
        let runningCount = runningTopLevelTaskCount(for: actor)
        let openCount = openExternalTaskCount(for: agent.id)
        let windowCount = autovisorCreationLedger.externalWindowCount(
            for: agent.id,
            windowMinutes: tuning.externalCreationWindowMinutes,
            now: now
        )

        let approvals = ExternalAutovisorApprovals.evaluate(
            bashMode: bashPolicy.mode,
            bashAllowRules: bashPolicy.allowRules,
            computerUseMode: computerUsePolicy.mode,
            mcpServers: mcpServerManager?.grantCatalogue.servers ?? []
        )

        struct AgentInfo: Codable {
            var id: String
            var label: String
        }
        struct LLMInfo: Codable {
            var provider: String
            var model: String
            /// The status monitor's last probe; absent until it has probed once.
            var reachable: Bool?
            var checked_at: String?
        }
        struct LimitsInfo: Codable {
            var max_running: Int
            var running: Int
            var max_open: Int
            var open: Int
            var created_in_window: Int
            var window_minutes: Int
            var max_per_window: Int
        }
        struct FolderStatusData: Codable {
            var folder_id: String
            var path: String?
            var name: String?
            var readiness: ExternalAutovisorReadiness
            var driver: String
            var agent: AgentInfo
            var llm: LLMInfo
            var goal: String?
            var memory: String?
            var work_folder_context: WorkFolderContextInfo?
            var auto_off: AutoOffInfo?
            /// `nil` when the person has picked no Xcode scheme, which strips `run_xcodebuild`
            /// and `run_xcodetests` from EVERY role — so "the build passes" is an acceptance
            /// criterion no role could meet, and only `bash` (see `approvals`) can build at all.
            var xcode_scheme: String?
            var limits: LimitsInfo
            var approvals: ExternalAutovisorApprovals
            var event_cursor: String?
            var server_version: String
            var agent_text_version: String
        }

        let lifecycle = currentFolderLifecycle
        let llmStatus = await llmReachability()
        guard isCurrentFolderLifecycle(lifecycle) else {
            return Self.folderChangedReply(toolName: toolName, args: args)
        }
        let data = FolderStatusData(
            folder_id: folderID,
            path: path,
            name: name,
            readiness: readiness,
            driver: driver,
            agent: AgentInfo(
                id: agent.id.uuidString,
                label: MCPTextSanitizer.singleLine(agent.label)
            ),
            llm: LLMInfo(
                provider: globalLLMConfig.provider.rawValue,
                model: effectiveModel(of: nil),
                reachable: llmStatus.reachable,
                checked_at: llmStatus.checkedAt.map { ISO8601DateFormatter().string(from: $0) }
            ),
            goal: goal,
            memory: memory,
            work_folder_context: workFolderContextInfo(snapshot: snap, includeContext: includeContext),
            auto_off: autoOffInfo(snapshot: snap),
            xcode_scheme: snap?.workFolder.settings.selectedScheme
                .flatMap { $0.isEmpty ? nil : MCPTextSanitizer.singleLine($0) },
            limits: LimitsInfo(
                max_running: tuning.maxConcurrentManagedTasks,
                running: runningCount,
                max_open: tuning.maxOpenExternalTasks,
                open: openCount,
                created_in_window: windowCount,
                window_minutes: tuning.externalCreationWindowMinutes,
                max_per_window: tuning.maxExternalCreationsPerWindow
            ),
            approvals: approvals,
            event_cursor: autovisorEventFeed.currentCursor,
            server_version: AppVersion.current,
            agent_text_version: RuntimePromptFingerprint.externalAgent
        )
        return makeSuccessResult(toolName: toolName, args: args, data: data)
    }

    // MARK: - 2. list_teams

    nonisolated private static func sanitizedFolderGoal(_ rawGoal: String) -> String? {
        guard !rawGoal.isEmpty, !AutovisorPolicy.goalIsUnset(rawGoal) else { return nil }
        return MCPTextSanitizer.sanitizeData(rawGoal)
    }

    nonisolated private static func sanitizedFolderMemory(_ rawMemory: String) -> String? {
        let defaultMemory = AutovisorConstants.defaultMemory.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawMemory.isEmpty, rawMemory != defaultMemory else { return nil }
        return MCPTextSanitizer.sanitizeData(rawMemory)
    }

    private func validateActiveFolderOrError(
        toolName: String,
        args: [String: Any],
        within lifecycle: WorkFolderLifecycle
    ) -> Result<(folderID: String, snapshot: WorkFolderContext), ToolExecutionResult> {
        validateActiveFolderID(from: args, required: false, within: lifecycle)
            .mapError { $0.errorResult(toolName: toolName, args: args) }
    }

    func handleExternalListTeams(
        args: [String: Any],
        within lifecycle: WorkFolderLifecycle
    ) -> ToolExecutionResult {
        let toolName = ExternalAutovisorToolNames.listTeams
        let (folderID, snap): (String, WorkFolderContext)
        switch validateActiveFolderOrError(toolName: toolName, args: args, within: lifecycle) {
        case .failure(let errorResult): return errorResult
        case .success(let validated): (folderID, snap) = validated
        }

        let policy = AutovisorTeamPolicy(settings: snap.workFolder.settings)
        let selectable = policy.selectableTeams(from: snap.workFolder.teams)

        struct RoleItem: Codable {
            var id: String
            var name: String
            var kind: String
            var model: String?
            var tools: [String]
        }
        struct TeamItem: Codable {
            var id: String
            var name: String
            var description: String
            var chat_mode: Bool
            var deliverables: [String]
            var model: String
            var roles: [RoleItem]
            var supervisor_mode: String
            var acceptance_mode: String
            var delegates: Bool
            var reads_work_folder_context: Bool
        }
        struct ListTeamsData: Codable {
            var folder_id: String
            var teams: [TeamItem]
            var generation_allowed: Bool
        }

        let approvalAvailability = ToolApprovalAvailability(
            bashMode: bashPolicy.mode,
            computerUseMode: computerUsePolicy.mode,
            humanPresent: false
        )
        let mcpTools = mcpServerManager?.grantCatalogue.resolvedTools(humanPresent: false) ?? .empty
        let teamModel = effectiveModel(of: nil)

        var textChunksToScan: [String] = []
        let items: [TeamItem] = selectable.map { team in
            let cleanName = MCPTextSanitizer.singleLine(team.name)
            let cleanDescription = MCPTextSanitizer.sanitizeData(team.description)
            textChunksToScan.append(cleanName)
            if !cleanDescription.isEmpty { textChunksToScan.append(cleanDescription) }

            var hasDelegation = false
            let roles = team.nonSupervisorRoles.map { role -> RoleItem in
                if role.hasDelegationConfigured {
                    hasDelegation = true
                }
                let roleName = MCPTextSanitizer.singleLine(role.name)
                textChunksToScan.append(roleName)
                let roleModel = effectiveModel(of: role)
                let schemas = LLMExecutionService.resolveToolSchemas(
                    forDefinition: role,
                    team: team,
                    allTeams: snap.workFolder.teams,
                    selectedScheme: snap.workFolder.settings.selectedScheme,
                    isVisionConfigured: cachedVisionAvailable(for: role.llmOverride),
                    approval: approvalAvailability,
                    autovisorTeamPolicy: policy,
                    mcpTools: mcpTools
                )
                let toolNames = schemas.map(\.name)
                return RoleItem(
                    id: role.id,
                    name: roleName,
                    kind: role.completionType.rawValue,
                    model: (!roleModel.isEmpty && roleModel != teamModel) ? roleModel : nil,
                    tools: toolNames
                )
            }
            return TeamItem(
                id: team.id,
                name: cleanName,
                description: cleanDescription,
                chat_mode: team.isChatMode,
                deliverables: team.supervisorRequiredArtifacts.map(MCPTextSanitizer.singleLine),
                model: teamModel,
                roles: roles,
                supervisor_mode: team.settings.supervisorMode.rawValue,
                acceptance_mode: team.settings.defaultAcceptanceMode.rawValue,
                delegates: hasDelegation,
                reads_work_folder_context: team.readsWorkFolderContext
            )
        }

        let warnings = MCPToolResultMapper.injectionScan(in: textChunksToScan)
        return makeSuccessResult(
            toolName: toolName,
            args: args,
            data: ListTeamsData(
                folder_id: folderID,
                teams: items,
                generation_allowed: policy.allowGeneration
            ),
            meta: ToolResultMeta(warnings: warnings)
        )
    }

    // MARK: - 3. list_tasks

    func handleExternalListTasks(
        args: [String: Any],
        agent: AgentIdentity,
        now: Date,
        within lifecycle: WorkFolderLifecycle
    ) -> ToolExecutionResult {
        let toolName = ExternalAutovisorToolNames.listTasks
        let (folderID, snap): (String, WorkFolderContext)
        switch validateActiveFolderOrError(toolName: toolName, args: args, within: lifecycle) {
        case .failure(let errorResult): return errorResult
        case .success(let validated): (folderID, snap) = validated
        }

        let managerID = snap.workFolder.state.autovisorTaskID
        let summaries = snap.tasksIndex.tasks
            .filter { $0.parentTaskID == nil && $0.id != managerID }
            .sorted { $0.updatedAt > $1.updatedAt }

        struct ExternalTaskRow: Codable {
            var id: Int
            var title: String
            var status: String
            var chat_mode: Bool
            var updated_seconds_ago: Int
            var waiting_for_supervisor: Bool?
            var pending_question_count: Int?
            var roles_awaiting_acceptance: Bool?
            var origin: ExternalOriginDTO
            var mine: Bool
            /// The `request_key` the task was created with — what a retried create is matched on.
            /// The owner's own string: absent on another's task.
            var request_key: String?
            /// Present only while a schedule is armed. A rule that resolves to no future
            /// occurrence disables itself (`TaskRecurrence.reschedule`), so its absence here is
            /// the only report that a schedule the agent set has stopped.
            var next_run_at: String?
        }
        struct ListTasksData: Codable {
            var folder_id: String
            var tasks: [ExternalTaskRow]
        }

        var textChunks: [String] = []
        let rows = summaries.map { summary -> ExternalTaskRow in
            let task = statusBearingTask(for: summary)
            let resolvedOrigin = task?.origin ?? summary.origin
            let (originDTO, mine) = Self.externalOriginDTO(for: resolvedOrigin, agentID: agent.id)
            let cleanTitle = MCPTextSanitizer.singleLine(summary.title)
            textChunks.append(cleanTitle)
            let rowStatus = externalTaskStatus(for: summary, task: task).rawValue
            return ExternalTaskRow(
                id: summary.id,
                title: cleanTitle,
                status: rowStatus,
                chat_mode: summary.isChatMode,
                updated_seconds_ago: max(0, Int(now.timeIntervalSince(summary.updatedAt))),
                waiting_for_supervisor: summary.isWaitingForSupervisor ? true : nil,
                pending_question_count: summary.pendingSupervisorQuestionCount.flatMap { $0 > 0 ? $0 : nil },
                roles_awaiting_acceptance: summary.hasRoleAtAcceptanceGate ? true : nil,
                origin: originDTO,
                mine: mine,
                request_key: mine ? summary.requestKey : nil,
                next_run_at: summary.nextRecurrenceFireAt
                    .map { JSONCoderFactory.iso8601Formatter.string(from: $0) }
            )
        }
        let warnings = MCPToolResultMapper.injectionScan(in: textChunks)
        return makeSuccessResult(
            toolName: toolName,
            args: args,
            data: ListTasksData(folder_id: folderID, tasks: rows),
            meta: ToolResultMeta(warnings: warnings)
        )
    }

    private func validateExternalFolderAndTaskID(
        toolName: String,
        args: [String: Any],
        within lifecycle: WorkFolderLifecycle
    ) -> Result<(folderID: String, taskID: Int, snapshot: WorkFolderContext), ToolExecutionResult> {
        switch validateActiveFolderID(from: args, required: true, within: lifecycle) {
        case .failure(let refusal):
            return .failure(refusal.errorResult(toolName: toolName, args: args))
        case .success(let validated):
            guard let taskID = try? requiredInt(args, "task_id") else {
                return .failure(makeErrorResult(
                    toolName: toolName,
                    args: args,
                    code: .invalidArgs,
                    message: "Missing required parameter: task_id",
                    next: ExternalNextCall.taskIDs.hint()
                ))
            }
            return .success((validated.folderID, taskID, validated.snapshot))
        }
    }

    private func validateAndLoadOwnedExternalTask(
        toolName: String,
        args: [String: Any],
        agent: AgentIdentity,
        within lifecycle: WorkFolderLifecycle
    ) async -> Result<(folderID: String, taskID: Int, task: NTMSTask), ToolExecutionResult> {
        let folderID: String
        let taskID: Int
        switch validateExternalFolderAndTaskID(toolName: toolName, args: args, within: lifecycle) {
        case .failure(let errorResult):
            return .failure(errorResult)
        case .success(let validated):
            folderID = validated.folderID
            taskID = validated.taskID
        }
        switch await loadAndVerifyOwnedTask(
            taskID: taskID,
            folderID: folderID,
            agent: agent,
            within: lifecycle
        ) {
        case .failure(let error):
            return .failure(error.errorResult(toolName: toolName, args: args))
        case .success(let loaded):
            return .success((folderID, taskID, loaded))
        }
    }

    /// The task a status of `summary` is read from: the loaded one, or — for the one row whose
    /// index fields cannot tell its status — the task hydrated from disk. A row paused with a role
    /// at its acceptance gate is a gate when nobody paused it and a pause when someone did, and
    /// only the task's run says which (`autovisorPauseReason`). Every other row reads right from
    /// the index, so nothing else is loaded. One rule for `list_tasks` and the `wait_for_events`
    /// heartbeat: until 2026-11-12 (F6 C4) the heartbeat did not hydrate, and a gate the person
    /// paused read `acceptance_gate` there and `paused` in `list_tasks`. The read is quiet: a
    /// task.json that cannot be read leaves the row `paused` and surfaces no error (review R2).
    func statusBearingTask(for summary: TaskSummary) -> NTMSTask? {
        if let loaded = loadedTask(summary.id) { return loaded }
        guard summary.status == .paused && summary.hasRoleAtAcceptanceGate else { return nil }
        _ = ensureTaskLoadedSync(summary.id, reportsLoadFailure: false)
        return loadedTask(summary.id)
    }

    /// The status the external agent reads: the event names (`question`, `review`, `closed`,
    /// `acceptance_gate`) over the domain's derived status.
    ///
    /// `waiting` — a scheduled task that has not run yet — is this mapper's word alone, read off
    /// the index row (`hasRuns == false` beside an armed schedule) or the loaded task; the domain
    /// answers with the task's stored status there (F6 C6). A row at the gate whose task could not
    /// be read is `paused`: whose pause it is, if anyone's, only the run says, and `paused` is the
    /// status that tells the agent to touch nothing (F6 C4).
    func externalTaskStatus(for summary: TaskSummary, task: NTMSTask?) -> ExternalTaskStatus {
        let neverRan = task.map { $0.runs.isEmpty } ?? (summary.hasRuns == false)
        let scheduleArmed = task.map { $0.recurrence?.armedNextFireAt != nil } ?? (summary.nextRecurrenceFireAt != nil)
        let closed = task.map { $0.closedAt != nil } ?? (summary.status == .done)
        if neverRan && scheduleArmed && !closed {
            return .waiting
        }
        if let task {
            let derived = task.derivedStatusFromActiveRun()
            if derived == .paused && autovisorPauseReason(of: task) == nil,
               task.runs.last?.everyRoleIsCompleteOrAwaitingAcceptance == true {
                return .acceptanceGate
            }
            return ExternalTaskStatus(derived)
        }
        return ExternalTaskStatus(summary.status)
    }

    func externalTaskStatus(for task: NTMSTask) -> ExternalTaskStatus {
        externalTaskStatus(for: task.toSummary(), task: task)
    }

    // MARK: - 4. task_status

    private struct ExternalStatusStuckRow: Codable {
        var kind: String
        var detail: String?
    }
    private struct ExternalStatusApprovalRow: Codable {
        var kind: String
        var detail: String?
    }
    private struct ExternalStatusStepRow: Codable {
        var role_id: String
        var status: String
        var resumable: Bool?
        var role_kind: String?
        var phase: String?
        var model: String
        var elapsed_seconds: Int
        var idle_seconds: Int?
        var message_count: Int
        var tool_call_count: Int
        var running_tool: String?
        var delegated_task_id: Int?
        var llm_retry: String?
        var awaiting_approval: ExternalStatusApprovalRow?
        var stuck: ExternalStatusStuckRow?
    }
    private struct ExternalStatusArtifactRow: Codable {
        var name: String
        var role_id: String
        var path: String?
    }
    private struct ExternalStatusPendingQuestionRow: Codable {
        var role_id: String
        var question: String
    }
    private struct ExternalStatusRecurrenceRow: Codable {
        var rule: String
        var enabled: Bool
        var next_run_at: String?
        var last_run_at: String?
    }
    private struct ExternalStatusData: Codable {
        var folder_id: String
        var task_id: Int
        var title: String
        var status: String
        var origin: ExternalOriginDTO
        var mine: Bool
        var chat_mode: Bool
        var elapsed_seconds: Int?
        var run_timeout_seconds: Int?
        var timed_out: Bool
        var steps: [ExternalStatusStepRow]
        var artifacts: [ExternalStatusArtifactRow]
        var pending_question: String?
        var pending_questions: [ExternalStatusPendingQuestionRow]?
        var last_error: String?
        var roles_needing_acceptance: [String]?
        var run_id: Int?
        var run_count: Int
        var pause_reason: String?
        var recurrence: ExternalStatusRecurrenceRow?
        var stuck: ExternalStatusStuckRow?
        var request_key: String?
        var queued_messages: Int?
        var round_summary: RoundSummaryDTO?
    }

    func handleExternalTaskStatus(
        args: [String: Any],
        agent: AgentIdentity,
        now: Date,
        within lifecycle: WorkFolderLifecycle
    ) async -> ToolExecutionResult {
        let toolName = ExternalAutovisorToolNames.taskStatus
        let (folderID, taskID, snap): (String, Int, WorkFolderContext)
        switch validateExternalFolderAndTaskID(toolName: toolName, args: args, within: lifecycle) {
        case .failure(let errorResult): return errorResult
        case .success(let validated): (folderID, taskID, snap) = (validated.folderID, validated.taskID, validated.snapshot)
        }
        if taskID == autovisorTaskID {
            return ExternalAutovisorError.taskNotFound(taskID).errorResult(toolName: toolName, args: args)
        }
        await ensureTaskLoaded(taskID)
        guard isFolderUnchanged(folderID: folderID, within: lifecycle) else {
            return Self.folderChangedReply(toolName: toolName, args: args)
        }
        guard let task = loadedTask(taskID), task.parentTaskID == nil else {
            return ExternalAutovisorError.taskNotFound(taskID).errorResult(toolName: toolName, args: args)
        }
        return buildTaskStatusSuccessResult(
            toolName: toolName, args: args, folderID: folderID, task: task,
            agent: agent, settings: snap.workFolder.settings, now: now
        )
    }

    private func isFolderUnchanged(folderID: String, within lifecycle: WorkFolderLifecycle) -> Bool {
        hasRealWorkFolder
            && !isFolderTransitionInProgress
            && isCurrentFolderLifecycle(lifecycle)
            && snapshot?.projection.id.uuidString.caseInsensitiveCompare(folderID) == .orderedSame
    }

    private func buildTaskStatusSuccessResult(
        toolName: String,
        args: [String: Any],
        folderID: String,
        task: NTMSTask,
        agent: AgentIdentity,
        settings: ProjectSettings,
        now: Date
    ) -> ToolExecutionResult {
        let team = resolvedTeam(for: task)
        let paths = workFolderURL.map(NTMSPaths.init(workFolderRoot:))
        let (originDTO, mine) = Self.externalOriginDTO(for: task.origin, agentID: agent.id)
        var textChunksToScan: [String] = [task.title]
        let collected = collectTaskStatusRunRows(
            task: task, team: team, mine: mine, tuning: settings.autovisorTuning,
            paths: paths, now: now, textChunksToScan: &textChunksToScan
        )
        let answerableRows = collectPendingQuestionRows(for: task, textChunksToScan: &textChunksToScan)
        let cleanLastError = lastErrorMessageForTask(task.id).map(MCPTextSanitizer.sanitizeData)
        if let cleanLastError { textChunksToScan.append(cleanLastError) }
        let run = task.runs.last
        let roundSummary = buildTaskStatusRoundSummary(
            run: run, mine: mine, textChunksToScan: &textChunksToScan
        )
        let rolesNeedingAcceptance = run.flatMap { currentRun -> [String]? in
            let ids = AcceptanceService.actionableAcceptanceGates(run: currentRun)
            return ids.isEmpty ? nil : ids
        }
        let next: NextHint? = mine && task.isReadyForFinalAcceptance
            ? AutovisorStatus.closeTaskHint(taskID: task.id, reason: LLMExecutionService.reviewReadyCloseReason)
            : nil
        let queuedMessages = messageQueue.queuedMessageCount(for: task.id)
        let data = ExternalStatusData(
            folder_id: folderID,
            task_id: task.id,
            title: MCPTextSanitizer.singleLine(task.title),
            status: externalTaskStatus(for: task).rawValue,
            origin: originDTO,
            mine: mine,
            chat_mode: task.isChatMode,
            elapsed_seconds: AutovisorStatus.taskElapsedSeconds(run: run, closedAt: task.closedAt, now: now),
            run_timeout_seconds: task.runTimeoutSeconds.map { Int($0) },
            timed_out: autovisorPauseReason(of: task) == .timedOut,
            steps: collected.steps,
            artifacts: collected.artifacts,
            pending_question: answerableRows.first?.question,
            pending_questions: answerableRows.isEmpty ? nil : answerableRows,
            last_error: cleanLastError,
            roles_needing_acceptance: rolesNeedingAcceptance,
            run_id: run?.id,
            run_count: task.runs.count,
            pause_reason: autovisorPauseReason(of: task)?.rawValue,
            recurrence: task.recurrence.map(Self.makeRecurrenceRow),
            stuck: collected.taskStuck,
            request_key: mine ? task.requestKey : nil,
            queued_messages: queuedMessages > 0 ? queuedMessages : nil,
            round_summary: roundSummary
        )
        let warnings = MCPToolResultMapper.injectionScan(in: textChunksToScan)
        return makeSuccessResult(
            toolName: toolName, args: args, data: data, next: next, meta: ToolResultMeta(warnings: warnings)
        )
    }

    private func collectTaskStatusRunRows(
        task: NTMSTask,
        team: Team,
        mine: Bool,
        tuning: AutovisorTuning,
        paths: NTMSPaths?,
        now: Date,
        textChunksToScan: inout [String]
    ) -> (steps: [ExternalStatusStepRow], artifacts: [ExternalStatusArtifactRow], taskStuck: ExternalStatusStuckRow?) {
        guard let run = task.runs.last else { return ([], [], nil) }
        let pausedByThePerson = isPausedInTheApp(task)
        let roleKindByID = Dictionary(
            team.roles.map { ($0.id, $0.completionType.rawValue) },
            uniquingKeysWith: { first, _ in first }
        )
        var steps: [ExternalStatusStepRow] = []
        var artifacts: [ExternalStatusArtifactRow] = []
        var taskStuck: ExternalStatusStuckRow?
        for step in run.steps {
            let row = buildTaskStatusStepRow(
                step: step, run: run, task: task, team: team, mine: mine,
                pausedByThePerson: pausedByThePerson, roleKindByID: roleKindByID,
                tuning: tuning, now: now, textChunksToScan: &textChunksToScan
            )
            if taskStuck == nil, let stuckRow = row.stuck { taskStuck = stuckRow }
            steps.append(row)
            artifacts.append(contentsOf: buildTaskStatusArtifactRows(
                for: step, paths: paths, textChunksToScan: &textChunksToScan
            ))
        }
        return (steps, artifacts, taskStuck)
    }

    private func buildTaskStatusStepRow(
        step: StepExecution,
        run: Run,
        task: NTMSTask,
        team: Team,
        mine: Bool,
        pausedByThePerson: Bool,
        roleKindByID: [String: String],
        tuning: AutovisorTuning,
        now: Date,
        textChunksToScan: inout [String]
    ) -> ExternalStatusStepRow {
        let live = streamLastActivityAt(stepID: step.id, taskID: task.id)
        let verdict = AutovisorStuckEvaluator.evaluate(
            step: step, now: now, lastStreamActivityAt: live,
            liveStreamText: streamLiveText(stepID: step.id, taskID: task.id),
            processingStatus: streamProcessingStatus(stepID: step.id, taskID: task.id),
            hangSeconds: tuning.stuckHangSeconds,
            prefillHangSeconds: tuning.stuckPrefillHangSeconds,
            loopRecencySeconds: tuning.stuckLoopRecencySeconds
        )
        let role = team.findRole(byIdentifier: step.effectiveRoleID)
        let awaiting = awaitingApproval(taskID: task.id, stepID: step.id)
        if let awaiting, mine { textChunksToScan.append(awaiting.detail) }
        let retry = Self.llmRetryNotice(of: step)
        if let retry { textChunksToScan.append(retry) }
        let isResumable = AutovisorStatus.isResumable(
            step: step, roleStatus: run.roleStatuses[step.effectiveRoleID],
            taskIsClosed: task.closedAt != nil, pausedByThePerson: pausedByThePerson
        )
        let runningTool = (step.status == .running && AutovisorStatus.hasToolInFlight(step: step))
            ? step.toolCalls.last?.name : nil
        return ExternalStatusStepRow(
            role_id: step.effectiveRoleID,
            status: step.status.externalName,
            resumable: isResumable ? true : nil,
            role_kind: roleKindByID[step.effectiveRoleID],
            phase: Self.planningPhase(of: step, role: role),
            model: effectiveModel(of: role),
            elapsed_seconds: AutovisorStatus.roleElapsedSeconds(step: step, now: now),
            idle_seconds: step.status == .running
                ? AutovisorStatus.idleSeconds(step: step, now: now, lastStreamActivityAt: live) : nil,
            message_count: step.messages.count,
            tool_call_count: step.toolCalls.count,
            running_tool: runningTool,
            delegated_task_id: step.activeDelegationChildID,
            llm_retry: retry,
            awaiting_approval: awaiting.map { ExternalStatusApprovalRow(kind: $0.kind, detail: mine ? $0.detail : nil) },
            stuck: verdict.wireRow.map { ExternalStatusStuckRow(kind: $0.kind, detail: $0.detail) }
        )
    }

    private func buildTaskStatusArtifactRows(
        for step: StepExecution,
        paths: NTMSPaths?,
        textChunksToScan: inout [String]
    ) -> [ExternalStatusArtifactRow] {
        step.artifacts.map { artifact in
            let cleanName = MCPTextSanitizer.singleLine(artifact.name)
            textChunksToScan.append(cleanName)
            let absolutePath: String? = artifact.relativePath.flatMap { relativePath in
                guard !relativePath.isEmpty, let paths else { return nil }
                return paths.nanoteamsDir.appendingPathComponent(relativePath, isDirectory: false)
                    .standardizedFileURL.path
            }
            return ExternalStatusArtifactRow(name: cleanName, role_id: step.effectiveRoleID, path: absolutePath)
        }
    }

    private func collectPendingQuestionRows(
        for task: NTMSTask,
        textChunksToScan: inout [String]
    ) -> [ExternalStatusPendingQuestionRow] {
        task.answerableSupervisorSteps.compactMap { step in
            guard let question = step.formattedSupervisorQuestion else { return nil }
            let cleanQuestion = MCPTextSanitizer.sanitizeData(question)
            textChunksToScan.append(cleanQuestion)
            return ExternalStatusPendingQuestionRow(role_id: step.effectiveRoleID, question: cleanQuestion)
        }
    }

    private func buildTaskStatusRoundSummary(
        run: Run?,
        mine: Bool,
        textChunksToScan: inout [String]
    ) -> RoundSummaryDTO? {
        guard let run else { return nil }
        let full = RoundSummaryDTO.build(for: run)
        let summary = mine ? full : full.redactedForForeignTask()
        if mine {
            for bashRun in summary.bash_runs {
                textChunksToScan.append(bashRun.command)
                textChunksToScan.append(bashRun.outcome)
            }
        }
        return summary
    }

    nonisolated private static func makeRecurrenceRow(_ recurrence: TaskRecurrence) -> ExternalStatusRecurrenceRow {
        ExternalStatusRecurrenceRow(
            rule: MCPTextSanitizer.singleLine(recurrence.rule.summary),
            enabled: recurrence.isEnabled,
            next_run_at: recurrence.armedNextFireAt.map { JSONCoderFactory.iso8601Formatter.string(from: $0) },
            last_run_at: recurrence.lastFiredAt.map { JSONCoderFactory.iso8601Formatter.string(from: $0) }
        )
    }

    // MARK: - 5. wait_for_events

    /// The word an event's `by` names its actor with: `agent` for an external agent, `person` for
    /// the person — and for the built-in Autovisor, which acts in the app on the person's behalf.
    nonisolated static func wireActor(_ actor: ControlActor) -> String {
        switch actor {
        case .externalAgent: "agent"
        case .person, .builtInAutovisor: "person"
        }
    }

    private struct WaitEventDTO: Codable {
        var seq: Int?
        var task_id: Int
        var kind: String
        var title: String
        var role_id: String?
        var question: String?
        var pause_reason: String?
        var by: String?
        var error_message: String?
        var round_summary: RoundSummaryDTO?
    }
    private struct WaitResponseData: Codable {
        var folder_id: String
        var events: [WaitEventDTO]
        var cursor: String?
        var waited_seconds: Int
        var timed_out: Bool
        var cursor_reset_reason: String?
        var stop_reason: String?
        var tasks: [TaskHeartbeatSummary]?
    }

    func handleExternalWaitForEvents(
        args: [String: Any],
        agent: AgentIdentity,
        sessionID: String?
    ) async -> ToolExecutionResult {
        let toolName = ExternalAutovisorToolNames.waitForEvents
        let after = extractString(args, "after")?.trimmingCharacters(in: .whitespacesAndNewlines)
        let taskIDs: Set<Int>?
        switch parseWaitTaskIDs(toolName: toolName, args: args) {
        case .failure(let errorResult): return errorResult
        case .success(let parsed): taskIDs = parsed
        }
        let timeoutSeconds: TimeInterval
        switch parseWaitTimeoutSeconds(toolName: toolName, args: args) {
        case .failure(let errorResult): return errorResult
        case .success(let parsed): timeoutSeconds = parsed
        }
        let waitResult: AutovisorWaitResult
        if let stop = AutovisorWaitStopReason.immediate(for: externalAutovisorReadiness.state) {
            waitResult = .stopped(stop, keeping: after, waitedSeconds: 0)
        } else {
            waitResult = await autovisorEventFeed.waitForEvents(
                agentID: agent.id, sessionID: sessionID, after: after,
                taskIDs: taskIDs, timeoutSeconds: timeoutSeconds
            )
        }
        var textChunksToScan: [String] = []
        let eventDTOs = waitResult.events.map { Self.makeWaitEventDTO($0, textChunksToScan: &textChunksToScan) }
        let folderID = (hasRealWorkFolder && !isFolderTransitionInProgress)
            ? (snapshot?.projection.id.uuidString ?? "") : ""
        let heartbeatTasks = buildTimeoutHeartbeatTasks(
            waitResult: waitResult, hasEvents: !eventDTOs.isEmpty, agent: agent,
            taskIDs: taskIDs, textChunksToScan: &textChunksToScan
        )
        let warnings = MCPToolResultMapper.injectionScan(in: textChunksToScan)
        return makeSuccessResult(
            toolName: toolName, args: args,
            data: WaitResponseData(
                folder_id: folderID, events: eventDTOs, cursor: waitResult.cursor,
                waited_seconds: max(0, Int(waitResult.waitedSeconds.rounded())),
                timed_out: waitResult.timedOut,
                cursor_reset_reason: waitResult.cursorResetReason?.rawValue,
                stop_reason: waitResult.stopReason?.rawValue,
                tasks: heartbeatTasks
            ),
            meta: ToolResultMeta(warnings: warnings)
        )
    }

    private func parseWaitTaskIDs(toolName: String, args: [String: Any]) -> Result<Set<Int>?, ToolExecutionResult> {
        guard let rawTaskIDs = args["task_ids"] else { return .success(nil) }
        guard let array = rawTaskIDs as? [Any] else {
            return .failure(makeErrorResult(
                toolName: toolName, args: args, code: .invalidArgs,
                message: "Invalid parameter 'task_ids': expected an array of integers.",
                next: ExternalNextCall.fixArgument.hint(after: toolName, call: args, correcting: ["task_ids"])
            ))
        }
        var parsed: Set<Int> = []
        for item in array {
            guard let id = optionalInt(["v": item], "v"), id >= 0 else {
                return .failure(makeErrorResult(
                    toolName: toolName, args: args, code: .invalidArgs,
                    message: "Invalid parameter 'task_ids': task IDs must be non-negative integers.",
                    next: ExternalNextCall.taskIDs.hint()
                ))
            }
            parsed.insert(id)
        }
        return .success(parsed)
    }

    private func parseWaitTimeoutSeconds(toolName: String, args: [String: Any]) -> Result<TimeInterval, ToolExecutionResult> {
        guard let rawTimeout = args["timeout_seconds"] else {
            return .success(TimeInterval(HostedMCPConstants.defaultWaitSeconds))
        }
        guard let seconds = optionalInt(["v": rawTimeout], "v"),
              (0...HostedMCPConstants.maxWaitSeconds).contains(seconds) else {
            return .failure(makeErrorResult(
                toolName: toolName, args: args, code: .invalidArgs,
                message: "Invalid parameter 'timeout_seconds': must be an integer between 0 and \(HostedMCPConstants.maxWaitSeconds).",
                next: ExternalNextCall.waitTimeout.hint(call: args)
            ))
        }
        return .success(TimeInterval(seconds))
    }

    nonisolated private static func makeWaitEventDTO(
        _ event: AutovisorEvent,
        textChunksToScan: inout [String]
    ) -> WaitEventDTO {
        let cleanTitle = MCPTextSanitizer.singleLine(event.title)
        let cleanQuestion = event.question.map(MCPTextSanitizer.sanitizeData)
        let cleanError = event.errorMessage.map(MCPTextSanitizer.sanitizeData)
        textChunksToScan.append(cleanTitle)
        if let cleanQuestion { textChunksToScan.append(cleanQuestion) }
        if let cleanError { textChunksToScan.append(cleanError) }
        if let summary = event.roundSummary {
            for bashRun in summary.bash_runs {
                textChunksToScan.append(bashRun.command)
                textChunksToScan.append(bashRun.outcome)
            }
        }
        return WaitEventDTO(
            seq: event.seq, task_id: event.taskID, kind: event.kind.rawValue,
            title: cleanTitle, role_id: event.roleID, question: cleanQuestion,
            pause_reason: event.pauseReason?.rawValue, by: event.by.map(Self.wireActor),
            error_message: cleanError, round_summary: event.roundSummary
        )
    }

    private func buildTimeoutHeartbeatTasks(
        waitResult: AutovisorWaitResult,
        hasEvents: Bool,
        agent: AgentIdentity,
        taskIDs: Set<Int>?,
        textChunksToScan: inout [String]
    ) -> [TaskHeartbeatSummary]? {
        guard waitResult.timedOut, !hasEvents else { return nil }
        let heartbeatTasks = buildHeartbeatTasks(agent: agent, taskIDs: taskIDs)
        for task in heartbeatTasks {
            if let detail = task.awaiting_approval?.detail {
                textChunksToScan.append(detail)
            }
        }
        return heartbeatTasks
    }

    private func buildHeartbeatTasks(
        agent: AgentIdentity,
        taskIDs: Set<Int>?,
        now: Date = MonotonicClock.shared.now()
    ) -> [TaskHeartbeatSummary] {
        guard let summaries = snapshot?.tasksIndex.tasks else { return [] }
        let managerID = autovisorTaskID
        return summaries.compactMap { summary in
            makeHeartbeatTaskSummary(
                summary: summary, managerID: managerID, agent: agent, taskIDs: taskIDs, now: now
            )
        }
    }

    private func makeHeartbeatTaskSummary(
        summary: TaskSummary,
        managerID: Int?,
        agent: AgentIdentity,
        taskIDs: Set<Int>?,
        now: Date
    ) -> TaskHeartbeatSummary? {
        guard summary.parentTaskID == nil, summary.id != managerID else { return nil }
        if let taskIDs, !taskIDs.contains(summary.id) { return nil }
        guard Self.externalOriginDTO(for: summary.origin, agentID: agent.id).mine else { return nil }
        let task = statusBearingTask(for: summary)
        if taskIDs == nil && ((task?.closedAt != nil) || summary.status == .done) { return nil }
        let run = task?.runs.last
        let metrics = collectHeartbeatRunMetrics(run: run, taskID: summary.id)
        let role = metrics.runningStep.flatMap { step in
            task.map { resolvedTeam(for: $0) }?.findRole(byIdentifier: step.effectiveRoleID)
        }
        let phase = metrics.runningStep.flatMap { Self.planningPhase(of: $0, role: role) }
        let elapsedSeconds = task.map { AutovisorStatus.taskElapsedSeconds(run: run, closedAt: $0.closedAt, now: now) ?? 0 }
        let latestActivity = metrics.latestActivity ?? task?.updatedAt ?? summary.updatedAt
        return TaskHeartbeatSummary(
            task_id: summary.id,
            status: externalTaskStatus(for: summary, task: task).rawValue,
            phase: phase,
            elapsed_seconds: elapsedSeconds,
            tool_call_count: task != nil ? metrics.toolCallCount : nil,
            last_activity_at: JSONCoderFactory.iso8601Formatter.string(from: latestActivity),
            awaiting_approval: metrics.awaitingApprovalDTO
        )
    }

    private func collectHeartbeatRunMetrics(
        run: Run?,
        taskID: Int
    ) -> (runningStep: StepExecution?, toolCallCount: Int, latestActivity: Date?, awaitingApprovalDTO: HeartbeatApprovalDTO?) {
        guard let steps = run?.steps else { return (nil, 0, nil, nil) }
        var runningStep: StepExecution?
        var toolCallCount = 0
        var latestActivity: Date?
        var awaitingApprovalDTO: HeartbeatApprovalDTO?
        for step in steps {
            toolCallCount += step.toolCalls.count
            if runningStep == nil && step.status == .running { runningStep = step }
            let live = streamLastActivityAt(stepID: step.id, taskID: taskID)
            let activity = AutovisorStatus.lastActivity(step: step, lastStreamActivityAt: live)
            if latestActivity.map({ activity > $0 }) ?? true { latestActivity = activity }
            if awaitingApprovalDTO == nil, let awaiting = awaitingApproval(taskID: taskID, stepID: step.id) {
                awaitingApprovalDTO = HeartbeatApprovalDTO(kind: awaiting.kind, detail: awaiting.detail)
            }
        }
        return (runningStep, toolCallCount, latestActivity, awaitingApprovalDTO)
    }

    // MARK: - 6. task_result

    private struct ResultIndexRow: Codable {
        var name: String
        var role_id: String
        var path: String
        var bytes: Int
    }
    private struct ResultDeliverableRow: Codable {
        var name: String
        var role_id: String
        var path: String
        var bytes: Int
        var content: String
    }
    private struct ResultChangedFileRow: Codable {
        var path: String
        var tool: String
        var count: Int
    }
    private struct ResultRecentMessageRow: Codable {
        var at: String
        var from: String
        var kind: String
        var text: String
    }
    private struct PendingArtifactRead: Sendable {
        var rawName: String
        var cleanName: String
        var roleID: String
        var relativePath: String?
        var isDeliverable: Bool
    }
    private struct ResolvedArtifactRead: Sendable {
        var rawName: String
        var cleanName: String
        var roleID: String
        var resolvedPath: String
        var byteCount: Int
        var textContent: String?
        var isDeliverable: Bool
    }

    private func withOwnedExternalTaskAndRoot(
        toolName: String,
        args: [String: Any],
        agent: AgentIdentity,
        within lifecycle: WorkFolderLifecycle,
        body: (String, Int, NTMSTask, URL) async -> ToolExecutionResult
    ) async -> ToolExecutionResult {
        switch await validateAndLoadOwnedExternalTask(toolName: toolName, args: args, agent: agent, within: lifecycle) {
        case .failure(let errorResult):
            return errorResult
        case .success(let validated):
            guard let rootURL = workFolderURL else {
                return Self.folderChangedReply(toolName: toolName, args: args)
            }
            return await body(validated.folderID, validated.taskID, validated.task, rootURL)
        }
    }

    func handleExternalTaskResult(
        args: [String: Any],
        agent: AgentIdentity,
        within lifecycle: WorkFolderLifecycle
    ) async -> ToolExecutionResult {
        let toolName = ExternalAutovisorToolNames.taskResult
        return await withOwnedExternalTaskAndRoot(
            toolName: toolName, args: args, agent: agent, within: lifecycle
        ) { folderID, taskID, task, rootURL in
            let requiredNames = resolvedTeam(for: task).supervisorRequiredArtifacts
            let paths = NTMSPaths(workFolderRoot: rootURL)
            let expectedTaskDir = paths.taskDir(taskID: taskID).resolvingSymlinksInPath().standardizedFileURL
            var textChunksToScan: [String] = [task.title]
            let pending = Self.collectPendingArtifactReads(
                for: task, requiredSet: Set(requiredNames), textChunksToScan: &textChunksToScan
            )
            let resolvedArtifacts = await Self.readPendingArtifacts(
                pending.reads, nanoteamsDir: paths.nanoteamsDir, expectedTaskDir: expectedTaskDir
            )
            guard isFolderUnchanged(folderID: folderID, within: lifecycle) else {
                return Self.folderChangedReply(toolName: toolName, args: args)
            }
            let rows = Self.partitionResolvedArtifactRows(resolvedArtifacts, textChunksToScan: &textChunksToScan)
            let changedFiles = Self.collectChangedFileRows(for: task)
            let recentMessages = Self.collectRecentMessageRows(for: task, textChunksToScan: &textChunksToScan)
            let missing = requiredNames.filter { !pending.producedNames.contains($0) }
            let next: NextHint? = task.isReadyForFinalAcceptance
                ? AutovisorStatus.closeTaskHint(taskID: task.id, reason: LLMExecutionService.reviewReadyCloseReason)
                : nil
            let warnings = MCPToolResultMapper.injectionScan(in: textChunksToScan)
            let envelopeJSON = Self.encodeOrderedTaskResultEnvelope(
                folderID: folderID, task: task, status: externalTaskStatus(for: task).rawValue,
                rows: rows, missing: missing, changedFiles: changedFiles,
                recentMessages: recentMessages, meta: ToolResultMeta(warnings: warnings), next: next
            )
            return ToolExecutionResult(
                toolName: toolName, argumentsJSON: encodeArgsToJSON(args),
                outputJSON: envelopeJSON, isError: false
            )
        }
    }

    nonisolated private static func collectPendingArtifactReads(
        for task: NTMSTask,
        requiredSet: Set<String>,
        textChunksToScan: inout [String]
    ) -> (reads: [PendingArtifactRead], producedNames: Set<String>) {
        var reads: [PendingArtifactRead] = []
        var producedNames: Set<String> = []
        guard let run = task.runs.last else { return ([], []) }
        for step in run.steps {
            for artifact in step.artifacts {
                let cleanName = MCPTextSanitizer.singleLine(artifact.name)
                textChunksToScan.append(cleanName)
                producedNames.insert(artifact.name)
                reads.append(PendingArtifactRead(
                    rawName: artifact.name, cleanName: cleanName, roleID: step.effectiveRoleID,
                    relativePath: artifact.relativePath,
                    isDeliverable: requiredSet.isEmpty || requiredSet.contains(artifact.name)
                ))
            }
        }
        return (reads, producedNames)
    }

    nonisolated private static func readPendingArtifacts(
        _ pendingReads: [PendingArtifactRead],
        nanoteamsDir: URL,
        expectedTaskDir: URL
    ) async -> [ResolvedArtifactRead] {
        guard !pendingReads.isEmpty else { return [] }
        return await Task.detached(priority: .userInitiated) {
            pendingReads.map { item in
                Self.readSinglePendingArtifact(item, nanoteamsDir: nanoteamsDir, expectedTaskDir: expectedTaskDir)
            }
        }.value
    }

    nonisolated private static func readSinglePendingArtifact(
        _ item: PendingArtifactRead,
        nanoteamsDir: URL,
        expectedTaskDir: URL
    ) -> ResolvedArtifactRead {
        var resolvedPath = ""
        var byteCount = 0
        var textContent: String?
        if let relativePath = item.relativePath, !relativePath.isEmpty,
           !relativePath.split(separator: "/").contains("..") {
            let resolved = nanoteamsDir.appendingPathComponent(relativePath, isDirectory: false)
                .resolvingSymlinksInPath().standardizedFileURL
            if SandboxPathResolver.isWithin(candidate: resolved, container: expectedTaskDir),
               resolved != expectedTaskDir {
                resolvedPath = resolved.path
                if let data = try? Data(contentsOf: resolved) {
                    byteCount = data.count
                    if !data.contains(0x00), let string = String(data: data, encoding: .utf8) {
                        textContent = MCPTextSanitizer.sanitizeData(string)
                    }
                }
            }
        }
        return ResolvedArtifactRead(
            rawName: item.rawName, cleanName: item.cleanName, roleID: item.roleID,
            resolvedPath: resolvedPath, byteCount: byteCount, textContent: textContent,
            isDeliverable: item.isDeliverable
        )
    }

    nonisolated private static func partitionResolvedArtifactRows(
        _ resolvedArtifacts: [ResolvedArtifactRead],
        textChunksToScan: inout [String]
    ) -> (index: [ResultIndexRow], deliverables: [ResultDeliverableRow], others: [ResultIndexRow]) {
        var indexRows: [ResultIndexRow] = []
        var deliverableRows: [ResultDeliverableRow] = []
        var otherArtifactRows: [ResultIndexRow] = []
        for item in resolvedArtifacts {
            if let textContent = item.textContent { textChunksToScan.append(textContent) }
            let indexRow = ResultIndexRow(
                name: item.cleanName, role_id: item.roleID, path: item.resolvedPath, bytes: item.byteCount
            )
            indexRows.append(indexRow)
            if item.isDeliverable {
                deliverableRows.append(ResultDeliverableRow(
                    name: item.cleanName, role_id: item.roleID, path: item.resolvedPath,
                    bytes: item.byteCount, content: item.textContent ?? ""
                ))
            } else {
                otherArtifactRows.append(indexRow)
            }
        }
        return (indexRows, deliverableRows, otherArtifactRows)
    }

    nonisolated private static func collectChangedFileRows(for task: NTMSTask) -> [ResultChangedFileRow] {
        guard let run = task.runs.last else { return [] }
        var changedCounts: [String: Int] = [:]
        var changedOrder: [(path: String, tool: String)] = []
        for step in run.steps {
            for call in step.toolCalls where call.isError != true && ToolHandlerRegistry.fileWriteTools.contains(call.name) {
                guard let raw = JSONUtilities.parseJSONDictionary(call.argumentsJSON) else { continue }
                let dict = ToolCallArguments.displayArguments(raw, toolName: call.name)
                guard let path = (dict["path"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !path.isEmpty else { continue }
                let key = "\(call.name)\u{00}\(path)"
                if changedCounts[key] == nil {
                    changedOrder.append((path: path, tool: call.name))
                    changedCounts[key] = 1
                } else {
                    changedCounts[key, default: 0] += 1
                }
            }
        }
        return changedOrder.map { entry in
            ResultChangedFileRow(
                path: entry.path, tool: entry.tool,
                count: changedCounts["\(entry.tool)\u{00}\(entry.path)"] ?? 1
            )
        }
    }

    nonisolated private static func collectRecentMessageRows(
        for task: NTMSTask,
        textChunksToScan: inout [String]
    ) -> [ResultRecentMessageRow] {
        AutovisorTaskTranscript.entries(of: task)
            .filter(\.kind.isConversational)
            .suffix(10)
            .map { entry in
                textChunksToScan.append(entry.text)
                return ResultRecentMessageRow(
                    at: JSONCoderFactory.iso8601Formatter.string(from: entry.at),
                    from: entry.from, kind: entry.kind.rawValue, text: entry.text
                )
            }
    }

    nonisolated private static func encodeOrderedTaskResultEnvelope(
        folderID: String,
        task: NTMSTask,
        status: String,
        rows: (index: [ResultIndexRow], deliverables: [ResultDeliverableRow], others: [ResultIndexRow]),
        missing: [String],
        changedFiles: [ResultChangedFileRow],
        recentMessages: [ResultRecentMessageRow],
        meta: ToolResultMeta,
        next: NextHint?
    ) -> String {
        let encoder = JSONCoderFactory.makeWireEncoder()
        func encodeFragment<Value: Encodable>(_ value: Value) -> String {
            guard let data = try? encoder.encode(value),
                  let string = String(data: data, encoding: .utf8) else { return "null" }
            return string
        }
        let orderedDataPairs: [(String, String)] = [
            ("folder_id", encodeFragment(folderID)),
            ("task_id", encodeFragment(task.id)),
            ("title", encodeFragment(MCPTextSanitizer.singleLine(task.title))),
            ("status", encodeFragment(status)),
            ("index", encodeFragment(rows.index)),
            ("deliverables", encodeFragment(rows.deliverables)),
            ("missing", encodeFragment(missing)),
            ("other_artifacts", encodeFragment(rows.others)),
            ("changed_files", encodeFragment(changedFiles)),
            ("changed_files_note", encodeFragment(Self.changedFilesBashNote)),
            ("recent_messages", encodeFragment(recentMessages)),
        ]
        let dataObjectJSON = "{" + orderedDataPairs.map { "\"\($0.0)\":\($0.1)" }.joined(separator: ",") + "}"
        return "{"
            + "\"data\":\(dataObjectJSON),"
            + "\"error\":null,"
            + "\"meta\":\(encodeFragment(meta)),"
            + "\"next\":\(encodeFragment(next)),"
            + "\"ok\":true"
            + "}"
    }

    // MARK: - 7. read_artifact

    private struct ReadArtifactData: Codable {
        var folder_id: String
        var task_id: Int
        var name: String
        var role_id: String
        var path: String
        var bytes: Int
        var content: String
    }

    func handleExternalReadArtifact(
        args: [String: Any],
        agent: AgentIdentity,
        within lifecycle: WorkFolderLifecycle
    ) async -> ToolExecutionResult {
        let toolName = ExternalAutovisorToolNames.readArtifact
        guard let artifactName = (try? requiredNonEmptyString(args, "name"))?
            .trimmingCharacters(in: .whitespacesAndNewlines), !artifactName.isEmpty else {
            return makeErrorResult(
                toolName: toolName, args: args, code: .invalidArgs,
                message: "Missing required parameter: name",
                next: ExternalNextCall.artifacts.hint(taskID: optionalInt(args, "task_id"))
            )
        }
        let targetRoleID = extractString(args, "role_id")?.trimmingCharacters(in: .whitespacesAndNewlines)
        let (folderID, taskID, task): (String, Int, NTMSTask)
        switch await validateAndLoadOwnedExternalTask(toolName: toolName, args: args, agent: agent, within: lifecycle) {
        case .failure(let errorResult): return errorResult
        case .success(let validated): (folderID, taskID, task) = validated
        }
        let (artifact, roleID): (Artifact, String)
        switch locateExternalArtifact(
            toolName: toolName, args: args, taskID: taskID, steps: task.runs.last?.steps ?? [],
            artifactName: artifactName, targetRoleID: targetRoleID
        ) {
        case .failure(let errorResult): return errorResult
        case .success(let found): (artifact, roleID) = found
        }
        let resolvedFileURL: URL
        switch resolveArtifactFileURL(toolName: toolName, args: args, taskID: taskID, artifact: artifact, artifactName: artifactName) {
        case .failure(let errorResult): return errorResult
        case .success(let url): resolvedFileURL = url
        }
        let readResult: Result<Data, Error> = await Task.detached(priority: .userInitiated) {
            Result { try Data(contentsOf: resolvedFileURL) }
        }.value
        guard isFolderUnchanged(folderID: folderID, within: lifecycle) else {
            return Self.folderChangedReply(toolName: toolName, args: args)
        }
        return formatReadArtifactResult(
            toolName: toolName, args: args, folderID: folderID, taskID: taskID,
            artifact: artifact, artifactName: artifactName, roleID: roleID,
            resolvedFileURL: resolvedFileURL, readResult: readResult
        )
    }

    private func locateExternalArtifact(
        toolName: String,
        args: [String: Any],
        taskID: Int,
        steps: [StepExecution],
        artifactName: String,
        targetRoleID: String?
    ) -> Result<(Artifact, String), ToolExecutionResult> {
        let hasRoleFilter = targetRoleID.map { !$0.isEmpty } ?? false
        if hasRoleFilter, let targetRoleID, !steps.contains(where: { $0.effectiveRoleID == targetRoleID }) {
            let roles = Self.uniqueInOrder(steps.filter { !$0.artifacts.isEmpty }.map(\.effectiveRoleID))
            return .failure(makeErrorResult(
                toolName: toolName, args: args, code: .roleNotFound,
                message: "Task #\(taskID) has no role '\(targetRoleID)' in its latest run.",
                details: ["roles_with_artifacts": roles.isEmpty ? "(none)" : roles.joined(separator: ", ")],
                next: ExternalNextCall.roles.hint(taskID: taskID)
            ))
        }
        let searched = hasRoleFilter ? steps.filter { $0.effectiveRoleID == targetRoleID } : steps
        for step in searched.reversed() {
            if let candidate = step.artifacts.reversed().first(where: { Self.artifact($0, isNamed: artifactName) }) {
                return .success((candidate, step.effectiveRoleID))
            }
        }
        let available = Self.uniqueInOrder(searched.flatMap { $0.artifacts.map { MCPTextSanitizer.singleLine($0.name) } })
        return .failure(makeErrorResult(
            toolName: toolName, args: args, code: .artifactNotFound,
            message: "Artifact '\(artifactName)' not found on task #\(taskID).",
            details: ["available": available.isEmpty ? "(none)" : available.joined(separator: ", ")],
            next: ExternalNextCall.artifacts.hint(taskID: taskID)
        ))
    }

    private func resolveArtifactFileURL(
        toolName: String,
        args: [String: Any],
        taskID: Int,
        artifact: Artifact,
        artifactName: String
    ) -> Result<URL, ToolExecutionResult> {
        guard let relativePath = artifact.relativePath?.trimmingCharacters(in: .whitespacesAndNewlines),
              !relativePath.isEmpty, !relativePath.hasPrefix("/"),
              !relativePath.hasPrefix("~"), !relativePath.split(separator: "/").contains("..") else {
            return .failure(makeErrorResult(
                toolName: toolName, args: args, code: .commandFailed,
                message: "Artifact '\(artifactName)' path is invalid or outside the task directory.",
                next: ExternalNextCall.artifacts.hint(taskID: taskID)
            ))
        }
        guard let rootURL = workFolderURL else {
            return .failure(Self.folderChangedReply(toolName: toolName, args: args))
        }
        let paths = NTMSPaths(workFolderRoot: rootURL)
        let expectedTaskDir = paths.taskDir(taskID: taskID).resolvingSymlinksInPath().standardizedFileURL
        let resolvedFileURL = paths.nanoteamsDir.appendingPathComponent(relativePath, isDirectory: false)
            .resolvingSymlinksInPath().standardizedFileURL
        guard resolvedFileURL != expectedTaskDir,
              SandboxPathResolver.isWithin(candidate: resolvedFileURL, container: expectedTaskDir) else {
            return .failure(makeErrorResult(
                toolName: toolName, args: args, code: .commandFailed,
                message: "Artifact '\(artifactName)' resolves outside task #\(taskID)'s directory.",
                next: ExternalNextCall.artifacts.hint(taskID: taskID)
            ))
        }
        return .success(resolvedFileURL)
    }

    private func formatReadArtifactResult(
        toolName: String,
        args: [String: Any],
        folderID: String,
        taskID: Int,
        artifact: Artifact,
        artifactName: String,
        roleID: String,
        resolvedFileURL: URL,
        readResult: Result<Data, Error>
    ) -> ToolExecutionResult {
        let fileData: Data
        switch readResult {
        case .failure(let error):
            return makeErrorResult(
                toolName: toolName, args: args, code: .commandFailed,
                message: "Could not read artifact '\(artifactName)' at \(resolvedFileURL.path): \(error.localizedDescription)",
                next: ExternalNextCall.deliverableLog.hint(taskID: taskID)
            )
        case .success(let data):
            fileData = data
        }
        guard artifact.mimeType != "application/octet-stream",
              !fileData.contains(0x00),
              let rawText = String(data: fileData, encoding: .utf8) else {
            return makeErrorResult(
                toolName: toolName, args: args, code: .commandFailed,
                message: "Artifact '\(artifactName)' is a binary file (\(fileData.count) bytes) at \(resolvedFileURL.path). Inspect it directly from disk.",
                next: ExternalNextCall.artifacts.hint(taskID: taskID)
            )
        }
        let cleanContent = MCPTextSanitizer.sanitizeData(rawText)
        let cleanName = MCPTextSanitizer.singleLine(artifact.name)
        let warnings = MCPToolResultMapper.injectionScan(in: [cleanName, cleanContent])
        return makeSuccessResult(
            toolName: toolName, args: args,
            data: ReadArtifactData(
                folder_id: folderID, task_id: taskID, name: cleanName, role_id: roleID,
                path: resolvedFileURL.path, bytes: fileData.count, content: cleanContent
            ),
            meta: ToolResultMeta(warnings: warnings)
        )
    }

    // MARK: - 8. task_log

    func handleExternalTaskLog(
        args: [String: Any],
        agent: AgentIdentity,
        within lifecycle: WorkFolderLifecycle
    ) async -> ToolExecutionResult {
        let toolName = ExternalAutovisorToolNames.taskLog
        let filterRoleID = extractString(args, "role_id")?.trimmingCharacters(in: .whitespacesAndNewlines)
        let page: TaskLogPage
        switch Self.taskLogPage(from: args) {
        case .failure(let refusal):
            return refusal.errorResult(toolName: toolName, args: args)
        case .success(let parsed):
            page = parsed
        }

        let folderID: String
        let taskID: Int
        let task: NTMSTask
        switch await validateAndLoadOwnedExternalTask(toolName: toolName, args: args, agent: agent, within: lifecycle) {
        case .failure(let errorResult):
            return errorResult
        case .success(let validated):
            folderID = validated.folderID
            taskID = validated.taskID
            task = validated.task
        }

        let entries = AutovisorTaskTranscript.entries(of: task, role: filterRoleID)
        let slice = page.slice(of: entries.map(\.cursor))

        struct LogMessageDTO: Codable {
            var at: String
            var from: String
            var kind: String
            var text: String
        }
        struct TaskLogData: Codable {
            var folder_id: String
            var task_id: Int
            var messages: [LogMessageDTO]
            /// Pass as `before` for the entries older than this page; absent at the start.
            var next_before: Int?
            /// Pass as `after` for the entries newer than this page — present on every page, so
            /// an agent reads on from where it stopped. Both are moments (`TaskLogPage`).
            var next_after: Int
        }

        let pageEntries = entries[slice.range]
        let warnings = MCPToolResultMapper.injectionScan(in: pageEntries.map(\.text))
        return makeSuccessResult(
            toolName: toolName,
            args: args,
            data: TaskLogData(
                folder_id: folderID,
                task_id: taskID,
                messages: pageEntries.map {
                    LogMessageDTO(
                        at: JSONCoderFactory.iso8601Formatter.string(from: $0.at),
                        from: $0.from,
                        kind: $0.kind.rawValue,
                        text: $0.text)
                },
                next_before: slice.nextBefore,
                next_after: slice.nextAfter
            ),
            meta: ToolResultMeta(warnings: warnings)
        )
    }

    // MARK: - 9. task_changes

    func handleExternalTaskChanges(
        args: [String: Any],
        agent: AgentIdentity,
        within lifecycle: WorkFolderLifecycle
    ) async -> ToolExecutionResult {
        let toolName = ExternalAutovisorToolNames.taskChanges
        return await withOwnedExternalTaskAndRoot(
            toolName: toolName, args: args, agent: agent, within: lifecycle
        ) { folderID, taskID, task, rootURL in
            let currentRun = task.runs.last
            let targetRound: Int?
            let page: Int?
            let filePath: String?
            switch parseTaskChangesArguments(toolName: toolName, args: args, taskID: taskID, currentRun: currentRun) {
            case .failure(let errorResult): return errorResult
            case .success(let parsed): (targetRound, page, filePath) = parsed
            }
            let roundIsOpen = taskChangesRoundIsOpen(task: task, round: targetRound)
            do {
                let changes = try await taskSnapshotService.diffChanges(
                    workFolder: rootURL, folderID: folderID, taskID: taskID,
                    runID: currentRun?.id, round: targetRound, roundIsOpen: roundIsOpen,
                    page: page, pageSize: 5, filePath: filePath
                )
                guard isCurrentFolderLifecycle(lifecycle) else {
                    return Self.folderChangedReply(toolName: toolName, args: args)
                }
                let presented = TaskChangesPresentation.present(changes)
                var warnings = TaskChangesWarnings.snapshotFailures(
                    currentRun?.snapshotFailures ?? [], round: changes.round, roundIsOpen: roundIsOpen
                )
                warnings.append(contentsOf: presented.warnings)
                warnings.append(contentsOf: MCPToolResultMapper.injectionScan(in: presented.scanTargets))
                return makeSuccessResult(
                    toolName: toolName, args: args, data: presented.result, meta: ToolResultMeta(warnings: warnings)
                )
            } catch {
                return mapTaskChangesError(
                    error, toolName: toolName, args: args, taskID: taskID, currentRun: currentRun, within: lifecycle
                )
            }
        }
    }

    private func parseTaskChangesArguments(
        toolName: String,
        args: [String: Any],
        taskID: Int,
        currentRun: Run?
    ) -> Result<(targetRound: Int?, page: Int?, filePath: String?), ToolExecutionResult> {
        var round: Int?
        if let roundRaw = args["round"], !(roundRaw is NSNull) {
            guard let parsedRound = optionalInt(args, "round"), parsedRound >= 1 else {
                return .failure(makeErrorResult(
                    toolName: toolName, args: args, code: .invalidArgs,
                    message: TaskChangesRefusal.invalidRoundArgument,
                    next: ExternalNextCall.currentRound.hint(taskID: taskID, call: args)
                ))
            }
            round = parsedRound
        }
        if let round, let currentRun, round > currentRun.round {
            return .failure(TaskSnapshotService.roundDoesNotExist(round: round, taskID: taskID)
                .errorResult(toolName: toolName, args: args))
        }
        var page: Int?
        if let pageRaw = args["page"], !(pageRaw is NSNull) {
            guard let parsedPage = optionalInt(args, "page"), parsedPage >= 1 else {
                return .failure(makeErrorResult(
                    toolName: toolName, args: args, code: .invalidArgs,
                    message: TaskChangesRefusal.invalidPageArgument,
                    next: ExternalNextCall.firstPage.hint(taskID: taskID, call: args)
                ))
            }
            page = parsedPage
        }
        let rawFilePath = extractString(args, "file_path")?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let rawFilePath, !rawFilePath.isEmpty, TaskChangesRefusal.refuses(filePath: rawFilePath) {
            return .failure(makeErrorResult(
                toolName: toolName, args: args, code: .invalidArgs,
                message: TaskChangesRefusal.invalidFilePath(rawFilePath),
                next: ExternalNextCall.fixArgument.hint(
                    after: toolName, taskID: taskID, call: args, correcting: ["file_path"]
                )
            ))
        }
        let normalizedPath = (rawFilePath?.isEmpty == false) ? rawFilePath : nil
        return .success((round ?? currentRun?.round, page, normalizedPath))
    }

    private func mapTaskChangesError(
        _ error: Error,
        toolName: String,
        args: [String: Any],
        taskID: Int,
        currentRun: Run?,
        within lifecycle: WorkFolderLifecycle
    ) -> ToolExecutionResult {
        guard isCurrentFolderLifecycle(lifecycle) else {
            return Self.folderChangedReply(toolName: toolName, args: args)
        }
        if let externalError = error as? ExternalAutovisorError {
            if let missingRound = externalError.missingRoundStart, currentRun != nil {
                return Self.roundStartUnavailable(
                    round: missingRound, failures: currentRun?.snapshotFailures ?? [], taskID: taskID
                ).errorResult(toolName: toolName, args: args)
            }
            return externalError.namingNext(ExternalNextCall.passLog.hint(taskID: taskID))
                .errorResult(toolName: toolName, args: args)
        }
        return makeErrorResult(
            toolName: toolName, args: args, code: .commandFailed,
            message: error.localizedDescription, next: ExternalNextCall.passLog.hint(taskID: taskID)
        )
    }

    /// The folder changed while a read ran: `FOLDER_CHANGED`, and `folder_status` next.
    nonisolated static func folderChangedReply(toolName: String, args: [String: Any]) -> ToolExecutionResult {
        makeErrorResult(
            toolName: toolName,
            args: args,
            code: .folderChanged,
            message: DeferredCallReplies.folderChanged,
            next: ExternalNextCall.folderChanged.hint()
        )
    }

    /// A round of the current run with no start snapshot: `SNAPSHOTS_UNAVAILABLE` with what the
    /// run recorded about it — `timed_out` (still running in the background), `failed` with the
    /// error — or `none_taken`, and the round in `details`, so the refusal says WHICH round.
    nonisolated static func roundStartUnavailable(
        round: Int, failures: [RunSnapshotFailure], taskID: Int
    ) -> ExternalAutovisorError {
        let record = failures.last { $0.round == round && $0.phase == .start && $0.reason != .completedLate }
        var details = ["reason": record?.reason.rawValue ?? "none_taken", "round": "\(round)"]
        if let detail = record?.detail { details["error"] = detail }
        return ExternalAutovisorError(
            TaskChangesRefusal.snapshotsUnavailable(taskID: taskID),
            code: .snapshotsUnavailable,
            details: details,
            next: ExternalNextCall.passLog.hint(taskID: taskID)
        )
    }

    /// Which entries a `task_log` call asks for: the newest `limit` (no cursor), the `limit`
    /// recorded before a moment, or the `limit` recorded after one. A cursor is a MOMENT
    /// (`AutovisorTaskTranscript.Entry.cursor`), not a position: a restart clears the restarted
    /// role's entries and a schedule fire starts a new run, and a position read past either
    /// skipped what came after it or read it twice.
    nonisolated struct TaskLogPage: Equatable {
        enum Anchor: Equatable { case newest, before(Int), after(Int) }
        let anchor: Anchor
        let limit: Int

        static let defaultLimit = 50
        static let maxLimit = 200

        /// The entries a page holds, and the cursors that read on from it either way.
        struct Slice: Equatable {
            let range: Range<Int>
            /// `before` for the entries older than the page; `nil` when there are none.
            let nextBefore: Int?
            /// `after` for the entries newer than the page.
            let nextAfter: Int
        }

        /// The page of a transcript whose entries were recorded at `moments`, oldest first.
        /// It never splits one millisecond: a cursor names a moment and could not say which of
        /// that moment's entries a page had reached, so it takes them all — the one way a page
        /// holds more than `limit`.
        func slice(of moments: [Int]) -> Slice {
            let (start, end) = computeSliceBounds(in: moments)
            let nextBefore = computeNextBefore(start: start, in: moments)
            let nextAfter = computeNextAfter(start: start, end: end, in: moments)
            return Slice(range: start..<end, nextBefore: nextBefore, nextAfter: nextAfter)
        }

        private func computeSliceBounds(in moments: [Int]) -> (start: Int, end: Int) {
            let count = moments.count
            var start: Int
            var end: Int
            switch anchor {
            case .newest:
                end = count
                start = max(0, end - limit)
            case .before(let moment):
                end = moments.firstIndex { $0 >= moment } ?? count
                start = max(0, end - limit)
            case .after(let moment):
                start = moments.firstIndex { $0 > moment } ?? count
                end = min(count, start + limit)
            }
            if case .after = anchor {
                while end < count, end > start, moments[end] == moments[end - 1] { end += 1 }
            } else {
                while start > 0, start < end, moments[start - 1] == moments[start] { start -= 1 }
            }
            return (start, end)
        }

        private func computeNextBefore(start: Int, in moments: [Int]) -> Int? {
            if start == 0 { return nil }
            if start < moments.count { return moments[start] }
            return moments[moments.count - 1] + 1
        }

        private func computeNextAfter(start: Int, end: Int, in moments: [Int]) -> Int {
            if end > start { return moments[end - 1] }
            switch anchor {
            case .newest: return 0
            case .after(let moment): return moment
            case .before(let moment): return max(0, moment - 1)
            }
        }
    }

    /// The page `args` ask for, or why they ask for none. An argument the schema bounds and the
    /// call broke is refused, not replaced: until 2026-11-09 a `limit` of 500 was read as 200, a
    /// `before` the parser could not read as no cursor at all — and the agent read the wrong page
    /// believing it had asked for it.
    nonisolated static func taskLogPage(from args: [String: Any]) -> Result<TaskLogPage, ExternalAutovisorError> {
        func fix(_ correcting: Set<String>) -> NextHint {
            ExternalNextCall.fixArgument.hint(
                after: ExternalAutovisorToolNames.taskLog, taskID: optionalInt(args, "task_id"),
                call: args, correcting: correcting)
        }
        func integer(_ key: String) -> Result<Int?, ExternalAutovisorError> {
            guard let raw = args[key], !(raw is NSNull) else { return .success(nil) }
            guard let value = optionalInt([key: raw], key) else {
                return .failure(ExternalAutovisorError(
                    "Invalid parameter '\(key)': expected an integer.", code: .invalidArgs, next: fix([key])))
            }
            return .success(value)
        }
        let before: Int?, after: Int?, limit: Int?
        switch (integer("before"), integer("after"), integer("limit")) {
        case (.failure(let refusal), _, _), (_, .failure(let refusal), _), (_, _, .failure(let refusal)):
            return .failure(refusal)
        case (.success(let parsedBefore), .success(let parsedAfter), .success(let parsedLimit)):
            (before, after, limit) = (parsedBefore, parsedAfter, parsedLimit)
        }
        if let error = validateTaskLogPageBounds(before: before, after: after, limit: limit, fix: fix) {
            return .failure(error)
        }
        return resolveTaskLogAnchor(before: before, after: after, limit: limit, fix: fix)
    }

    nonisolated private static func validateTaskLogPageBounds(
        before: Int?,
        after: Int?,
        limit: Int?,
        fix: (Set<String>) -> NextHint
    ) -> ExternalAutovisorError? {
        if let limit, !(1...TaskLogPage.maxLimit).contains(limit) {
            return ExternalAutovisorError(
                "Invalid parameter 'limit': must be an integer between 1 and \(TaskLogPage.maxLimit).",
                code: .invalidArgs, next: fix(["limit"]))
        }
        if let before, before < 1 {
            return ExternalAutovisorError(
                "Invalid parameter 'before': must be a next_before from an earlier page (1 or more).",
                code: .invalidArgs, next: fix(["before"]))
        }
        if let after, after < 0 {
            return ExternalAutovisorError(
                "Invalid parameter 'after': must be a next_after from an earlier page (0 or more).",
                code: .invalidArgs, next: fix(["after"]))
        }
        return nil
    }

    nonisolated private static func resolveTaskLogAnchor(
        before: Int?,
        after: Int?,
        limit: Int?,
        fix: (Set<String>) -> NextHint
    ) -> Result<TaskLogPage, ExternalAutovisorError> {
        switch (before, after) {
        case (.some, .some):
            return .failure(ExternalAutovisorError(
                "Pass either 'before' or 'after', not both: 'before' pages back, 'after' reads on.",
                code: .invalidArgs, next: fix(["before", "after"])))
        case (let before?, nil):
            return .success(TaskLogPage(anchor: .before(before), limit: limit ?? TaskLogPage.defaultLimit))
        case (nil, let after?):
            return .success(TaskLogPage(anchor: .after(after), limit: limit ?? TaskLogPage.defaultLimit))
        case (nil, nil):
            return .success(TaskLogPage(anchor: .newest, limit: limit ?? TaskLogPage.defaultLimit))
        }
    }

    /// Whether `candidate` is the artifact `requested` names: its name, its file's name
    /// (`artifact_<slug>.md`, what `task_result` lists under `path`), or its slug. Until
    /// 2026-11-09 only the exact name matched, and the agent that asked by the file name it had
    /// just read in `task_result` was told the artifact did not exist.
    nonisolated static func artifact(_ candidate: Artifact, isNamed requested: String) -> Bool {
        if candidate.name == requested { return true }
        if let fileName = candidate.relativePath.map({ ($0 as NSString).lastPathComponent }),
           fileName == requested {
            return true
        }
        // Two names that are all punctuation both slug to "" — that is not a match.
        let slug = Artifact.slugify(requested)
        return !slug.isEmpty && slug == Artifact.slugify(candidate.name)
    }

    /// `items` without repeats, first occurrence first.
    nonisolated static func uniqueInOrder(_ items: [String]) -> [String] {
        var seen: Set<String> = []
        return items.filter { seen.insert($0).inserted }
    }

    // MARK: - task_status per step

    /// `planning` or `implementation` for a step of a role that plans first, `nil` otherwise and
    /// before the step starts. The planning phase ends by recording its notes in the scratchpad,
    /// so a step with notes is implementing.
    nonisolated static func planningPhase(of step: StepExecution, role: TeamRoleDefinition?) -> String? {
        guard role?.usePlanningPhase == true, step.status != .pending else { return nil }
        return step.scratchpad == nil ? "planning" : "implementation"
    }

    /// The model `role` runs on, resolved as a step resolves it (`buildEffectiveConfig`): its
    /// override's model when it names one, else the folder's. `list_teams` and `task_status`
    /// both answer through it, so the two cannot name different models for one role.
    func effectiveModel(of role: TeamRoleDefinition?) -> String {
        let effective = LLMExecutionService.buildEffectiveConfig(
            globalConfig: globalLLMConfig, roleOverride: role?.llmOverride
        )
        if effective.provider.modelChosenByServer {
            if let served = llmExecutionService.notedServedModels[effective.baseURLString.normalizedBaseURL] {
                return served.resolvedModelName(for: effective.modelName)
            }
            if effective.modelName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return ""
            }
        }
        return effective.modelName
    }

    /// What the model server last failed with, while the step retries the request: its latest
    /// turn is the retry notice (`TaskMutationService.appendOrReplaceRetryNotice`, one live notice
    /// per burst) — behind the empty placeholder an attempt in flight puts after it. `nil` once
    /// the model replies, in words or with a tool call, and for a step that is not running.
    nonisolated static func llmRetryNotice(of step: StepExecution) -> String? {
        guard step.status == .running else { return nil }
        let messages = step.llmConversation
        guard let last = messages.last else { return nil }
        let candidate: LLMMessage?
        if last.isStreamingPlaceholder {
            candidate = messages.count >= 2 ? messages[messages.count - 2] : nil
        } else {
            candidate = last
        }
        guard let candidate,
              candidate.sourceContext == .serverError,
              step.toolCalls.last.map({ $0.createdAt <= candidate.createdAt }) ?? true
        else { return nil }
        return MCPTextSanitizer.sanitizeData(candidate.content)
    }

    /// The approval card a step is held on, if any: a `bash` command, a computer-use action or an
    /// MCP tool call waiting for a person's Allow or Deny. Nothing an agent can answer — the step
    /// stands still until the person does, and the agent learns why only from here.
    func awaitingApproval(taskID: Int, stepID: String) -> (kind: String, detail: String)? {
        let key = TaskStepKey(taskID: taskID, stepID: stepID)
        if let request = bashApprovalRequests[key] {
            return ("bash", MCPTextSanitizer.singleLine(request.command))
        }
        if let request = computerUseApprovalRequests[key] {
            return ("computer_use", MCPTextSanitizer.singleLine(request.actionSummary))
        }
        if let request = mcpApprovalRequests[key] {
            return ("mcp", MCPTextSanitizer.singleLine(request.toolName))
        }
        return nil
    }
}
