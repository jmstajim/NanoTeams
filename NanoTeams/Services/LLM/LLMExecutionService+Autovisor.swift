import Foundation

/// Service-layer handlers for the 10 Autovisor management tools. Invoked from
/// `appendCollaborationResult` (via `AutovisorCommandExecutor`) when a manager
/// tool's `ToolSignal` is dispatched. Reads (`list_tasks`, `task_status`) read
/// the delegate's snapshot / load a task; writes translate to an `AutovisorAction`
/// and apply it via the single `performAutovisorAction` hook. Each returns the
/// JSON envelope the LLM sees.
extension LLMExecutionService {

    // MARK: - Manager-step detection

    /// True when `stepID` belongs to the Autovisor task — detected via the
    /// step's resolved team templateID (robust against role-id resolution quirks;
    /// the manager team has exactly one executing role). Drives the memory
    /// write-through and goal/memory prompt injection.
    func isAutovisorStep(stepID: String, taskID: Int) -> Bool {
        guard let delegate, isExecutionLive(stepID: stepID, taskID: taskID),
              let task = delegate.loadedTask(taskID),
              let team = resolveTeam(task: task) else { return false }
        return team.templateID == AutovisorConstants.teamTemplateID
    }

    /// The standing-memory block injected into the manager's system prompt (via
    /// globalContext) on every run. Empty for non-manager steps. The GOAL is NOT
    /// here — it's the manager's brief (the "Supervisor Task" artifact, rendered as
    /// "## Supervisor Goal" by `PromptBuilder`), kept in lock-step with
    /// `settings.autovisorGoal`. Keeping the goal in two prompt sections would
    /// duplicate it.
    func autovisorPromptBlock() -> String {
        guard let settings = delegate?.snapshot?.workFolder.settings else { return "" }
        let memory = MCPTextSanitizer.sanitizeDisplayedData(settings.autovisorMemory)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !memory.isEmpty else { return "" }
        return "### Current memory\n" + SkillConstants.nestedBody(memory, under: 3)
    }

    // MARK: - Reads

    /// runtime-prompt
    static let autovisorUnavailableMessage = "Autovisor unavailable."

    /// runtime-prompt
    nonisolated static func taskStatusNotFoundMessage(taskID: Int) -> String {
        "Task #\(taskID) not found."
    }

    /// runtime-prompt
    static let reviewReadyCloseReason =
        "Task is in Review with no per-role gates; \(AutovisorStatus.closeAcceptsEverything) — or manage_role request_changes if the work falls short."

    /// runtime-prompt
    static func renderListTasksEnvelope(tasks: [TaskSummary], now: Date) -> String {
        struct TaskRow: Codable {
            var id: Int
            var title: String
            var status: String
            /// True when the task runs a chat-mode team (no deliverables). A chat task
            /// never reaches Review and never finishes on its own — it reads `running`
            /// until you `control_task close` it. Seeing this at triage keeps the manager
            /// from planning a `manage_role accept` that can't apply.
            var chat_mode: Bool
            /// Seconds since the task last changed — a cheap triage hint: a `running`
            /// task whose `updated_seconds_ago` is large may be hung; drill in via
            /// task_status (which has the full timing + stuck verdict).
            var updated_seconds_ago: Int
            /// Present (and `true`) only when a role on this task is still owed an answer —
            /// never `false`, so its absence cannot deny a wait the row can't prove. A task
            /// that was waiting when the app last quit reads `paused` here, so `status`
            /// alone would send you to resume it (re-asking the question) instead of
            /// answering it with answer_task_question.
            var waiting_for_supervisor: Bool?
            /// How many roles on this task are currently owed a Supervisor answer — present
            /// only when `> 0`, so parallel parks (`pending_questions` in `task_status`) are
            /// visible from the roster without inventing a `0` on non-waiting or legacy rows.
            var pending_question_count: Int?
            /// Present (and `true`) only when a role on this task finished and the pipeline
            /// is parked on your acceptance decision — never `false`, same reason as above.
            /// Such a task reads `running` here because downstream work is still to come,
            /// so `status` alone cannot tell you it is stalled: accept (or request changes
            /// on) the ids task_status reports under `roles_needing_acceptance`.
            var roles_awaiting_acceptance: Bool?
        }
        struct ListData: Codable { var tasks: [TaskRow] }

        let rows = tasks.map {
            TaskRow(
                id: $0.id, title: $0.title, status: $0.status.rawValue,
                chat_mode: $0.isChatMode,
                updated_seconds_ago: max(0, Int(now.timeIntervalSince($0.updatedAt))),
                waiting_for_supervisor: $0.isWaitingForSupervisor ? true : nil,
                pending_question_count: $0.pendingSupervisorQuestionCount.flatMap { $0 > 0 ? $0 : nil },
                roles_awaiting_acceptance: $0.hasRoleAtAcceptanceGate ? true : nil
            )
        }
        return makeSuccessEnvelope(data: ListData(tasks: rows))
    }

