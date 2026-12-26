import Foundation

// Autovisor action hook (LLMStateDelegate): performAutovisorAction and its
// control_task / manage_role verb dispatchers + the memory/stream delegate
// hooks. Self-contained private helpers (verb appliers, team classifier).
extension NTMSOrchestrator {

    // MARK: - Action hook (LLMStateDelegate)

    /// Applies one Autovisor write-action by dispatching to the matching
    /// orchestrator operation. Enforces the built-in manager's dormancy gate and the
    /// self-guard up front. See `AutovisorAction`.
    ///
    /// `lifecycle` is the manager pass's — the folder lifecycle its step runs in, which the
    /// execution service hands over with every action. Every action asks it before it does
    /// anything, after the target's load, and after the operation it runs before it composes
    /// its reply: the operations suspend (a removal reconciles model residency, a start warms up
    /// its prompt, an answer resumes a run), task ids are per folder, and an action a folder
    /// transition overtook would otherwise act on — or report about — the next folder's task of
    /// the same number. It answers the model alone (`DeferredCallReplies.folderChanged`): the
    /// person did not ask for this action, so the session the next folder opens gets no banner.
    func performAutovisorAction(
        _ action: AutovisorAction, within lifecycle: WorkFolderLifecycle
    ) async -> AutovisorActionResult {
        await performAutovisorAction(action, as: .builtInManager, within: lifecycle)
    }

    func performAutovisorAction(
        _ action: AutovisorAction,
        as actor: AutovisorActor = .builtInManager,
        within lifecycle: WorkFolderLifecycle
    ) async -> AutovisorActionResult {
        // An external agent's refusals belong in its tool envelope, not on the person's screen —
        // the errors ITS action surfaces, not every banner raised while it runs (`SurfacedErrorScope`).
        if case .externalAgent = actor {
            return await suppressingBanners {
                await performAutovisorActionUnsuppressed(action, as: actor, within: lifecycle)
            }
        }
        return await performAutovisorActionUnsuppressed(action, as: actor, within: lifecycle)
    }

    private func performAutovisorActionUnsuppressed(
        _ action: AutovisorAction,
        as actor: AutovisorActor,
        within lifecycle: WorkFolderLifecycle
    ) async -> AutovisorActionResult {
        if let refusal = await validateAutovisorActionTarget(action, as: actor, within: lifecycle) {
            return refusal
        }
        switch action {
        case .createManagedTask(let title, let brief, let teamID):
            return await applyCreateManagedTask(title: title, brief: brief, teamID: teamID, as: actor, within: lifecycle)
        case .controlTask(let taskID, let verb):
            return await applyControlTask(taskID: taskID, verb: verb, by: actor, within: lifecycle)
        case .manageRole(let taskID, let roleID, let verb):
            return await applyManageRole(taskID: taskID, roleID: roleID, verb: verb, by: actor, within: lifecycle)
        case .answerTaskQuestion(let taskID, let answer, let roleID):
            return await applyAnswerTaskQuestion(taskID: taskID, answer: answer, roleID: roleID, as: actor, within: lifecycle)
        case .messageTask(let taskID, let text, let roleID):
            return await applyMessageTask(taskID: taskID, text: text, roleID: roleID, as: actor, within: lifecycle)
        case .scheduleTask(let taskID, let intervalMinutes):
            return await applyScheduleTask(taskID: taskID, intervalMinutes: intervalMinutes, within: lifecycle)
        case .setWorkFolderContext(let content, let expectedRevision):
            return await applySetWorkFolderContext(content: content, expectedRevision: expectedRevision, within: lifecycle)
        }
    }

    private func validateAutovisorActionTarget(
        _ action: AutovisorAction,
        as actor: AutovisorActor,
        within lifecycle: WorkFolderLifecycle
    ) async -> AutovisorActionResult? {
        guard isCurrentFolderLifecycle(lifecycle) else { return .failure(DeferredCallReplies.folderChanged) }
        if case .builtInManager = actor,
           snapshot?.workFolder.settings.autovisorDriver == .externalAgent {
            return .failure(.drivenByExternalAgent)
        }
        guard let target = action.targetTaskID else { return nil }
        if target == autovisorTaskID { return .failure(.ownTask(taskID: target)) }
        await ensureTaskLoaded(target)
        guard isCurrentFolderLifecycle(lifecycle) else { return .failure(DeferredCallReplies.folderChanged) }
        guard let targetTask = loadedTask(target) else { return .failure(.taskNotFound(taskID: target)) }
        if case .externalAgent(let identity, _) = actor {
            guard targetTask.parentTaskID == nil,
                  case .externalAgent(let owner) = targetTask.origin, owner.id == identity.id else {
                return .failure(Self.foreignTaskRefusalMessage(taskID: target))
            }
        }
        return nil
    }

    private enum AutovisorStepOutcome<Value> {
        case ready(Value)
        case reply(AutovisorActionResult)
    }

    private func applyCreateManagedTask(
        title: String,
        brief: String,
        teamID: String?,
        as actor: AutovisorActor,
        within lifecycle: WorkFolderLifecycle
    ) async -> AutovisorActionResult {
        let reservation: AutovisorCreationLedger.Reservation
        switch reserveAutovisorCreationSlot(for: actor) {
        case .reply(let errorResult): return errorResult
        case .ready(let reserved): reservation = reserved
        }
        var slotCommitted = false
        defer { if !slotCommitted { autovisorCreationLedger.rollback(reservation) } }
        let resolvedTeamID: NTMSID?
        switch await resolveActionTeamSelection(teamID: teamID, as: actor, within: lifecycle) {
        case .reply(let errorResult): return errorResult
        case .ready(let selectedID): resolvedTeamID = selectedID
        }
        let (creation, creationError) = await surfacingError {
            await createTask(
                title: title, supervisorTask: brief, preferredTeamID: resolvedTeamID,
                makeActive: false, origin: actor.taskOrigin, within: lifecycle
            )
        }
        let createdID: Int
        switch creation {
        case .created(let identifier): createdID = identifier
        case .folderChanged: return .failure(DeferredCallReplies.folderChanged)
        case .notCreated: return .failure(creationError ?? AutovisorReply.creationFailed.text)
        }
        slotCommitted = true
        commitCreation(reservation)
        autovisorSeenTaskIDs.insert(createdID)
        return await startCreatedAutovisorTask(taskID: createdID, title: title, within: lifecycle)
    }

