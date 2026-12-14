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
        guard isCurrentFolderLifecycle(lifecycle) else { return .failure(DeferredCallReplies.folderChanged) }
        // Dormancy: while an external agent drives the folder, the built-in manager acts on
        // nothing. Asked before the self-guard and before the target's load, so a refused action
        // reads nothing from disk — the load can persist a recovered status and raise a banner —
        // and the manager hears one refusal whatever it aimed at, its own task included.
        if case .builtInManager = actor,
           snapshot?.workFolder.settings.autovisorDriver == .externalAgent {
            return .failure(.drivenByExternalAgent)
        }
        // Self-guard: the manager must never act on its own task (would deadlock /
        // self-destruct). Folder-level actions (createManagedTask, setWorkFolderContext)
        // have no target and pass through. A task-targeted action against a task that
        // doesn't exist fails loudly here instead of silently no-op'ing downstream.
        if let target = action.targetTaskID {
            if target == autovisorTaskID {
                return .failure(.ownTask(taskID: target))
            }
            await ensureTaskLoaded(target)
            guard isCurrentFolderLifecycle(lifecycle) else { return .failure(DeferredCallReplies.folderChanged) }
            guard let targetTask = loadedTask(target) else {
                return .failure(.taskNotFound(taskID: target))
            }
            // Ownership: an external agent acts on the top-level tasks it created and on no other
            // task (A3). Its tool seam refuses a foreign task first (`loadAndVerifyOwnedTask`, which
            // also gates its reads); this is the same rule where every external write lands, so no
            // caller reaches a person's task, another agent's or the built-in Autovisor's by
            // skipping that seam. The one write about no task — the Work Folder Context, since
            // 2026-11-13 — is gated by the person's switch at its own seam
            // (`handleExternalSetWorkFolderContext`).
            if case .externalAgent(let identity, _) = actor {
                guard targetTask.parentTaskID == nil,
                      case .externalAgent(let owner) = targetTask.origin, owner.id == identity.id
                else {
                    return .failure(Self.foreignTaskRefusalMessage(taskID: target))
                }
            }
        }

        switch action {
        case .createManagedTask(let title, let brief, let teamID):
            // User-tunable caps (Settings → Autovisor → Limits); fall back to the
            // constant defaults when no snapshot is loaded.
            let tuning = snapshot?.workFolder.settings.autovisorTuning ?? .default
            let runningManagedCount = runningTopLevelTaskCount(for: actor)
            let openExternalCount: Int = switch actor {
            case .builtInManager:
                0
            case .externalAgent(let identity, _):
                openExternalTaskCount(for: identity.id)
            }
            let reservation: AutovisorCreationLedger.Reservation
            switch autovisorCreationLedger.tryReserveSlot(
                for: actor,
                tuning: tuning,
                runningCount: runningManagedCount,
                openExternalCount: openExternalCount
            ) {
            case .success(let reserved):
                reservation = reserved
            case .failure(let rejection):
                switch rejection {
                case .tooManyRunning(let count, _):
                    return .failure(.tooManyRunning(count: count))
                case .reviewCreationLimitReached(let limit),
                     .tooManyOpenTasks(_, let limit),
                     .windowCreationLimitReached(let limit, _):
                    return .failure(.creationLimitReached(limit: limit))
                }
            }
            var slotCommitted = false
            defer {
                if !slotCommitted {
                    autovisorCreationLedger.rollback(reservation)
                }
            }
            // Resolve the team BEFORE creating anything: a provided-but-unresolvable
            // team_id must fail loudly, not silently fall back to the active team.
            let allTeams = snapshot?.workFolder.teams ?? []
            let activeTeam = snapshot?.workFolder.activeTeam
            let teamPolicy = snapshot.map { AutovisorTeamPolicy(settings: $0.workFolder.settings) }
                ?? .unrestricted
            let resolution = teamPolicy.classify(
                teamID: teamID, allTeams: allTeams, activeTeam: activeTeam)
            // Same predicate the omit branch of `classify` uses — computing viability with a
            // different question here would let the remedy contradict the refusal.
            let omitPathIsViable = activeTeam.map {
                !$0.isChatMode && !$0.isHiddenFromPickers && !teamPolicy.blocks(id: $0.id)
            } ?? false
            let surface: AutovisorSurface = switch actor {
            case .builtInManager: .inApp
            case .externalAgent: .externalMCP
            }
            if let message = teamPolicy.failureMessage(
                for: resolution, allTeams: allTeams, omitPathIsViable: omitPathIsViable, surface: surface) {
                return .failure(message)
            }
            let resolvedTeamID: NTMSID?
            switch resolution {
            case .generated:
                resolvedTeamID = await ensureGeneratedTeamID()
                guard isCurrentFolderLifecycle(lifecycle) else { return .failure(DeferredCallReplies.folderChanged) }
            case .team(let id):
                resolvedTeamID = id
            default:
                // `.useActiveTeam` — every other case produced a message above and returned.
                resolvedTeamID = nil
            }
            // Asked of the creation's own scope, NOT of the `lastErrorMessage` slot — see
            // `reportingError` below for the full argument. Reading the slot directly
            // attributed an UNRELATED banner to this creation: `createTask`'s
            // no-work-folder exit returns nil WITHOUT setting anything, so whatever an
            // earlier failure had left in the slot was reported as the reason creation
            // failed. The mirror case is just as wrong — a banner consumed by a render
            // during the `await` reads back nil and buries a real, specific error under
            // the generic string. Only an error surfaced BY this call may be reported.
            let (creation, creationError) = await surfacingError {
                await createTask(
                    title: title,
                    supervisorTask: brief,
                    preferredTeamID: resolvedTeamID,
                    makeActive: false,
                    origin: actor.taskOrigin,
                    within: lifecycle
                )
            }
            let id: Int
            switch creation {
            case .created(let created):
                id = created
            case .folderChanged:
                // The manager's answer, and only its: the person did not ask for this task, so
                // no banner in the session the next folder opens.
                return .failure(DeferredCallReplies.folderChanged)
            case .notCreated:
                return .failure(creationError ?? AutovisorReply.creationFailed.text)
            }
            slotCommitted = true
            commitCreation(reservation)
            // Pre-mark the new task as seen so the manager's OWN creation can't trip the
            // `onTaskCreated` self-wake before the next event-wake overwrites the seen-set.
            autovisorSeenTaskIDs.insert(id)
            await ensureTaskLoaded(id)
            guard isCurrentFolderLifecycle(lifecycle) else { return .failure(DeferredCallReplies.folderChanged) }
            let startError = await surfacingError { await startRun(taskID: id) }.error
            guard isCurrentFolderLifecycle(lifecycle) else { return .failure(DeferredCallReplies.folderChanged) }

            // "and started" is now verified. The verdict stays `.success` either way, and that
            // is a deliberate two-facts-one-slot call (CLAUDE.md #95): the task genuinely EXISTS
            // and occupies the manager's one-task-in-flight budget, so reporting `.failure`
            // would invite it to create a duplicate — and `.failure` carries no `createdTaskID`,
            // so the id would be lost too. What changes is that the message stops asserting the
            // second fact when it did not happen.
            let started = (loadedTask(id)?.runs.isEmpty == false) || isGeneratingTeam(taskID: id)
            guard started else {
                return .success(
                    .createdNotStarted(taskID: id, title: title, reason: startError),
                    createdTaskID: id)
            }
            return .success(.createdAndStarted(taskID: id, title: title), createdTaskID: id)

        case .controlTask(let taskID, let verb):
            return await applyControlTask(taskID: taskID, verb: verb, by: actor, within: lifecycle)

        case .manageRole(let taskID, let roleID, let verb):
            return await applyManageRole(taskID: taskID, roleID: roleID, verb: verb, by: actor, within: lifecycle)

        case .answerTaskQuestion(let taskID, let answer, let roleID):
            let waitingSteps = loadedTask(taskID)?.answerableSupervisorSteps ?? []
            let targetStep: StepExecution
            if let roleID, !roleID.isEmpty {
                guard let matched = waitingSteps.first(where: { $0.effectiveRoleID == roleID }) else {
                    return .failure(.roleNotWaiting(
                        taskID: taskID,
                        roleID: roleID,
                        waitingRoleIDs: waitingSteps.map(\.effectiveRoleID)))
                }
                targetStep = matched
            } else {
                guard let first = waitingSteps.first else {
                    // An external agent has a second answerer it cannot see: the person. Nothing
                    // in the feed retracts a `question` they answered in the app, so the bare
                    // refusal reads to the agent as a stale id rather than as "someone got here
                    // first" — see `notWaitingForInputExternal`.
                    if case .externalAgent = actor {
                        return .failure(.notWaitingForInputExternal(taskID: taskID))
                    }
                    return .failure(.notWaitingForInput(taskID: taskID))
                }
                targetStep = first
            }
            let stepID = targetStep.id
            // On failure, `answerSupervisorQuestion` already set a specific
            // `lastErrorMessage` (race / attachment-finalize) — surface it to the
            // manager rather than a generic string so it learns WHY delivery failed.
            // Asked of the answer's own scope, NOT of a snapshot of the `lastErrorMessage`
            // slot, for the reason `reportingError` below documents: that snapshot fails
            // in BOTH directions and each failure silently discards the very detail this
            // arm exists to deliver. A REPEATED identical failure — the manager retrying
            // the same dead question, the commonest case here — never differs from the
            // snapshot, and a banner consumed by a render across the `await` reads back
            // nil. Both degrade to the generic string.
            // `.automated` — the Autovisor (an LLM) is the one answering.
            // Read before the answer lands, as `answerSupervisorQuestion` reads it.
            let pausedInTheApp = isPausedInTheApp(taskID: taskID)
            let (ok, answerError) = await surfacingError {
                await answerSupervisorQuestion(
                    stepID: stepID, taskID: taskID, answer: answer, origin: .automated, author: actor.agentLabel,
                    by: actor.controlActor)
            }
            guard isCurrentFolderLifecycle(lifecycle) else { return .failure(DeferredCallReplies.folderChanged) }
            if ok {
                return .success(pausedInTheApp ? .answeredWhilePausedInTheApp(taskID: taskID) : .answered(taskID: taskID))
            }
            let detail = answerError
                ?? AutovisorReply.answerNotDelivered(taskID: taskID).text
            return .failure(detail)

        case .messageTask(let taskID, let text, let roleID):
            let messageAuthor = actor.agentLabel
            guard let formState = messageQueue.activeFormState,
                  let message = QuickCaptureFormState.QueuedChatMessage(
                      text: text, attachments: [], clippedTexts: [], targetRoleID: roleID,
                      // The Autovisor (an LLM) authored this — if the backstop
                      // delivers it as a question ANSWER, the feed must show the
                      // "Auto-answered" badge, not the human checkmark.
                      isFromAutomatedSupervisor: true,
                      authorLabel: messageAuthor,
                      actor: actor.controlActor
                  ) else {
                return .failure(.messageNotQueued(taskID: taskID))
            }
            guard let task = loadedTask(taskID) else { return .failure(.taskNotFound(taskID: taskID)) }
            let derivedStatus = task.derivedStatusFromActiveRun()
            if task.closedAt != nil
                || derivedStatus == .needsSupervisorAcceptance
                || (!task.isChatMode && (derivedStatus == .done || taskEngineStates[taskID] == .done))
            {
                return .failure(.messageDiscardedTaskFinished(taskID: taskID))
            }
            if let roleID,
               notifyDelegationInterrupt(parentTaskID: taskID, parentRoleID: roleID, text: message.text)
            {
                return .success(.messageQueued(taskID: taskID))
            }
            // A Pause pressed in the app stands: the message waits in the queue — or lands in a
            // parked question's step — and nothing resumes the task (`isPausedInTheApp`).
            let pausedInTheApp = isPausedInTheApp(taskID: taskID)
            formState.appendQueuedMessage(message, for: taskID)
            if SupervisorMessageQueueService.hasDeliverableWaitingStep(
                taskID: taskID,
                store: self,
                queue: formState.queuedMessages(for: taskID)
            ) {
                await messageQueue.flushQueuedChatMessage(
                    taskID: taskID,
                    within: lifecycle,
                    formState: formState
                )
                guard isCurrentFolderLifecycle(lifecycle) else { return .failure(DeferredCallReplies.folderChanged) }
                return .success(pausedInTheApp
                    ? .messageQueuedWhilePausedInTheApp(taskID: taskID) : .messageQueued(taskID: taskID))
            }
            if pausedInTheApp {
                return .success(.messageQueuedWhilePausedInTheApp(taskID: taskID))
            }
            let currentEngineState = taskEngineStates[taskID]
            if currentEngineState == .running
                || currentEngineState == .needsAcceptance
                || currentEngineState == .needsSupervisorInput
            {
                return .success(.messageQueued(taskID: taskID))
            }
            if task.runs.isEmpty || (task.isChatMode && currentEngineState == .done) {
                await startRun(taskID: taskID)
                guard isCurrentFolderLifecycle(lifecycle) else { return .failure(DeferredCallReplies.folderChanged) }
                return .success(.messageQueued(taskID: taskID))
            } else {
                await resumeRun(taskID: taskID, by: actor.controlActor)
                guard isCurrentFolderLifecycle(lifecycle) else { return .failure(DeferredCallReplies.folderChanged) }
                return .success(.messageQueuedAndResumed(taskID: taskID))
            }

        case .scheduleTask(let taskID, let intervalMinutes):
            // Verified against the DURABLE signal rather than reported from the request:
            // `setTaskRecurrence` is `Void` with silent guards, so "will now run every N min"
            // was a restatement of what the manager asked for, not of what landed. A recurrence
            // the manager believes exists and that never fires is invisible until someone
            // notices the task never ran.
            if intervalMinutes <= 0 {
                await setTaskRecurrence(taskID: taskID, recurrence: nil)
                guard isCurrentFolderLifecycle(lifecycle) else { return .failure(DeferredCallReplies.folderChanged) }
                guard loadedTask(taskID)?.recurrence == nil else {
                    return .failure(.scheduleNotCleared(taskID: taskID))
                }
                return .success(.scheduleCleared(taskID: taskID))
            }
            let seconds = TimeInterval(intervalMinutes * 60)
            let recurrence = TaskRecurrence(rule: .interval(seconds: seconds), isEnabled: true)
            await setTaskRecurrence(taskID: taskID, recurrence: recurrence)
            guard isCurrentFolderLifecycle(lifecycle) else { return .failure(DeferredCallReplies.folderChanged) }
            guard case .interval(let persisted)? = loadedTask(taskID)?.recurrence?.rule else {
                return .failure(.scheduleNotStored(taskID: taskID))
            }
            return .success(.scheduled(taskID: taskID, minutes: Int(persisted / 60)))

        case .setWorkFolderContext(let content, let expectedRevision):
            return await reportingError(within: lifecycle, {
                await self.updateWorkFolderContext(content, expectedRevision: expectedRevision)
            }, reply: { write in
                switch write {
                case .written:
                    .success(.workFolderContextUpdated)
                case .changedSinceRead:
                    .failure(.workFolderContextChangedSinceRead)
                case .noFolder:
                    .failure(DeferredCallReplies.folderChanged)
                case .failed(let reason):
                    // Surfaced through `lastErrorMessage` as well, so the error scope answers first.
                    .failure(reason)
                }
            })
        }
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
        // The person's Pause is theirs to lift. Resume lifts it, and so does start: a new run
        // leaves the paused one behind. Asked before anything else reads or writes, so a refused
        // verb changes nothing (D-M18, 2026-11-12).
        switch verb {
        case .start, .resume:
            if isPausedInTheApp(taskID: taskID) {
                return .failure(.pausedByThePerson(taskID: taskID))
            }
        case .pause, .stop, .close, .delete, .rename, .setTimeout:
            break
        }
        switch verb {
        case .start:
            // `startRun` silently returns when the engine is already active /
            // generating, so report that as a failure instead of a false success.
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
        case .pause:
            if loadedTask(taskID)?.closedAt == nil,
               loadedTask(taskID)?.derivedStatusFromActiveRun() == .paused,
               taskEngines[taskID] == nil,
               !isGeneratingTeam(taskID: taskID),
               !interruptsAResume(taskID: taskID) {
                return .failure(.couldNotPause(
                    taskID: taskID,
                    reason: AutovisorReply.PauseFailureReason.alreadyPaused.rawValue))
            }
            let (paused, pauseError) = await surfacingError {
                await pauseRun(taskID: taskID, by: actor.controlActor)
            }
            guard isCurrentFolderLifecycle(lifecycle) else { return .failure(DeferredCallReplies.folderChanged) }
            if let pauseError { return .failure(pauseError) }
            guard paused else {
                return .failure(.couldNotPause(
                    taskID: taskID,
                    reason: pauseFailureReason(taskID: taskID).rawValue))
            }
            return .success(.paused(taskID: taskID))
        case .resume:
            // A task still waiting on team generation resumes BY REGENERATING (see
            // `resumeRun`). Route it to the reporting wrapper rather than through
            // `reportingError`: that wrapper reports `ok:true` whenever no *error*
            // surfaces, and both of the retry path's silent exits set `lastInfoMessage`.
            // It also checks the precondition BEFORE the cleanup deletes the `create_team`
            // record — the same reason `manage_role restart` on a generation step is
            // routed here instead of running as a role verb.
            if needsTeamGeneration(taskID: taskID) {
                let result = await retryTeamGenerationReportingResult(taskID: taskID)
                guard isCurrentFolderLifecycle(lifecycle) else { return .failure(DeferredCallReplies.folderChanged) }
                return result
            }
            // `resumeRun` has two SILENT exits that set no error, so `reportingError` — which
            // reports ok whenever no error surfaces — called them success. Pre-checked here
            // rather than by restructuring `resumeRun`, which is what `reportingError`'s own
            // doc comment prescribes for exactly this shape.
            //
            // Placed AFTER the generation branch above: a task waiting on team generation has a
            // placeholder run and legitimately belongs to that branch, so checking "has a run"
            // first would refuse it as "no run yet" and make Retry unreachable for the manager.
            guard loadedTask(taskID)?.closedAt == nil else {
                return .failure(.closedNotResumable(taskID: taskID))
            }
            guard loadedTask(taskID)?.runs.last != nil else {
                return .failure(.noRunToResume(taskID: taskID))
            }
            return await reportingError(.resumed(taskID: taskID), within: lifecycle) {
                await self.resumeRun(taskID: taskID, by: actor.controlActor)
            }
        case .stop:
            stopEngineForTask(taskID)
            return .success(.stopped(taskID: taskID))
        case .close:
            guard loadedTask(taskID)?.closedAt == nil else {
                return .failure(.alreadyClosed(taskID: taskID))
            }
            // Recursive stop FIRST so in-flight delegation children aren't orphaned
            // (dive-deeper finding 12b — closeTask's own stopEngine is non-recursive).
            stopEngineForTask(taskID, captureSnapshot: false)
            // `closeTask` has a SILENT `false` (its `loadedTask == nil` bail), so the
            // slot routinely holds a foreign message at this point — reading it directly
            // reported an unrelated failure as the reason the close failed, and the
            // manager acts on that diagnosis.
            let (ok, closeError) = await surfacingError { await closeTask(taskID: taskID, by: actor.controlActor) }
            guard isCurrentFolderLifecycle(lifecycle) else { return .failure(DeferredCallReplies.folderChanged) }
            return ok ? .success(.closed(taskID: taskID))
                : .failure(closeError ?? AutovisorReply.closeFailed(taskID: taskID).text)
        case .delete:
            // The removal asks the pass's lifecycle after its flush, and says so; the reply then
            // asks it once more (`reportingError`), so a removal the next open overtook is
            // answered as a folder change, never as a delete that happened.
            return await reportingError(.deleted(taskID: taskID), within: lifecycle) {
                await self.removeTask(taskID, within: lifecycle, by: actor.controlActor)
            }
        case .rename(let title):
            return await reportingError(.renamed(taskID: taskID, title: title), within: lifecycle) {
                await self.updateTaskTitle(id: taskID, title: title)
            }
        case .setTimeout(let seconds):
            return await applySetTimeout(taskID: taskID, seconds: seconds, within: lifecycle)
        }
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
        let val = seconds.map { Int($0) } ?? 0
        var deadlineStr: String?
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
                deadlineStr = ISO8601DateFormatter().string(from: deadline)
                remainingSec = max(0, Int(ceil(deadline.timeIntervalSince(now))))
            } else if deadline <= now {
                warnings.append(ExternalAutovisorOperations.continuationPausesAtOnceWarning)
            }
        }
        return (
            AutovisorTimeoutInfo(
                value: val,
                deadline_at: deadlineStr,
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
        // Every role verb needs a real role in the task's latest run. A hallucinated
        // role_id would otherwise set a status for a nonexistent role (a §7 no-op)
        // and report success. `accept`'s own Bool already covers this AND rejects a role
        // that isn't `.needsAcceptance` (via `acceptRole`'s status guard), but validating
        // existence up front gives a clearer message for all verbs.
        guard resolveManagedRoleStep(taskID: taskID, roleID: roleID) != nil else {
            return .failure(.noSuchRole(taskID: taskID, roleID: roleID))
        }
        // `resolveManagedRoleStep` checks that a STEP exists, not that it belongs to the
        // team's roster — and `runTeamGeneration` injects a synthetic
        // `team_generation_<UUID>` step that belongs to no roster and that the engine
        // cannot execute at all. Letting a role verb through on it is not a no-op, it is
        // destructive: `restartRole` → `StepExecution.reset()` erased the create_team
        // error envelope (the only record of WHY generation failed) and then woke an
        // engine that has no way to re-run generation, leaving the task `running` forever
        // with zero activity. Observed 2026-08-07; under the manager's own
        // "ONE TASK IN FLIGHT" rule that deadlocks every milestone behind it.
        //
        // `restart` is routed to the operation the manager actually wanted;
        // `retryTeamGeneration` already owns this prefix as a namespace and clears the
        // stale step itself, so it recovers even from the wedged state.
        if roleID.hasPrefix(StepExecution.teamGenerationIDPrefix) {
            guard case .restart = verb else {
                return .failure(.generationIsNotARole(roleID: roleID, verb: verb.autovisorVerbName))
            }
            let result = await retryTeamGenerationReportingResult(taskID: taskID)
            guard isCurrentFolderLifecycle(lifecycle) else { return .failure(DeferredCallReplies.folderChanged) }
            return result
        }
        // Read before the verb: a decision on a task the person paused waits for their Resume
        // (`decisionWaitsForThePersonsResume`), and the reply says so. `correct` resumes by
        // itself, so it is refused there instead.
        let waitsForThePersonsResume = decisionWaitsForThePersonsResume(taskID: taskID, by: actor)
        func held(_ result: AutovisorActionResult) -> AutovisorActionResult {
            heldByThePersonsPause(result, taskID: taskID, if: waitsForThePersonsResume)
        }
        switch verb {
        case .restart(let comment):
            // `restartRole` → `StepExecution.reset` destroys the conversation, tool
            // calls and artifacts of this role AND every transitive downstream one.
            // On a PAUSED task that is almost never what the manager meant: pause is
            // the state with no `stuck` verdict and an `elapsed_seconds` that counts
            // app downtime, so a wedged-looking task is usually just an app that was
            // closed mid-run — and `resume` replays the very transcript restart would
            // erase. Reject and name the alternatives rather than warn-and-do: the
            // manager cannot undo the wipe, so a warning is a receipt, not honesty.
            // Deliberate discard stays available via `control_task stop` first, which
            // drops the engine state and lifts this guard.
            //
            // The `.paused` precondition is deliberate and stays: restart IS the remedy
            // for a stuck RUNNING role, and it must still proceed after `control_task
            // stop` (both pinned by `AutovisorOrchestratorTests`). Widening this to every
            // state was considered after the 2026-08-07 wedge — a step that failed before
            // any engine existed has no engine state, so the guard could not see it — and
            // rejected: that case is the SYNTHETIC generation step, which is now refused
            // by roster-shape at the top of this method and never reaches here.
            if taskEngineStates[taskID] == .paused,
               let step = resolveManagedRoleStep(taskID: taskID, roleID: roleID),
               step.hasCommittedWork {
                return .failure(.restartWouldDiscard(taskID: taskID, roleID: roleID, toolCalls: step.toolCalls.count))
            }
            // A role blocked on `delegate_to_team` looks exactly like a stalled one — it emits
            // nothing for as long as the child task runs, and `AutovisorStuckEvaluator` returns
            // `.notStuck` for it on purpose, which removes the one verdict that would explain the
            // silence. `restartRole` cascades to downstream ROLES, never to child TASKS, so the
            // child would keep burning the local model with no parent left to take its result.
            // The evaluator's comment has named that harm since delegation shipped; this is the
            // guard that makes it true rather than advisory.
            if let step = resolveManagedRoleStep(taskID: taskID, roleID: roleID),
               let childTaskID = step.activeDelegationChildID {
                return .failure(.restartWouldOrphanChild(
                    taskID: taskID, roleID: roleID, childTaskID: childTaskID))
            }
            return held(await reportingError(.restarted(taskID: taskID, roleID: roleID), within: lifecycle) {
                await self.restartRole(taskID: taskID, roleID: roleID, comment: comment, by: actor)
            })
        case .accept:
            return held(await applyAcceptRole(taskID: taskID, roleID: roleID, by: actor, within: lifecycle))
        case .requestChanges(let comment):
            return held(await reportingError(.changesRequested(taskID: taskID, roleID: roleID), within: lifecycle) {
                await self.requestRevision(taskID: taskID, roleID: roleID, comment: comment, by: actor)
            })
        case .correct(let comment):
            // `correct` resumes the run it steers — and the person's Pause is theirs to lift
            // (D-M18, 2026-11-12). The decisions above land and wait instead (`held`).
            if isPausedInTheApp(taskID: taskID) {
                return .failure(.pausedByThePerson(taskID: taskID))
            }
            // `correctRole` hard-requires the task to be paused; pre-check so the
            // manager gets an actionable message instead of a false success.
            guard taskEngineStates[taskID] == .paused else {
                return .failure(.correctNeedsPause(taskID: taskID))
            }
            return await reportingError(.corrected(taskID: taskID, roleID: roleID), within: lifecycle) {
                await self.correctRole(taskID: taskID, roleID: roleID, comment: comment, by: actor)
            }
        case .finishAdvisory:
            // Already-closed short-circuit — `finishRoleAndMaybeClose` can call `closeTask`,
            // so without this a finish_advisory on a closed task would re-stamp `closedAt`
            // and report a fresh "closed" success (mirrors `applyAcceptRole`'s guard, which
            // protects the `.finishChatRole` route into the same method).
            guard loadedTask(taskID)?.closedAt == nil else {
                return .failure(.alreadyClosed(taskID: taskID))
            }
            // Producing roles own artifact deliverables; force-finishing one strands the
            // pipeline (the engine then deadlocks with a misattributed "check Team Editor"
            // error). Reject at this seam — the manager's finish_advisory is the only
            // untrusted caller of the finish path (the UI wrapper is view-gated).
            if resolvedTeam(for: loadedTask(taskID)).completionType(forRoleID: roleID) == .producing {
                return .failure(.finishAdvisoryOnProducingRole(taskID: taskID, roleID: roleID))
            }
            return held(await finishRoleAndMaybeClose(taskID: taskID, roleID: roleID, by: actor, within: lifecycle))
        }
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