    func handleListTasks() async -> String {
        await handleListTasks(now: MonotonicClock.shared.now())
    }

    func handleListTasks(now: Date) async -> String {
        guard let delegate else {
            return makeErrorEnvelope(code: .commandFailed, message: Self.autovisorUnavailableMessage)
        }
        let snap = delegate.snapshot
        let managerID = snap?.workFolder.state.autovisorTaskID
        let tasks = (snap?.tasksIndex.tasks ?? [])
            .filter { $0.parentTaskID == nil && $0.id != managerID }
            .sorted { $0.updatedAt > $1.updatedAt }
        return Self.renderListTasksEnvelope(tasks: tasks, now: now)
    }

    private struct StatusStuckRow: Codable {
        var kind: String
        var detail: String?
    }

    private struct StatusStepRow: Codable {
        var role_id: String
        var status: String
        var resumable: Bool?
        var role_kind: String?
        var elapsed_seconds: Int
        var idle_seconds: Int?
        var message_count: Int
        var tool_call_count: Int
        var running_tool: String?
        var stuck: StatusStuckRow?
    }

    private struct StatusArtifactRow: Codable {
        var name: String
        var path: String?
    }

    private struct StatusPendingQuestionRow: Codable, Equatable {
        var role_id: String
        var question: String
    }

    private struct StatusEnvelopeData: Codable {
        var task_id: Int
        var title: String
        var status: String
        var chat_mode: Bool
        var elapsed_seconds: Int?
        var run_timeout_seconds: Int?
        var timed_out: Bool
        var pause_reason: String?
        var steps: [StatusStepRow]
        var artifacts: [StatusArtifactRow]
        var pending_question: String?
        var pending_questions: [StatusPendingQuestionRow]?
        var last_error: String?
        var roles_needing_acceptance: [String]?
        var stuck: StatusStuckRow?
    }

    private struct StatusRowsResult {
        var steps: [StatusStepRow] = []
        var artifacts: [StatusArtifactRow] = []
        var taskStuck: StatusStuckRow?
    }

    private static func buildStatusRows(
        task: NTMSTask,
        run: Run?,
        team: Team?,
        now: Date,
        tuning: AutovisorTuning,
        liveIterationLimitPause: Bool,
        streamLastActivityAt: (String) -> Date?,
        streamLiveText: (String) -> String?,
        streamProcessingStatus: (String) -> PromptProcessingStatus?
    ) -> StatusRowsResult {
        guard let run else { return StatusRowsResult() }
        let pausedByThePerson = AutovisorPauseReason.isThePersons(
            task: task, enginePaused: false, liveIterationLimitPause: liveIterationLimitPause)
        let roleKindByID: [String: String] = team.map { resolvedTeam in
            Dictionary(
                resolvedTeam.roles.map { ($0.id, $0.completionType.rawValue) },
                uniquingKeysWith: { first, _ in first })
        } ?? [:]
        var result = StatusRowsResult()
        for step in run.steps {
            let live = streamLastActivityAt(step.id)
            let verdict = AutovisorStuckEvaluator.evaluate(
                step: step, now: now, lastStreamActivityAt: live,
                liveStreamText: streamLiveText(step.id),
                processingStatus: streamProcessingStatus(step.id),
                hangSeconds: tuning.stuckHangSeconds,
                prefillHangSeconds: tuning.stuckPrefillHangSeconds,
                loopRecencySeconds: tuning.stuckLoopRecencySeconds
            )
            let stuckRow = verdict.wireRow.map { StatusStuckRow(kind: $0.kind, detail: $0.detail) }
            if result.taskStuck == nil, let stuckRow { result.taskStuck = stuckRow }
            result.steps.append(makeStatusStepRow(
                step: step, run: run, taskIsClosed: task.closedAt != nil,
                pausedByThePerson: pausedByThePerson, roleKindByID: roleKindByID,
                now: now, lastActivityAt: live, stuckRow: stuckRow))
            for artifact in step.artifacts {
                result.artifacts.append(StatusArtifactRow(name: artifact.name, path: artifact.llmReadablePath))
            }
        }
        return result
    }