    private func reserveAutovisorCreationSlot(
        for actor: AutovisorActor
    ) -> AutovisorStepOutcome<AutovisorCreationLedger.Reservation> {
        let tuning = snapshot?.workFolder.settings.autovisorTuning ?? .default
        let openExternalCount: Int = switch actor {
        case .builtInManager: 0
        case .externalAgent(let identity, _): openExternalTaskCount(for: identity.id)
        }
        switch autovisorCreationLedger.tryReserveSlot(
            for: actor, tuning: tuning, runningCount: runningTopLevelTaskCount(for: actor),
            openExternalCount: openExternalCount
        ) {
        case .success(let reserved): return .ready(reserved)
        case .failure(let rejection):
            switch rejection {
            case .tooManyRunning(let count, _):
                return .reply(.failure(.tooManyRunning(count: count)))
            case .reviewCreationLimitReached(let limit),
                 .tooManyOpenTasks(_, let limit),
                 .windowCreationLimitReached(let limit, _):
                return .reply(.failure(.creationLimitReached(limit: limit)))
            }
        }
    }

    private func resolveActionTeamSelection(
        teamID: String?,
        as actor: AutovisorActor,
        within lifecycle: WorkFolderLifecycle
    ) async -> AutovisorStepOutcome<NTMSID?> {
        let allTeams = snapshot?.workFolder.teams ?? []
        let activeTeam = snapshot?.workFolder.activeTeam
        let teamPolicy = snapshot.map { AutovisorTeamPolicy(settings: $0.workFolder.settings) } ?? .unrestricted
        let resolution = teamPolicy.classify(teamID: teamID, allTeams: allTeams, activeTeam: activeTeam)
        if let message = teamPolicy.failureMessage(
            for: resolution,
            allTeams: allTeams,
            omitPathIsViable: Self.isOmitTeamPathViable(activeTeam: activeTeam, teamPolicy: teamPolicy),
            surface: Self.autovisorSurface(for: actor)
        ) {
            return .reply(.failure(message))
        }
        switch resolution {
        case .generated:
            let generatedID = await ensureGeneratedTeamID()
            guard isCurrentFolderLifecycle(lifecycle) else {
                return .reply(.failure(DeferredCallReplies.folderChanged))
            }
            return .ready(generatedID)
        case .team(let id):
            return .ready(id)
        default:
            return .ready(nil)
        }
    }

    nonisolated static func isOmitTeamPathViable(
        activeTeam: Team?,
        teamPolicy: AutovisorTeamPolicy
    ) -> Bool {
        guard let activeTeam else { return false }
        return !activeTeam.isChatMode && !activeTeam.isHiddenFromPickers && !teamPolicy.blocks(id: activeTeam.id)
    }

    private nonisolated static func autovisorSurface(for actor: AutovisorActor) -> AutovisorSurface {
        switch actor {
        case .builtInManager: .inApp
        case .externalAgent: .externalMCP
        }
    }

    private func startCreatedAutovisorTask(
        taskID: Int,
        title: String,
        within lifecycle: WorkFolderLifecycle
    ) async -> AutovisorActionResult {
        await ensureTaskLoaded(taskID)
        guard isCurrentFolderLifecycle(lifecycle) else { return .failure(DeferredCallReplies.folderChanged) }
        let startError = await surfacingError { await startRun(taskID: taskID) }.error
        guard isCurrentFolderLifecycle(lifecycle) else { return .failure(DeferredCallReplies.folderChanged) }
        let started = (loadedTask(taskID)?.runs.isEmpty == false) || isGeneratingTeam(taskID: taskID)
        guard started else {
            return .success(.createdNotStarted(taskID: taskID, title: title, reason: startError), createdTaskID: taskID)
        }
        return .success(.createdAndStarted(taskID: taskID, title: title), createdTaskID: taskID)
    }

    private func applyAnswerTaskQuestion(
        taskID: Int,
        answer: String,
        roleID: String?,
        as actor: AutovisorActor,
        within lifecycle: WorkFolderLifecycle
    ) async -> AutovisorActionResult {
        let waitingSteps = loadedTask(taskID)?.answerableSupervisorSteps ?? []
        let targetStep: StepExecution
        switch resolveWaitingStep(waitingSteps, taskID: taskID, roleID: roleID, as: actor) {
        case .reply(let errorResult): return errorResult
        case .ready(let matched): targetStep = matched
        }
        let pausedInTheApp = isPausedInTheApp(taskID: taskID)
        let (answered, answerError) = await surfacingError {
            await answerSupervisorQuestion(
                stepID: targetStep.id, taskID: taskID, answer: answer, origin: .automated,
                author: actor.agentLabel, by: actor.controlActor
            )
        }
        guard isCurrentFolderLifecycle(lifecycle) else { return .failure(DeferredCallReplies.folderChanged) }
        if answered {
            return .success(pausedInTheApp ? .answeredWhilePausedInTheApp(taskID: taskID) : .answered(taskID: taskID))
        }
        return .failure(answerError ?? AutovisorReply.answerNotDelivered(taskID: taskID).text)
    }

    private func resolveWaitingStep(
        _ waitingSteps: [StepExecution],
        taskID: Int,
        roleID: String?,
        as actor: AutovisorActor
    ) -> AutovisorStepOutcome<StepExecution> {
        if let roleID, !roleID.isEmpty {
            guard let matched = waitingSteps.first(where: { $0.effectiveRoleID == roleID }) else {
                return .reply(.failure(.roleNotWaiting(
                    taskID: taskID, roleID: roleID, waitingRoleIDs: waitingSteps.map(\.effectiveRoleID)
                )))
            }
            return .ready(matched)
        }
        guard let first = waitingSteps.first else {
            if case .externalAgent = actor { return .reply(.failure(.notWaitingForInputExternal(taskID: taskID))) }
            return .reply(.failure(.notWaitingForInput(taskID: taskID)))
        }
        return .ready(first)
    }

    private func applyMessageTask(
        taskID: Int,
        text: String,
        roleID: String?,
        as actor: AutovisorActor,
        within lifecycle: WorkFolderLifecycle
    ) async -> AutovisorActionResult {
        guard let formState = messageQueue.activeFormState,
              let message = QuickCaptureFormState.QueuedChatMessage(
                  text: text, attachments: [], clippedTexts: [], targetRoleID: roleID,
                  isFromAutomatedSupervisor: true, authorLabel: actor.agentLabel, actor: actor.controlActor
              ) else {
            return .failure(.messageNotQueued(taskID: taskID))
        }
        guard let task = loadedTask(taskID) else { return .failure(.taskNotFound(taskID: taskID)) }
        if isTaskFinishedForMessaging(task, taskID: taskID) {
            return .failure(.messageDiscardedTaskFinished(taskID: taskID))
        }
        if let roleID, notifyDelegationInterrupt(parentTaskID: taskID, parentRoleID: roleID, text: message.text) {
            return .success(.messageQueued(taskID: taskID))
        }
        return await enqueueAndDeliverAutovisorMessage(
            message, task: task, taskID: taskID, formState: formState, as: actor, within: lifecycle
        )
    }

    private func isTaskFinishedForMessaging(_ task: NTMSTask, taskID: Int) -> Bool {
        let derivedStatus = task.derivedStatusFromActiveRun()
        return task.closedAt != nil
            || derivedStatus == .needsSupervisorAcceptance
            || (!task.isChatMode && (derivedStatus == .done || taskEngineStates[taskID] == .done))
    }

    private func enqueueAndDeliverAutovisorMessage(
        _ message: QuickCaptureFormState.QueuedChatMessage,
        task: NTMSTask,
        taskID: Int,
        formState: QuickCaptureFormState,
        as actor: AutovisorActor,
        within lifecycle: WorkFolderLifecycle
    ) async -> AutovisorActionResult {
        let pausedInTheApp = isPausedInTheApp(taskID: taskID)
        formState.appendQueuedMessage(message, for: taskID)
        if SupervisorMessageQueueService.hasDeliverableWaitingStep(
            taskID: taskID, store: self, queue: formState.queuedMessages(for: taskID)
        ) {
            await messageQueue.flushQueuedChatMessage(taskID: taskID, within: lifecycle, formState: formState)
            guard isCurrentFolderLifecycle(lifecycle) else { return .failure(DeferredCallReplies.folderChanged) }
            return .success(pausedInTheApp ? .messageQueuedWhilePausedInTheApp(taskID: taskID) : .messageQueued(taskID: taskID))
        }
        if pausedInTheApp { return .success(.messageQueuedWhilePausedInTheApp(taskID: taskID)) }
        return await wakeOrQueueAutovisorMessage(task: task, taskID: taskID, as: actor, within: lifecycle)
    }

    private func wakeOrQueueAutovisorMessage(
        task: NTMSTask,
        taskID: Int,
        as actor: AutovisorActor,
        within lifecycle: WorkFolderLifecycle
    ) async -> AutovisorActionResult {
        let currentEngineState = taskEngineStates[taskID]
        if currentEngineState == .running || currentEngineState == .needsAcceptance || currentEngineState == .needsSupervisorInput {
            return .success(.messageQueued(taskID: taskID))
        }
        if task.runs.isEmpty || (task.isChatMode && currentEngineState == .done) {
            await startRun(taskID: taskID)
            guard isCurrentFolderLifecycle(lifecycle) else { return .failure(DeferredCallReplies.folderChanged) }
            return .success(.messageQueued(taskID: taskID))
        }
        await resumeRun(taskID: taskID, by: actor.controlActor)
        guard isCurrentFolderLifecycle(lifecycle) else { return .failure(DeferredCallReplies.folderChanged) }
        return .success(.messageQueuedAndResumed(taskID: taskID))
    }

    private func applyScheduleTask(
        taskID: Int,
        intervalMinutes: Int,
        within lifecycle: WorkFolderLifecycle
    ) async -> AutovisorActionResult {
        if intervalMinutes <= 0 {
            await setTaskRecurrence(taskID: taskID, recurrence: nil)
            guard isCurrentFolderLifecycle(lifecycle) else { return .failure(DeferredCallReplies.folderChanged) }
            guard loadedTask(taskID)?.recurrence == nil else { return .failure(.scheduleNotCleared(taskID: taskID)) }
            return .success(.scheduleCleared(taskID: taskID))
        }
        let recurrence = TaskRecurrence(rule: .interval(seconds: TimeInterval(intervalMinutes * 60)), isEnabled: true)
        await setTaskRecurrence(taskID: taskID, recurrence: recurrence)
        guard isCurrentFolderLifecycle(lifecycle) else { return .failure(DeferredCallReplies.folderChanged) }
        guard case .interval(let persisted)? = loadedTask(taskID)?.recurrence?.rule else {
            return .failure(.scheduleNotStored(taskID: taskID))
        }
        return .success(.scheduled(taskID: taskID, minutes: Int(persisted / 60)))
    }

    private func applySetWorkFolderContext(
        content: String,
        expectedRevision: String?,
        within lifecycle: WorkFolderLifecycle
    ) async -> AutovisorActionResult {
        await reportingError(within: lifecycle, {
            await self.updateWorkFolderContext(content, expectedRevision: expectedRevision)
        }, reply: { write in
            switch write {
            case .written: .success(.workFolderContextUpdated)
            case .changedSinceRead: .failure(.workFolderContextChangedSinceRead)
            case .noFolder: .failure(DeferredCallReplies.folderChanged)
            case .failed(let reason): .failure(reason)
            }
        })
    }