    private static func makeStatusStepRow(
        step: StepExecution,
        run: Run,
        taskIsClosed: Bool,
        pausedByThePerson: Bool,
        roleKindByID: [String: String],
        now: Date,
        lastActivityAt: Date?,
        stuckRow: StatusStuckRow?
    ) -> StatusStepRow {
        let runningTool = (step.status == .running && AutovisorStatus.hasToolInFlight(step: step))
            ? step.toolCalls.last?.name : nil
        let isResumable = AutovisorStatus.isResumable(
            step: step,
            roleStatus: run.roleStatuses[step.effectiveRoleID],
            taskIsClosed: taskIsClosed,
            pausedByThePerson: pausedByThePerson)
        return StatusStepRow(
            role_id: step.effectiveRoleID,
            status: step.status.rawValue,
            resumable: isResumable ? true : nil,
            role_kind: roleKindByID[step.effectiveRoleID],
            elapsed_seconds: AutovisorStatus.roleElapsedSeconds(step: step, now: now),
            idle_seconds: step.status == .running
                ? AutovisorStatus.idleSeconds(step: step, now: now, lastStreamActivityAt: lastActivityAt)
                : nil,
            message_count: step.messages.count,
            tool_call_count: step.toolCalls.count,
            running_tool: runningTool,
            stuck: stuckRow
        )
    }

    /// runtime-prompt
    static func renderTaskStatusEnvelope(
        task: NTMSTask,
        team: Team?,
        now: Date,
        tuning: AutovisorTuning = .default,
        lastError: String? = nil,
        liveIterationLimitPause: Bool = false,
        streamLastActivityAt: (String) -> Date? = { _ in nil },
        streamLiveText: (String) -> String? = { _ in nil },
        streamProcessingStatus: (String) -> PromptProcessingStatus? = { _ in nil }
    ) -> String {
        let run = task.runs.last
        let rows = buildStatusRows(
            task: task, run: run, team: team, now: now, tuning: tuning,
            liveIterationLimitPause: liveIterationLimitPause,
            streamLastActivityAt: streamLastActivityAt,
            streamLiveText: streamLiveText,
            streamProcessingStatus: streamProcessingStatus)
        let answerableQuestionRows: [StatusPendingQuestionRow] = task.answerableSupervisorSteps.compactMap { step in
            guard let question = step.formattedSupervisorQuestion else { return nil }
            return StatusPendingQuestionRow(role_id: step.effectiveRoleID, question: question)
        }
        let rolesNeedingAcceptance: [String]? = run.flatMap { currentRun in
            let ids = AcceptanceService.actionableAcceptanceGates(run: currentRun)
            return ids.isEmpty ? nil : ids
        }
        let derivedStatus = task.derivedStatusFromActiveRun()
        let pauseReason = AutovisorPauseReason.resolve(
            run: run,
            taskStatus: task.status,
            isPaused: derivedStatus == .paused,
            liveIterationLimitPause: liveIterationLimitPause
        )
        let data = StatusEnvelopeData(
            task_id: task.id,
            title: task.title,
            status: derivedStatus.rawValue,
            chat_mode: task.isChatMode,
            elapsed_seconds: AutovisorStatus.taskElapsedSeconds(run: run, closedAt: task.closedAt, now: now),
            run_timeout_seconds: task.runTimeoutSeconds.map { Int($0) },
            timed_out: pauseReason == .timedOut,
            pause_reason: pauseReason?.rawValue,
            steps: rows.steps,
            artifacts: rows.artifacts,
            pending_question: answerableQuestionRows.first?.question,
            pending_questions: answerableQuestionRows.isEmpty ? nil : answerableQuestionRows,
            last_error: lastError,
            roles_needing_acceptance: rolesNeedingAcceptance,
            stuck: rows.taskStuck
        )
        let next: NextHint? = task.isReadyForFinalAcceptance
            ? AutovisorStatus.closeTaskHint(taskID: task.id, reason: Self.reviewReadyCloseReason)
            : nil
        return makeSuccessEnvelope(data: data, next: next)
    }