    /// Write-through of the manager's standing memory (from `update_scratchpad`).
    /// Returns `false` if the underlying `settings.json` write failed, so the
    /// caller can surface a persistence failure to the manager (its memory is its
    /// only cross-run state — a silent failure means it silently forgets).
    ///
    /// Asked of the write's own scope (`surfacingError`), not of a snapshot of the `lastErrorMessage` slot:
    /// that snapshot claimed success for a genuine failure in two ways. A REPEATED
    /// identical error — the manager re-writing its memory each pass against a disk that
    /// is still full, the commonest shape here — never differs from the snapshot; and a
    /// banner consumed by a render across the `await` reads back as the `nil` it started
    /// from. Both told the manager its memory landed when it had not, which is the one
    /// thing this return value exists to prevent.
    // periphery:ignore - protocol conformance (LLMStateDelegate)
    func persistAutovisorMemory(_ text: String) async -> Bool {
        await surfacingError { await updateAutovisorMemory(text) }.error == nil
    }

    /// Loads a task (background tasks aren't always in `loadedTasks`) for `task_status`.
    // periphery:ignore - protocol conformance (LLMStateDelegate)
    func autovisorLoadTask(_ taskID: Int) async -> NTMSTask? {
        await ensureTaskLoaded(taskID)
        return loadedTask(taskID)
    }

    /// Live token-activity timestamp for a step, sourced from the streaming
    /// preview manager. Feeds the Autovisor stuck-detector's hang check.
    // periphery:ignore - protocol conformance (LLMStateDelegate)
    func streamLastActivityAt(stepID: String, taskID: Int) -> Date? {
        streamingPreviewManager.lastStreamActivity(stepID: stepID, taskID: taskID)
    }

    /// Prompt-processing progress for a step, sourced from the streaming preview manager.
    /// No `periphery:ignore`: unlike its neighbours this one has a concrete-typed production
    /// caller (`NTMSOrchestrator+AutovisorWake`), so the scan sees it without the tests.
    func streamProcessingStatus(stepID: String, taskID: Int) -> PromptProcessingStatus? {
        streamingPreviewManager.promptProcessingStatus(stepID: stepID, taskID: taskID)
    }

    /// The step's current (uncommitted) streaming thinking+content buffer, combined
    /// the same way `DelegationLoopWatcher` combines them. Feeds the stuck-detector's
    /// within-message (thinking-loop) check. Returns nil when nothing is buffered.
    func streamLiveText(stepID: String, taskID: Int) -> String? {
        let thinking = streamingPreviewManager.streamingThinking(stepID: stepID, taskID: taskID) ?? ""
        let content = streamingPreviewManager.streamingContent(stepID: stepID, taskID: taskID) ?? ""
        guard !thinking.isEmpty || !content.isEmpty else { return nil }
        return thinking + "\n" + content
    }

    // MARK: - Private

    private func applyControlTask(
        taskID: Int, verb: ControlVerb, by actor: AutovisorActor, within lifecycle: WorkFolderLifecycle
    ) async -> AutovisorActionResult {
        if verbIsBlockedByPersonPause(verb), isPausedInTheApp(taskID: taskID) {
            return .failure(.pausedByThePerson(taskID: taskID))
        }
        if let lifecycleResult = await applyControlLifecycleVerb(
            taskID: taskID, verb: verb, by: actor, within: lifecycle
        ) {
            return lifecycleResult
        }
        switch verb {
        case .delete:
            return await reportingError(.deleted(taskID: taskID), within: lifecycle) {
                await self.removeTask(taskID, within: lifecycle, by: actor.controlActor)
            }
        case .rename(let title):
            return await reportingError(.renamed(taskID: taskID, title: title), within: lifecycle) {
                await self.updateTaskTitle(id: taskID, title: title)
            }
        case .setTimeout(let seconds):
            return await applySetTimeout(taskID: taskID, seconds: seconds, within: lifecycle)
        default:
            return .failure(.couldNotStart(taskID: taskID))
        }
    }

    private func applyControlLifecycleVerb(
        taskID: Int, verb: ControlVerb, by actor: AutovisorActor, within lifecycle: WorkFolderLifecycle
    ) async -> AutovisorActionResult? {
        switch verb {
        case .start: return await applyControlStart(taskID: taskID, within: lifecycle)
        case .pause: return await applyControlPause(taskID: taskID, by: actor, within: lifecycle)
        case .resume: return await applyControlResume(taskID: taskID, by: actor, within: lifecycle)
        case .stop:
            stopEngineForTask(taskID)
            return .success(.stopped(taskID: taskID))
        case .close: return await applyControlClose(taskID: taskID, by: actor, within: lifecycle)
        default: return nil
        }
    }

    nonisolated private func verbIsBlockedByPersonPause(_ verb: ControlVerb) -> Bool {
        switch verb {
        case .start, .resume: true
        case .pause, .stop, .close, .delete, .rename, .setTimeout: false
        }
    }

    private func applyControlStart(taskID: Int, within lifecycle: WorkFolderLifecycle) async -> AutovisorActionResult {
        if managerTaskEngineActive(taskID) || isGeneratingTeam(taskID: taskID) {
            return .failure(.alreadyRunning(taskID: taskID))
        }
        let runsBefore = loadedTask(taskID)?.runs.count ?? 0
        let startError = await surfacingError { await startRun(taskID: taskID) }.error
        guard isCurrentFolderLifecycle(lifecycle) else { return .failure(DeferredCallReplies.folderChanged) }
        let started = (loadedTask(taskID)?.runs.count ?? 0) > runsBefore
            || managerTaskEngineActive(taskID) || isGeneratingTeam(taskID: taskID)
        return started ? .success(.started(taskID: taskID))
            : .failure(startError ?? AutovisorReply.couldNotStart(taskID: taskID).text)
    }

    private func applyControlPause(
        taskID: Int, by actor: AutovisorActor, within lifecycle: WorkFolderLifecycle
    ) async -> AutovisorActionResult {
        if loadedTask(taskID)?.closedAt == nil,
           loadedTask(taskID)?.derivedStatusFromActiveRun() == .paused,
           taskEngines[taskID] == nil,
           !isGeneratingTeam(taskID: taskID),
           !interruptsAResume(taskID: taskID) {
            return .failure(.couldNotPause(
                taskID: taskID, reason: AutovisorReply.PauseFailureReason.alreadyPaused.rawValue
            ))
        }
        let (paused, pauseError) = await surfacingError { await pauseRun(taskID: taskID, by: actor.controlActor) }
        guard isCurrentFolderLifecycle(lifecycle) else { return .failure(DeferredCallReplies.folderChanged) }
        if let pauseError { return .failure(pauseError) }
        guard paused else {
            return .failure(.couldNotPause(taskID: taskID, reason: pauseFailureReason(taskID: taskID).rawValue))
        }
        return .success(.paused(taskID: taskID))
    }