    func handleTaskStatus(taskID: Int) async -> String {
        await handleTaskStatus(taskID: taskID, now: MonotonicClock.shared.now())
    }

    func handleTaskStatus(taskID: Int, now: Date) async -> String {
        guard let delegate else {
            return makeErrorEnvelope(code: .commandFailed, message: Self.autovisorUnavailableMessage)
        }
        guard let task = await delegate.autovisorLoadTask(taskID) else {
            return makeErrorEnvelope(code: .commandFailed, message: Self.taskStatusNotFoundMessage(taskID: taskID))
        }
        // User-tunable stuck-detection thresholds (Settings → Autovisor → Stuck
        // detection), defaulting to the constants when no snapshot is loaded.
        let tuning = delegate.snapshot?.workFolder.settings.autovisorTuning ?? .default
        return Self.renderTaskStatusEnvelope(
            task: task,
            team: resolveTeam(task: task),
            now: now,
            tuning: tuning,
            lastError: delegate.lastErrorMessageForTask(taskID),
            liveIterationLimitPause: delegate.autovisorPauseReason(of: task) == .iterationLimit,
            streamLastActivityAt: { delegate.streamLastActivityAt(stepID: $0, taskID: task.id) },
            streamLiveText: { delegate.streamLiveText(stepID: $0, taskID: task.id) },
            streamProcessingStatus: { delegate.streamProcessingStatus(stepID: $0, taskID: task.id) }
        )
    }

    // MARK: - Writes (translate signal → AutovisorAction → single hook)

    func handleCreateManagedTask(title: String, brief: String, teamID: String?) async -> String {
        await applyAutovisorAction(.createManagedTask(title: title, brief: brief, teamID: teamID))
    }

    func handleControlTask(taskID: Int, verb: ControlVerb) async -> String {
        await applyAutovisorAction(.controlTask(taskID: taskID, verb: verb))
    }

    func handleManageRole(taskID: Int, roleID: String, verb: RoleVerb) async -> String {
        await applyAutovisorAction(.manageRole(taskID: taskID, roleID: roleID, verb: verb))
    }

    func handleAnswerTaskQuestion(taskID: Int, answer: String, roleID: String? = nil) async -> String {
        await applyAutovisorAction(.answerTaskQuestion(taskID: taskID, answer: answer, roleID: roleID))
    }

    func handleMessageTask(taskID: Int, text: String, roleID: String?) async -> String {
        await applyAutovisorAction(.messageTask(taskID: taskID, text: text, roleID: roleID))
    }

    func handleScheduleTask(taskID: Int, intervalMinutes: Int) async -> String {
        await applyAutovisorAction(.scheduleTask(taskID: taskID, intervalMinutes: intervalMinutes))
    }

    func handleSetWorkFolderContext(content: String) async -> String {
        await applyAutovisorAction(.setWorkFolderContext(content: content))
    }