    private func applyControlResume(
        taskID: Int, by actor: AutovisorActor, within lifecycle: WorkFolderLifecycle
    ) async -> AutovisorActionResult {
        if needsTeamGeneration(taskID: taskID) {
            let result = await retryTeamGenerationReportingResult(taskID: taskID)
            guard isCurrentFolderLifecycle(lifecycle) else { return .failure(DeferredCallReplies.folderChanged) }
            return result
        }
        guard loadedTask(taskID)?.closedAt == nil else { return .failure(.closedNotResumable(taskID: taskID)) }
        guard loadedTask(taskID)?.runs.last != nil else { return .failure(.noRunToResume(taskID: taskID)) }
        return await reportingError(.resumed(taskID: taskID), within: lifecycle) {
            await self.resumeRun(taskID: taskID, by: actor.controlActor)
        }
    }

    private func applyControlClose(
        taskID: Int, by actor: AutovisorActor, within lifecycle: WorkFolderLifecycle
    ) async -> AutovisorActionResult {
        guard loadedTask(taskID)?.closedAt == nil else { return .failure(.alreadyClosed(taskID: taskID)) }
        stopEngineForTask(taskID, captureSnapshot: false)
        let (closed, closeError) = await surfacingError { await closeTask(taskID: taskID, by: actor.controlActor) }
        guard isCurrentFolderLifecycle(lifecycle) else { return .failure(DeferredCallReplies.folderChanged) }
        return closed ? .success(.closed(taskID: taskID))
            : .failure(closeError ?? AutovisorReply.closeFailed(taskID: taskID).text)
    }

    /// Single shared `set_timeout` guard and post-write telemetry builder for both built-in and
    /// external Autovisor surfaces. Runs after `ensureTaskLoaded(taskID)` so an evicted paused
    /// task cannot slip past the elapsed-time check.
    private func applySetTimeout(
        taskID: Int, seconds: TimeInterval?, within lifecycle: WorkFolderLifecycle
    ) async -> AutovisorActionResult {
        await ensureTaskLoaded(taskID)
        guard isCurrentFolderLifecycle(lifecycle) else { return .failure(DeferredCallReplies.folderChanged) }

        // A value at or below the elapsed time would pause the run at the watchdog's next tick —
        // for a run still going: running, waiting for an answer, or paused (resume continues it).
        // A run in review or failed, or a task that has not run, takes any value: it is the next
        // run's, or the one a continuation (request_changes, restart) carries on with — measured
        // from that run's start, as the property says (F6 C7). Until 2026-11-12 the age of a run
        // that had finished hours ago refused every value below it.
        if let seconds, seconds > 0,
           let task = loadedTask(taskID), task.closedAt == nil, let run = task.runs.last,
           Self.runIsStillGoing(task.derivedStatusFromActiveRun()) {
            let elapsed = max(0, Int(MonotonicClock.shared.now().timeIntervalSince(run.createdAt)))
            if seconds <= TimeInterval(elapsed) {
                var failure = AutovisorActionResult.failure(
                    Self.timeoutNotPastElapsedMessage(elapsedSeconds: elapsed),
                    next: ExternalNextCall.timeout.hint(taskID: taskID)
                )
                failure.failure = .invalidArgs
                failure.errorDetails = ["elapsed": String(elapsed)]
                return failure
            }
        }

        let reply: AutovisorReply = seconds == nil ? .timeoutCleared(taskID: taskID) : .timeoutSet(taskID: taskID)
        var result = await reportingError(reply, within: lifecycle) {
            await self.setTaskRunTimeout(taskID: taskID, seconds: seconds)
        }
        guard result.ok else { return result }

        let (timeoutInfo, warnings) = Self.buildSetTimeoutTelemetry(
            seconds: seconds,
            task: loadedTask(taskID),
            now: MonotonicClock.shared.now()
        )
        result.timeout = timeoutInfo
        result.warnings = warnings
        return result
    }

    nonisolated static func buildSetTimeoutTelemetry(
        seconds: TimeInterval?,
        task: NTMSTask?,
        now: Date
    ) -> (timeout: AutovisorTimeoutInfo, warnings: [String]) {
        let value = seconds.map { Int($0) } ?? 0
        var deadlineString: String?
        var remainingSec: Int?
        var warnings: [String] = []

        // A deadline and a countdown are facts about a run the watchdog is watching — one
        // still going. A run in review or failed has neither: the value is a new run's,
        // or a continuation's, and a continuation is measured from this run's start — so
        // when that start is already past the value, continuing pauses at once, and the
        // reply says so (review R4). Until 2026-11-12 it sent a deadline in the past and
        // `remaining` 0 for such a run, with nothing to say what they meant.
        if let seconds, seconds > 0, let task, let run = task.runs.last, task.closedAt == nil {
            let deadline = run.createdAt.addingTimeInterval(seconds)
            if runIsStillGoing(task.derivedStatusFromActiveRun()) {
                deadlineString = ISO8601DateFormatter().string(from: deadline)
                remainingSec = max(0, Int(ceil(deadline.timeIntervalSince(now))))
            } else if deadline <= now {
                warnings.append(ExternalAutovisorOperations.continuationPausesAtOnceWarning)
            }
        }
        return (
            AutovisorTimeoutInfo(
                value: value,
                deadline_at: deadlineString,
                remaining: remainingSec
            ),
            warnings
        )
    }

    /// `actor` reaches the verbs that write a Supervisor turn whole — so the turn records that
    /// an automated path wrote it even when no label signs it (DEBTS D-M15) — and the verbs
    /// that only sign a timeline event as its label.
    private func applyManageRole(
        taskID: Int, roleID: String, verb: RoleVerb, by actor: AutovisorActor, within lifecycle: WorkFolderLifecycle
    ) async -> AutovisorActionResult {
        guard resolveManagedRoleStep(taskID: taskID, roleID: roleID) != nil else {
            return .failure(.noSuchRole(taskID: taskID, roleID: roleID))
        }
        if roleID.hasPrefix(StepExecution.teamGenerationIDPrefix) {
            return await applyManageGenerationRole(taskID: taskID, roleID: roleID, verb: verb, within: lifecycle)
        }
        let waitsForThePersonsResume = decisionWaitsForThePersonsResume(taskID: taskID, by: actor)
        func held(_ result: AutovisorActionResult) -> AutovisorActionResult {
            heldByThePersonsPause(result, taskID: taskID, if: waitsForThePersonsResume)
        }
        switch verb {
        case .restart(let comment):
            return held(await applyRestartRoleVerb(taskID: taskID, roleID: roleID, comment: comment, by: actor, within: lifecycle))
        case .accept:
            return held(await applyAcceptRole(taskID: taskID, roleID: roleID, by: actor, within: lifecycle))
        case .requestChanges(let comment):
            return held(await reportingError(.changesRequested(taskID: taskID, roleID: roleID), within: lifecycle) {
                await self.requestRevision(taskID: taskID, roleID: roleID, comment: comment, by: actor)
            })
        case .correct(let comment):
            return await applyCorrectRoleVerb(taskID: taskID, roleID: roleID, comment: comment, by: actor, within: lifecycle)
        case .finishAdvisory:
            return held(await applyFinishAdvisoryVerb(taskID: taskID, roleID: roleID, by: actor, within: lifecycle))
        }
    }

    private func applyManageGenerationRole(
        taskID: Int, roleID: String, verb: RoleVerb, within lifecycle: WorkFolderLifecycle
    ) async -> AutovisorActionResult {
        guard case .restart = verb else {
            return .failure(.generationIsNotARole(roleID: roleID, verb: verb.autovisorVerbName))
        }
        let result = await retryTeamGenerationReportingResult(taskID: taskID)
        guard isCurrentFolderLifecycle(lifecycle) else { return .failure(DeferredCallReplies.folderChanged) }
        return result
    }

    private func applyRestartRoleVerb(
        taskID: Int, roleID: String, comment: String?, by actor: AutovisorActor, within lifecycle: WorkFolderLifecycle
    ) async -> AutovisorActionResult {
        let step = resolveManagedRoleStep(taskID: taskID, roleID: roleID)
        if taskEngineStates[taskID] == .paused, let step, step.hasCommittedWork {
            return .failure(.restartWouldDiscard(taskID: taskID, roleID: roleID, toolCalls: step.toolCalls.count))
        }
        if let childTaskID = step?.activeDelegationChildID {
            return .failure(.restartWouldOrphanChild(taskID: taskID, roleID: roleID, childTaskID: childTaskID))
        }
        return await reportingError(.restarted(taskID: taskID, roleID: roleID), within: lifecycle) {
            await self.restartRole(taskID: taskID, roleID: roleID, comment: comment, by: actor)
        }
    }

    private func applyCorrectRoleVerb(
        taskID: Int, roleID: String, comment: String, by actor: AutovisorActor, within lifecycle: WorkFolderLifecycle
    ) async -> AutovisorActionResult {
        if isPausedInTheApp(taskID: taskID) { return .failure(.pausedByThePerson(taskID: taskID)) }
        guard taskEngineStates[taskID] == .paused else { return .failure(.correctNeedsPause(taskID: taskID)) }
        return await reportingError(.corrected(taskID: taskID, roleID: roleID), within: lifecycle) {
            await self.correctRole(taskID: taskID, roleID: roleID, comment: comment, by: actor)
        }
    }

    private func applyFinishAdvisoryVerb(
        taskID: Int, roleID: String, by actor: AutovisorActor, within lifecycle: WorkFolderLifecycle
    ) async -> AutovisorActionResult {
        guard loadedTask(taskID)?.closedAt == nil else { return .failure(.alreadyClosed(taskID: taskID)) }
        if resolvedTeam(for: loadedTask(taskID)).completionType(forRoleID: roleID) == .producing {
            return .failure(.finishAdvisoryOnProducingRole(taskID: taskID, roleID: roleID))
        }
        return await finishRoleAndMaybeClose(taskID: taskID, roleID: roleID, by: actor, within: lifecycle)
    }

    /// `result` of a role decision that landed in a task the person paused in the app: recorded,
    /// the run asleep until they resume it — which the reply says, so the agent does not wait for
    /// an outcome the team will not produce yet. A task the decision closed (a chat role finished
    /// last) has no pause left to report.
    private func heldByThePersonsPause(
        _ result: AutovisorActionResult, taskID: Int, if waitsForThePersonsResume: Bool
    ) -> AutovisorActionResult {
        guard waitsForThePersonsResume, result.ok, loadedTask(taskID)?.closedAt == nil else { return result }
        var held = result
        held.message += " " + AutovisorReply.decisionWaitsForThePersonsResume(taskID: taskID).text
        held.outcome = .recordedPausedByPerson
        return held
    }