    /// `wait_for_events` — the manager has nothing left to do this pass. Flip the
    /// step's `parkForEventsRequested` flag; the tool loop checks it at the top of
    /// the next iteration (no extra LLM round-trip) and parks the step at
    /// `.needsSupervisorInput` with the session preserved, so a human message
    /// continues the SAME conversation (event/recurrence wakes supersede the park
    /// with a fresh pass). Unlike the other manager tools this does NOT route
    /// through `performAutovisorAction` — it mutates execution state, not task state.
    func handleWaitForEvents(stepID: String, taskID: Int) async -> String {
        let stepKey = TaskStepKey(taskID: taskID, stepID: stepID)
        // The optional-chained flag write silently no-ops when the execution
        // state was concurrently torn down (`cancelExecutions` on pause/stop) —
        // returning the success envelope then would tell the model it parked
        // when nothing was recorded. Guard so the contract stays honest; if the
        // loop is genuinely dead the envelope never ships anyway.
        guard executionStates[stepKey] != nil else {
            return makeErrorEnvelope(code: .commandFailed, message: "Step is no longer running.")
        }
        executionStates[stepKey]?.parkForEventsRequested = true
        struct IdleData: Codable { var status: String }
        return makeSuccessEnvelope(data: IdleData(status: "idle — will resume on supervisor message or events"))
    }

    /// Parks a step whose `parkForEventsRequested` flag was consumed
    /// (`wait_for_events`): `.needsSupervisorInput` with the idle-park question.
    /// The caller has already written `step.wireTranscript`, so a human answer
    /// continues the SAME conversation via `ConversationReplay` on re-entry.
    /// `setNeedsSupervisorInput` also fires
    /// the queued-message backstop, so messages that arrived during the pass (after
    /// the last inject point) flush into the park immediately. A persist failure
    /// fails the step — and surfaces a banner FIRST, independently of
    /// `completeStepFailure`: the closure-short-circuit causes of `persisted ==
    /// false` (delegate gone, step not in the latest run) hit the same guards
    /// inside `completeStepFailure` and would otherwise no-op with zero signal.
    /// - Parameter question: defaults to the standard idle-park text. The thinking-loop
    ///   terminal passes its diagnostic instead, so a loop-terminated pass is not
    ///   mistaken for a healthy idle by `taskHasIdleParkStep`'s exact-equality match.
    func parkStepForEvents(
        stepID: String,
        taskID: Int,
        question: String = AutovisorConstants.idleParkQuestion
    ) async {
        let persisted = await setNeedsSupervisorInput(
            stepID: stepID,
            taskID: taskID,
            question: question)
        if !persisted {
            delegate?.setLastErrorMessageForUI(
                "Autovisor: failed to park for events (step \(stepID)) — failing the step.")
            await completeStepFailure(
                stepID: stepID,
                taskID: taskID,
                errorMessage: "Failed to persist idle park; step aborted.")
        }
    }

    // MARK: - Private

    func applyAutovisorAction(
        _ action: AutovisorAction,
        as actor: AutovisorActor = .builtInManager,
        within capturedLifecycle: WorkFolderLifecycle? = nil
    ) async -> String {
        guard let delegate else {
            return makeErrorEnvelope(code: .commandFailed, message: Self.autovisorUnavailableMessage)
        }
        // The manager pass's folder lifecycle: this runs synchronously from the dispatcher, past
        // its cancellation gate, so the folder described now is the folder the pass runs in. The
        // action carries it, and asks it before each write and after each of its suspensions.
        let lifecycle = capturedLifecycle ?? delegate.currentFolderLifecycle
        let result = await delegate.performAutovisorAction(action, as: actor, within: lifecycle)
        if result.ok {
            struct OKData: Codable {
                var status: String
                var message: String
                var task_id: Int?
                var timeout: AutovisorTimeoutInfo?
            }
            return makeSuccessEnvelope(
                data: OKData(
                    status: "ok",
                    message: result.message,
                    task_id: result.createdTaskID,
                    timeout: result.timeout
                ),
                next: result.next,
                meta: ToolResultMeta(warnings: result.warnings)
            )
        }
        // The `next` slot on the collaboration path: empty for every Autovisor rejection
        // until `NextHint` became a Domain type — see `Domain/NextHint.swift`.
        return makeErrorEnvelope(
            code: result.failure == .invalidArgs ? .invalidArgs : .commandFailed,
            message: result.message,
            details: result.errorDetails,
            next: result.next
        )
    }

}