    /// `manage_role accept` dispatch. `AcceptanceService.routeAccept` decides between
    /// ordinary acceptance, the chat-mode finish-and-maybe-close exit, and rejection.
    private func applyAcceptRole(
        taskID: Int, roleID: String, by actor: AutovisorActor, within lifecycle: WorkFolderLifecycle
    ) async -> AutovisorActionResult {
        // Idempotence: a closed task's accept must report "already closed", not re-stamp
        // closedAt and report a fresh success (which would invite a third call).
        guard loadedTask(taskID)?.closedAt == nil else {
            return .failure(.alreadyClosed(taskID: taskID))
        }
        guard let task = loadedTask(taskID), let run = task.runs.last else {
            return .failure(.noActiveRun(taskID: taskID))
        }
        // `isChatModeTask` reads `task.isChatMode` — NOT `resolvedTeam.isChatMode`. The
        // predicate we need is "can this task reach .done without closeTask?", decided by
        // task.isChatMode at NTMSTask.derivedStatusFromActiveRun; the two agree where they
        // diverge (team edited post-creation). Role kind lives only on the definition, so
        // `resolvedTeam` is the only source for `roleIsProducing`.
        let isChatModeTask = task.isChatMode
        let roleIsProducing = resolvedTeam(for: task).completionType(forRoleID: roleID) == .producing

        switch AcceptanceService.routeAccept(
            roleID: roleID,
            roleStatuses: run.roleStatuses,
            isChatModeTask: isChatModeTask,
            roleIsProducing: roleIsProducing
        ) {
        case .accept:
            // `acceptRole` returns false from several guards that surface nothing
            // (status not `.needsAcceptance`, no active run), so a foreign banner would
            // otherwise be handed back as the reason.
            let (ok, acceptError) = await surfacingError { await acceptRole(taskID: taskID, roleID: roleID, by: actor) }
            guard isCurrentFolderLifecycle(lifecycle) else { return .failure(DeferredCallReplies.folderChanged) }
            return ok ? .success(.accepted(taskID: taskID, roleID: roleID))
                : .failure(acceptError ?? AutovisorReply.acceptFailed(roleID: roleID).text)
        case .reject(let reason):
            // APPEND the manager-facing remedy, never replace: the table string is the
            // pinned fact ("Role already completed"), the suffix is the way out — the
            // manager has no other recovery channel (no guidance turn, no `next` hint
            // on the Autovisor error envelope). `routeAccept` is pure and nothing
            // suspends between the task load above and here, so the predicates are
            // consistent with the statuses it just rejected on.
            // `isReadyForFinalAcceptance`, NOT a bare derived-status test: a task with
            // a sibling at a live `.needsAcceptance` gate ALSO derives Review, and
            // close advice there would sweep the gated output past the Supervisor —
            // the same reason `handleTaskStatus` gates its close hint on this exact
            // predicate (the two surfaces must agree in every state).
            if let advice = AutovisorStatus.acceptRejectionAdvice(
                roleStatus: run.roleStatuses[roleID],
                isChatModeTask: isChatModeTask,
                taskReadyToClose: task.isReadyForFinalAcceptance,
                taskID: taskID,
                roleID: roleID
            ) {
                // Prose into the message, the same call into `next` — the manager's
                // recovery no longer depends on it re-deriving arguments from a sentence.
                return .failure(.acceptRejected(reason: reason, remedy: advice.prose), next: advice.next)
            }
            return .failure(.acceptRejected(reason: reason, remedy: nil))
        case .finishChatRole:
            return await finishRoleAndMaybeClose(taskID: taskID, roleID: roleID, by: actor, within: lifecycle)
        }
    }

    /// Finishes an advisory role, then — for a chat-mode task with no other active work
    /// role — closes the task (chat tasks never reach `.done` on their own). Shared by the
    /// accept-route chat exit and the `finish_advisory` verb. Returns the manager-facing
    /// result directly, so no stale `lastErrorMessage` is ever echoed.
    private func finishRoleAndMaybeClose(
        taskID: Int, roleID: String, by actor: AutovisorActor, within lifecycle: WorkFolderLifecycle
    ) async -> AutovisorActionResult {
        let finished = await finishAdvisoryRoleAwaiting(taskID: taskID, roleID: roleID, by: actor)
        guard isCurrentFolderLifecycle(lifecycle) else { return .failure(DeferredCallReplies.folderChanged) }
        guard finished else {
            return .failure(.finishFailed(taskID: taskID, roleID: roleID))
        }
        // Re-read AFTER the finish — the close decision must derive from persisted state,
        // not a pre-mutation guess (`mutateTask == true` ≠ the closure ran).
        guard let task = loadedTask(taskID), task.isChatMode, let run = task.runs.last else {
            // Non-chat advisory finish: role is done, task stays open (the engine drives
            // it to completion without an acceptance flow).
            return .success(.advisoryFinished(taskID: taskID, roleID: roleID))
        }
        let active = run.activeWorkRoles(definitions: resolvedTeam(for: task).roles)
        guard active.isEmpty else {
            return .success(.chatRoleFinished(taskID: taskID, roleID: roleID, stillActive: active.map(\.roleName)))
        }
        // No active work left → end the chat task. Recursive stop FIRST so in-flight
        // delegation children aren't orphaned (closeTask's own stopEngine is
        // non-recursive), matching the control_task .close arm. Both writes go through
        // mutateTask on @MainActor, so the race with the engine's own chat-done arm
        // (stopped just above) is benign.
        stopEngineForTask(taskID, captureSnapshot: false)
        let (closed, closeError) = await surfacingError { await closeTask(taskID: taskID, by: actor.controlActor) }
        guard isCurrentFolderLifecycle(lifecycle) else { return .failure(DeferredCallReplies.folderChanged) }
        return closed
            ? .success(.chatRoleFinishedAndClosed(taskID: taskID, roleID: roleID))
            : .failure(.chatRoleFinishedCloseFailed(taskID: taskID, roleID: roleID, reason: closeError))
    }

    // `ManagedTeamResolution` + `classify` moved onto `AutovisorTeamPolicy` (Domain): the
    // block list made the decision policy-shaped, and the failure strings are model-read, so
    // both belong on a pure `nonisolated` type that unit tests and the prompt-convention
    // sweep can reach without standing up an orchestrator.

    /// Returns the id of the (lazily-created) generated placeholder team.
    func ensureGeneratedTeamID() async -> NTMSID {
        if let existing = snapshot?.workFolder.teams.first(where: { $0.isGeneratedPlaceholder }) {
            return existing.id
        }
        let team = TeamTemplateFactory.generatedTeam()
        await mutateWorkFolder { proj in
            if !proj.teams.contains(where: { $0.isGeneratedPlaceholder }) {
                proj.teams.append(team)
            }
        }
        return team.id
    }

    // MARK: - Private helpers

    /// True when the task's engine is in any active state (`startRun` would no-op).
    /// Mirrors the file-private `isTaskEngineActive` in `+Scheduling.swift`
    /// (Swift `private` is file-scoped, so it can't be shared across the extension).
    private func managerTaskEngineActive(_ taskID: Int) -> Bool {
        switch taskEngineStates[taskID] {
        case .running, .needsAcceptance, .needsSupervisorInput: return true
        default: return false
        }
    }

    /// The step for `roleID` in the task's latest run, or nil if no such role exists.
    private func resolveManagedRoleStep(taskID: Int, roleID: String) -> StepExecution? {
        loadedTask(taskID)?.runs.last?.steps.first { $0.effectiveRoleID == roleID }
    }

    /// Durable-state reason for why `pauseRun(taskID:)` returned `false`.
    private func pauseFailureReason(taskID: Int) -> AutovisorReply.PauseFailureReason {
        guard let task = loadedTask(taskID) else { return .notRunning }
        if task.closedAt != nil { return .alreadyClosed }
        if task.runs.last == nil { return .noActiveRun }
        return .notRunning
    }

    /// Runs a `Void` orchestrator op and converts a freshly-surfaced error banner
    /// into a `.failure` for the manager. Used for the persistence/lifecycle verbs
    /// whose orchestrator methods report failure via `lastErrorMessage` (the
    /// silent-no-op cases that DON'T set an error — `start`, role validation,
    /// `correct`-not-paused — are pre-checked by the callers instead).
    ///
    /// Asks the op's own scope (`surfacingError`), NOT the `lastErrorMessage` slot, which the error
    /// banner writes back to nil on any render. Snapshot-and-compare over that slot fails
    /// in both directions across the `await`: a failed `control_task delete` sets the error,
    /// `removeTask` then suspends again in `reconcileChatModelResidency`, SwiftUI renders,
    /// the banner consumes the slot, and the manager is told `ok:true` for a task still on
    /// disk — which keeps occupying its "ONE TASK IN FLIGHT" slot and keeps firing its
    /// recurrence. A REPEATED identical error was swallowed too, since it never differed
    /// from the snapshot. Same class as the one `retryTeamGenerationReportingResult`
    /// documents; that one reads durable task state instead, which is stronger where it
    /// exists, but these verbs have no comparable durable signal.
    ///
    /// Nor the process-wide `errorSurfaceCount`: sampled around the op it counted every error ANY
    /// task surfaced while the op was suspended — the board's loader, another task's write, a
    /// timer — and the agent was told `COMMAND_FAILED` for a delete that happened (D-M18,
    /// 2026-11-12). The scope sees the op, its callees and the child tasks it spawns, nothing else.
    ///
    /// The reply is asked about the action's `lifecycle` after the op: an op a folder transition
    /// overtook refuses its own writes (or never knew to), so neither "done" nor an error the
    /// next folder's session raised is the truth about it — the folder change is.
    private func reportingError(
        _ success: AutovisorReply, within lifecycle: WorkFolderLifecycle, _ op: () async -> Void
    ) async -> AutovisorActionResult {
        await reportingError(within: lifecycle, op, reply: { _ in .success(success) })
    }

    /// `reportingError` for an op whose own outcome decides the reply: the folder change and a
    /// surfaced error are answered first, exactly as above, and only then does `reply` read what
    /// the op returned — a write a precondition refused is not a success the folder change hid.
    private func reportingError<T>(
        within lifecycle: WorkFolderLifecycle,
        _ op: () async -> T,
        reply: (T) -> AutovisorActionResult
    ) async -> AutovisorActionResult {
        let (value, error) = await surfacingError(op)
        guard isCurrentFolderLifecycle(lifecycle) else { return .failure(DeferredCallReplies.folderChanged) }
        if let error { return .failure(error) }
        return reply(value)
    }

    func runningTopLevelTaskCount(for actor: AutovisorActor) -> Int {
        guard let summaries = snapshot?.tasksIndex.tasks else { return 0 }
        return summaries.reduce(into: 0) { count, summary in
            guard summary.id != autovisorTaskID,
                  taskEngineStates[summary.id] == .running else { return }
            let loaded = loadedTask(summary.id)
            let parentTaskID = loaded?.parentTaskID ?? summary.parentTaskID
            let origin = loaded?.origin ?? summary.origin
            guard parentTaskID == nil,
                  matchesActorOrigin(origin, actor: actor) else { return }
            count += 1
        }
    }

    func openExternalTaskCount(for agentID: UUID) -> Int {
        guard let summaries = snapshot?.tasksIndex.tasks else { return 0 }
        return summaries.reduce(into: 0) { count, summary in
            guard summary.id != autovisorTaskID else { return }
            let loaded = loadedTask(summary.id)
            let isOpen = loaded.map { $0.closedAt == nil } ?? (summary.status != .done)
            guard (loaded?.parentTaskID ?? summary.parentTaskID) == nil,
                  isOpen,
                  (loaded?.origin ?? summary.origin)?.matchesExternalAgent(agentID) == true else { return }
            count += 1
        }
    }

    private func matchesActorOrigin(_ origin: TaskOrigin?, actor: AutovisorActor) -> Bool {
        switch actor {
        case .builtInManager:
            return origin == .builtInAutovisor
        case .externalAgent(let identity, _):
            return origin?.matchesExternalAgent(identity.id) == true
        }
    }

    #if DEBUG
    /// Test seam. Both failure modes this guards against need an op that fails on demand,
    /// and every verb routed through it (`resume` / `delete` / `rename` /
    /// `setTimeout`) fails only on real disk or engine conditions a test cannot stage.
    func _testReportingError(
        _ success: AutovisorReply, _ op: () async -> Void
    ) async -> AutovisorActionResult {
        let lifecycle = currentFolderLifecycle
        return await reportingError(success, within: lifecycle, op)
    }

    /// Test seam: an Autovisor action begun NOW — in the folder the process describes — the way
    /// the suites that drive the actions directly mean one. Production hands every action its
    /// pass's lifecycle (`performAutovisorAction(_:within:)`).
    func performAutovisorAction(_ action: AutovisorAction) async -> AutovisorActionResult {
        let lifecycle = currentFolderLifecycle
        return await performAutovisorAction(action, as: .builtInManager, within: lifecycle)
    }

    func performAutovisorAction(
        _ action: AutovisorAction,
        as actor: AutovisorActor
    ) async -> AutovisorActionResult {
        let lifecycle = currentFolderLifecycle
        return await performAutovisorAction(action, as: actor, within: lifecycle)
    }
    #endif
}
