import Foundation

/// A run start's claim (`NTMSOrchestrator.claimRunStart`): which start it is, and the folder
/// lifecycle it was taken in. Its launch goes on only while both still hold
/// (`runLaunchIsStillWanted`) — the generation, which every stop verb moves, and the lifecycle,
/// which every folder transition ends at its first line.
nonisolated struct RunStartClaim: Hashable, Sendable {
    let generation: Int
    let lifecycle: WorkFolderLifecycle
}

/// Run lifecycle: start, pause, resume.
extension NTMSOrchestrator {

    // MARK: - Run Lifecycle

    /// Starts a fresh run for a task: materializes the run, then launches it.
    ///
    /// The boundary between the two phases is load-bearing. After `materializeRun`
    /// the board is renderable — the run exists with its `roleStatuses` seeded, and
    /// the Supervisor's own message is a TASK-level feed item, so the chat shows what
    /// the user just typed without waiting for a step (steps are created on demand by
    /// the engine). Everything `launchRun` does is warm-up for the FIRST PROMPT
    /// (rescanning agent instructions and role skills) plus the engine start.
    /// The Quick Capture create path returns to the UI at that boundary and lets the
    /// launch finish behind the already-open chat; see `createPreparedTaskAndStart`.
    ///
    /// This entry point's own contract is unchanged — it returns once the engine has
    /// started (or team generation has been spawned) — so all its other callers
    /// (Play, Autovisor, recurrence, delegation, queue flush) are unaffected.
    func startRun(taskID: Int) async {
        guard let claim = claimRunStart(taskID: taskID) else { return }
        defer { releaseRunStart(taskID: taskID, claim: claim) }
        await materializeRun(taskID: taskID)
        guard runLaunchIsStillWanted(taskID: taskID, claim: claim) else { return }
        // The run's start snapshot, before the engine starts — the first step's first request
        // must not race the tree it is compared against. Bounded: a slow first snapshot of a
        // large folder finishes in the background and is recorded on round 1 (N2–N4).
        if let run = loadedTask(taskID)?.runs.last {
            await captureTaskSnapshots(
                [TaskSnapshotRequest(round: run.round, phase: .start)],
                taskID: taskID, runID: run.id, within: claim.lifecycle,
                waitBudget: taskSnapshotWaitBudget)
        }
        guard runLaunchIsStillWanted(taskID: taskID, claim: claim) else { return }
        await launchRun(taskID: taskID, claim: claim)
    }

    /// Takes the run-start claim and returns it, or `nil` if the start must not proceed.
    ///
    /// Every guard here is synchronous ON PURPOSE: the claim must be visible to a
    /// concurrent caller before the first suspension point, because the engine-state
    /// guard cannot see a run that is still being created. `wakeEngine` and
    /// `startAutovisorPass` both read `engineState.initializingRunTaskIDs` for exactly
    /// that reason.
    ///
    /// The claim names the start — its generation, what lets `launchRun` tell "still the start
    /// I was spawned for" from "a start that was aborted and replaced" (`runStartGeneration`) —
    /// and the folder lifecycle it is taken in: the folder the process describes now
    /// (`currentFolderLifecycle`). A start is refused outright while that lifecycle is over — a
    /// folder transition between its first line and its commit — because the folder still
    /// described is the one being left: a run materialized there belongs to nothing, and an
    /// engine started there outlives the switch and resolves its task id against the next
    /// folder's task of the same number. The boundary empties the claim set, so a start claimed
    /// after it used to pass every re-check of its launch. A transition that begins AFTER the
    /// claim ends its lifecycle, and the launch refuses at its next re-check.
    func claimRunStart(taskID: Int) -> RunStartClaim? {
        let lifecycle = currentFolderLifecycle
        guard isCurrentFolderLifecycle(lifecycle),
              !isDormantAutovisorManagerTask(taskID)
        else { return nil }
        if let state = taskEngineStates[taskID],
           state == .running || state == .needsAcceptance || state == .needsSupervisorInput {
            return nil
        }
        // Prevent Play / Cmd+R re-entry while generation for this task is in flight.
        // Without this, `createNewRun` would wipe the placeholder Supervisor step and
        // a second concurrent `runTeamGeneration` would be spawned.
        if isGeneratingTeam(taskID: taskID) { return nil }
        // Re-entrancy guard: both phases suspend (task load, run creation,
        // instructions rescan) BEFORE the engine-state guard above can see the new
        // run — a concurrent second call for the same task (Play + queue-flush
        // backstop / recurrence fire) would double-create runs. `beginRunStart` is
        // `insert().inserted`, so two callers on the same tick cannot both pass (same
        // idiom as `forcingRunTaskIDs` in `startAutovisorPass`).
        guard engineState.beginRunStart(taskID) else { return nil }
        let generation = (runStartGeneration[taskID] ?? 0) + 1
        runStartGeneration[taskID] = generation
        notifyQuickCaptureStateChanged()
        return RunStartClaim(generation: generation, lifecycle: lifecycle)
    }

    /// Releases the claim taken by `claimRunStart`. Paired by `startRun`'s `defer`
    /// for an inline start, and by the spawned task in `spawnBackgroundRunLaunch`
    /// when the launch phase runs behind an already-open chat.
    ///
    /// Generation-guarded, and that is load-bearing rather than tidy: an aborted
    /// launch keeps unwinding after `abortRunStart` returns, and the Supervisor can
    /// start the task again in the meantime. Without the check, the OLD launch's
    /// `defer` would drop the NEW start's claim — re-opening the double-start window
    /// the claim exists to close, and switching every Initializing surface off while a
    /// run really is starting.
    func releaseRunStart(taskID: Int, claim: RunStartClaim) {
        guard runStartGeneration[taskID] == claim.generation else { return }
        engineState.endRunStart(taskID)
        notifyQuickCaptureStateChanged()
    }

    /// Abandons an in-flight run start and reports whether there was one. The one verb that
    /// does: Pause (`pauseRun`), `stopEngine(for:)` and the folder boundary (`stopAllEngines`)
    /// all call it.
    ///
    /// Three acts. Bumping the generation is the REFUSAL: every `runLaunchIsStillWanted` past
    /// this point fails, on the inline path as well as the background one. Cancelling the
    /// registered `Task` (a background launch's; an inline start has none) puts the launch's own
    /// cancellation in step with the abort — a holder of `runStartTask(for:)` sees it cancelled
    /// — though it refuses nothing sooner: the detached scans the launch is parked in do not
    /// inherit cancellation (see `drainRunStartLaunches`), so the abort takes effect at the
    /// launch's next re-check, which is still BEFORE anything is written, and there the
    /// generation refuses it already. Dropping the claim is what the user sees: all four
    /// Initializing surfaces go dark on this tick rather than when the scan finally returns.
    ///
    /// The Bool says whether a start was in flight. `pauseRun` needs that same fact for its
    /// verdict — an aborted start produces no engine and so cannot be judged by the engine
    /// mirror (CLAUDE.md #130) — but reads it before its cascade (`isInitializingRun`), since the
    /// cascade is what clears it; no production caller reads the Bool itself.
    @discardableResult
    func abortRunStart(taskID: Int) -> Bool {
        guard engineState.isInitializingRun(taskID) else { return false }
        runStartGeneration[taskID] = (runStartGeneration[taskID] ?? 0) + 1
        cancelRunStartLaunch(taskID: taskID)
        engineState.endRunStart(taskID)
        notifyQuickCaptureStateChanged()
        return true
    }

    /// Phase 1 — everything the board needs before it can render this run.
    ///
    /// Deliberately does NOT rescan agent instructions or skills: those feed the
    /// first prompt, not the first frame, and awaiting them here is what used to
    /// keep the chat closed for seconds after Send.
    func materializeRun(taskID: Int) async {
        await ensureTaskLoaded(taskID)
        await createNewRun(taskID: taskID)
        #if DEBUG
        SubmitLatencyProbe.mark("run")
        #endif
    }

    /// Whether the launch for `taskID` — inline or in the background — may still proceed.
    ///
    /// Four conditions, and no one of them implies another — which is exactly why this
    /// is one predicate called from every point in `launchRun` rather than a guard
    /// written out where it happened to be needed (CLAUDE.md #51).
    ///
    /// The generation is the refusal every stop verb gives: `abortRunStart` moves it for Pause,
    /// for `stopEngine(for:)` (task deletion, close, a recurrence or delegation stop) and for
    /// `stopAllEngines()` (the folder boundary). Nothing is registered to cancel for an INLINE
    /// start (Play, the Autovisor, a recurrence fire), whose launch runs in its caller's context,
    /// so a stop verb reaches it through this half alone.
    ///
    /// The claim's lifecycle is the folder boundary, asked as such: `NTMSTask.id` is a sequential
    /// `Int` scoped to ONE work folder, so folder B almost certainly has its own task 1, and a
    /// start for folder A's task 1, suspended while the user switches, finds folder B's task 1
    /// loaded — a key outliving the data it identifies (CLAUDE.md #74). The boundary also moves
    /// the generation of every start it finds in flight; this half does not depend on that list.
    ///
    /// `Task.isCancelled` is the launch's own task cancelled: a background launch's by
    /// `abortRunStart` (beside its generation) and by `drainRunStartLaunches` (a test's teardown,
    /// which moves no generation), and an inline start's CALLER's — a run started from inside a
    /// step whose task Pause or a folder transition cancelled, a delegation child among them.
    ///
    /// The loaded-task half covers a task evicted without any stop verb running.
    /// `engineForTask` is a WRITE, so it must not be reached for a task that is no longer in
    /// memory.
    private func runLaunchIsStillWanted(taskID: Int, claim: RunStartClaim) -> Bool {
        !Task.isCancelled
            && isCurrentFolderLifecycle(claim.lifecycle)
            && !isDormantAutovisorManagerTask(taskID)
            && loadedTask(taskID) != nil
            && runStartGeneration[taskID] == claim.generation
    }

    /// Phase 2 — prompt warm-up, then team generation or the engine itself.
    func launchRun(taskID: Int, claim: RunStartClaim) async {
        #if DEBUG
        // Deterministic seam for `RunStartOrderingTests`: holds the launch phase open
        // so a test can assert what is true at the navigation boundary. A wall-clock
        // race cannot express that question — the phase is normally shorter than the
        // suspension the assertion itself would take.
        if let gate = Self._testRunLaunchGate { await gate() }
        #endif

        guard runLaunchIsStillWanted(taskID: taskID, claim: claim) else { return }

        // Refresh agent instruction files and role-attached skills so this run's
        // first prompt reflects the current disk state (a CLAUDE.md or a
        // SKILL.md edited since open is picked up).
        // Delegation children skip both refreshes: `startRunForTask` routes here
        // too, and rescanning mid-parent-run would swap the shared snapshots'
        // bytes under the parent's already-running steps.
        let isChildTask =
            snapshot?.tasksIndex.tasks.first(where: { $0.id == taskID })?.parentTaskID != nil
        if !isChildTask {
            await refreshAgentInstructions()
            #if DEBUG
            SubmitLatencyProbe.mark("instructions")
            #endif
            await refreshAgentSkills()
            #if DEBUG
            SubmitLatencyProbe.mark("skills")
            #endif
        }

        // Asked AGAIN, because both scans suspend and either one is long enough for the
        // Supervisor to delete the task, switch folders, or press Pause (CLAUDE.md #54 —
        // re-check a stop condition after every suspension point, not only on entry).
        // Everything below this line WRITES: `spawnTeamGeneration` and `engineForTask`
        // both create state that would then outlive what it belongs to.
        guard runLaunchIsStillWanted(taskID: taskID, claim: claim) else { return }

        // For "Generated Team" template: run team generation in a detached Task so
        // this phase returns as soon as the placeholder Supervisor step is on disk.
        // The engine is started from inside the detached Task after generation
        // succeeds — preserving the invariant that the engine never starts before
        // `task.generatedTeam` is set.
        if needsTeamGeneration(taskID: taskID) {
            // `clearingPriorSteps: false` — `materializeRun` just replaced the run,
            // so there is nothing left over to clean up.
            spawnTeamGeneration(taskID: taskID, clearingPriorSteps: false)
            return
        }

        // Autovisor run start (any path: event-wake, recurrence, Run-now,
        // open-time pass). Stamp the "last reviewed" diagnostic timestamp, reset the
        // per-review creation counter, and seed the mid-review notice dedup set + the
        // deliver-once freshness baseline with everything matching right now — the pass
        // observes those via list_tasks, so only conditions that NEWLY arise mid-pass
        // inject a live notice (otherwise the manager's own `.running` transition
        // re-fires the observer and duplicates the triggering condition).
        if taskID == autovisorTaskID {
            autovisorLastWakeAt = Date()
            autovisorCreationLedger.resetBuiltInReview()
            seedAutovisorNotifiedKeysForPassStart()
        }

        let engine = engineForTask(taskID)
        engine.start()
        #if DEBUG
        // Holds the line open: `engine.start()` only SPAWNS the run loop, so the submit's
        // remaining silence — up to the first `beginStreaming` — is still ahead of us.
        SubmitLatencyProbe.markAwaitingStream("engine")
        #endif
    }

    /// Spawns `launchRun` in the background, holding the run-start claim until it
    /// completes, and registers the handle so tests and headless runs can join it.
    ///
    /// The registry write lands before the spawned task can run — we are on
    /// `@MainActor` and it cannot start until this synchronous stretch yields — so
    /// `runStartTask(for:)` never observes a hole between spawn and registration.
    func spawnBackgroundRunLaunch(taskID: Int, claim: RunStartClaim) {
        let launch = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.backgroundRunLaunches.removeValue(forKey: taskID)
                self.releaseRunStart(taskID: taskID, claim: claim)
                #if DEBUG
                // Attempted HERE and not at the end of `launchRun`: this is the one
                // launch a submit owns, so another task's concurrent run start
                // cannot close the submit's measurement early and mis-attribute it.
                // A no-op once the engine started — `markAwaitingStream` holds the line
                // open for the first stream frame — so what this actually closes is the
                // launches that ended WITHOUT one: refused, aborted, team generation.
                SubmitLatencyProbe.end()
                #endif
            }
            await self.launchRun(taskID: taskID, claim: claim)
        }
        backgroundRunLaunches[taskID] = launch
    }

    /// The in-flight background run launch for a task, if there is one.
    ///
    /// `nil` for an inline `startRun` — there the caller's own `await` IS the join —
    /// and `nil` once the launch has finished. Tests and headless runs drain it so
    /// they don't race the engine start that the create path deliberately backgrounds.
    func runStartTask(for taskID: Int) -> Task<Void, Never>? {
        backgroundRunLaunches[taskID]
    }

    /// Cancels the background launch for one task, if there is one.
    ///
    /// Cancel only — the registry entry and the run-start claim are owned by the launch's
    /// own `defer`. Removing the entry here as well would race a launch spawned for the
    /// same id in between and drop the NEW handle, leaving it unjoinable.
    ///
    /// Called by `abortRunStart` alone, beside the generation it moves — the refusal
    /// `runLaunchIsStillWanted` reads after each suspension of `launchRun`.
    func cancelRunStartLaunch(taskID: Int) {
        backgroundRunLaunches[taskID]?.cancel()
    }

    /// Cancels every in-flight launch and waits for them to unwind.
    ///
    /// Called from test teardown, and deliberately from NOWHERE in production — including the
    /// work-folder switch, which cancels but does not wait. That is a decision rather than an
    /// omission: the launch is suspended inside a `Task.detached` scan, and a detached task
    /// does NOT inherit its parent's cancellation, so draining at the switch would block it
    /// for the remainder of the very scan this split moved off the submit path. The launch's
    /// re-checks (`runLaunchIsStillWanted`) already make the switch SAFE — the boundary ends the
    /// claim's lifecycle and moves its generation, and either refuses it; the drain only adds
    /// DETERMINISM — which a teardown needs and a user waiting on a folder does not.
    ///
    /// Re-reads the registry each pass instead of snapshotting it: a launch that is
    /// spawned while an earlier one is being awaited would not be in the snapshot, and
    /// draining is precisely the promise that none is left.
    func drainRunStartLaunches() async {
        while let (_, launch) = backgroundRunLaunches.first {
            launch.cancel()
            await launch.value
        }
    }

    /// Why `task` stands paused, as an external agent is told it (`AutovisorPauseReason.resolve`)
    /// — `nil` when it is not paused. The run's record, joined by the engine's live
    /// iteration-limit flag; the event feed and `task_status` both read it here.
    func autovisorPauseReason(of task: NTMSTask) -> AutovisorPauseReason? {
        AutovisorPauseReason.resolve(
            run: task.runs.last,
            taskStatus: task.status,
            isPaused: task.derivedStatusFromActiveRun() == .paused,
            liveIterationLimitPause: taskEngines[task.id]?.pausedIterationLimit != nil
        )
    }

    /// Whether task `taskID` stands paused by the person's Pause pressed in the app. An automated
    /// Supervisor's message, answer or role decision does not lift it: it lands and waits, and the
    /// task stays paused until the person resumes it. The verbs that resume on purpose —
    /// `control_task resume`, `control_task start` (a new run leaves the paused one behind) and
    /// `manage_role correct` — are refused it since 2026-11-12, for the built-in Autovisor and an
    /// external agent alike (`AutovisorReply.pausedByThePerson`, D-M18); until then
    /// `HostedMCPInstructions` ("by_person, do not resume") was the whole gate. The one predicate
    /// is what keeps a message, an answer, a decision and a resume agreeing on whose pause it is.
    /// Until 2026-11-09 three paths lifted it as a
    /// side effect — `message_task`, an answer into the paused step, and the message queue's
    /// backstop — so the person's Pause held until the agent's next message.
    ///
    /// The built-in Autovisor's own Pause is not the person's: its message or answer resumes what
    /// it paused, as before. On the wire both read `by_person` — an external agent cannot tell
    /// them apart, and owns neither task.
    ///
    /// The engine's own state counts beside the derived status: a delegating task's Pause leaves
    /// the step suspended on `delegate_to_team` running (`pauseRun` skips it), so the task derives
    /// `.running` while its engine stands paused — and that Pause is the person's too.
    ///
    /// A top-level task's only: a delegated child is paused and resumed by the role that
    /// delegated it (pause-and-decide), whoever paused that role's own task.
    func isPausedInTheApp(taskID: Int) -> Bool {
        guard let task = loadedTask(taskID) else { return false }
        return isPausedInTheApp(task)
    }

    /// `isPausedInTheApp(taskID:)` of a task already in hand — one a reader hydrated rather than
    /// loaded — with this process's engine for it.
    func isPausedInTheApp(_ task: NTMSTask) -> Bool {
        AutovisorPauseReason.isThePersons(
            task: task,
            enginePaused: taskEngines[task.id]?.state == .paused,
            liveIterationLimitPause: taskEngines[task.id]?.pausedIterationLimit != nil)
    }

    /// Pauses a task and reports whether it is ACTUALLY stopped afterwards.
    ///
    /// The Bool exists because every caller had to assume the pause took. `pauseRun` used to
    /// return `Void` with its last act an optional chain (`taskEngines[taskID]?.pause()`), so on
    /// an engineless task the Autovisor's `control_task pause` reported success, the engine
    /// mirror stayed non-`.paused`, and `manage_role correct` then refused with "use
    /// control_task pause" — two plausible instructions pointing at each other, re-run every
    /// manager pass.
    ///
    /// The verdict is about the PARENT only; the children's verdicts in the cascade are
    /// discarded, because a caller asked about this task.
    ///
    /// The Pause belongs to the folder described when it began, and asks that lifecycle after
    /// every suspension of its cascade: each step's cancellation awaits its handler (seconds) and
    /// each `pauseStep` awaits a write, and a folder transition that began meanwhile leaves the
    /// task id — and every step id, a role id — naming the next folder's task, whose steps the
    /// loop would then cancel and pause and whose engine mirror it would re-derive. Begun while a
    /// transition is under way, it pauses nothing: the boundary has already stopped every engine
    /// and run start of the folder being left.
    @discardableResult
    func pauseRun(taskID: Int) async -> Bool {
        await pauseRun(taskID: taskID, by: .person)
    }

    /// A Pause somebody asked for — the person, the built-in Autovisor or an external agent —
    /// recorded on the run as `.requested` with its requester (`Run.pauseRequestedBy`) and as a
    /// timeline event, so the agent is told whose pause it is (`AutovisorPauseReason`).
    @discardableResult
    func pauseRun(taskID: Int, by requester: ControlActor) async -> Bool {
        await pauseRun(taskID: taskID, cause: .requested, requestedBy: requester)
    }

    /// `pauseRun(taskID:)` with the reason recorded on the run (`Run.pauseCause`): `.requested`
    /// for a Pause somebody asked for (`requestedBy`), `.runTimedOut` from the run-timeout
    /// watchdog, which nobody asked for.
    @discardableResult
    func pauseRun(taskID: Int, cause: Run.PauseCause, requestedBy requester: ControlActor? = nil) async -> Bool {
        let lifecycle = currentFolderLifecycle
        guard isCurrentFolderLifecycle(lifecycle) else { return false }
        // Captured BEFORE the cascade, because the cascade is what clears it: an
        // aborted start leaves no engine behind, so asking the engine mirror
        // afterwards would report a successful Pause as a failure. A predicate that
        // judges an operation by state the operation legitimately does not produce is
        // wrong in one direction only, and this is that direction (CLAUDE.md #130):
        // pre-fix, Pause pressed during `Initializing…` really did stop the run and
        // still told the Autovisor's `control_task pause` — and the UI — that it had not.
        let abortedAnInitialization = engineState.isInitializingRun(taskID)
        await pauseRun(
            taskID: taskID, visited: [], lifecycle: lifecycle, cause: cause, requestedBy: requester,
            stopsTheTree: false)
        guard isCurrentFolderLifecycle(lifecycle) else { return false }
        return taskEngineStates[taskID] == .paused || abortedAnInitialization
    }

    /// Internal recursive variant with a visited-set cycle guard. A
    /// corrupted `tasks_index.json` could in principle express a self-cycle
    /// (`childTaskIDs(parent) ⊇ parent`); without the guard the recursion
    /// would stack-overflow. `descendantIDs` already caps via
    /// `treeTraversalSafetyCap`, but `childTaskIDs` is a flat one-level
    /// lookup that the recursion drives — we cap here independently.
    ///
    /// `stopsTheTree`: the Pause stopped something higher in the delegation tree, so it is the
    /// later click for this child too, whatever it finds here (see `pauseEpochs`).
    private func pauseRun(
        taskID: Int, visited: Set<Int>, lifecycle: WorkFolderLifecycle, cause: Run.PauseCause,
        requestedBy requester: ControlActor?, stopsTheTree: Bool
    ) async {
        guard !visited.contains(taskID) else { return }
        let nextVisited = visited.union([taskID])
        let stopsSomething = interruptsAResume(taskID: taskID) || pauseWouldStopSomething(taskID: taskID)
        let supersedesResumes = stopsTheTree || stopsSomething
        let effectiveRequester = cause == .requested ? requester : nil
        guard await preparePauseStop(
            taskID: taskID, cause: cause, requester: effectiveRequester,
            stopsSomething: stopsSomething, supersedesResumes: supersedesResumes, within: lifecycle
        ) else { return }
        cancelTeamGeneration(taskID: taskID)
        abortRunStart(taskID: taskID)
        guard await pauseDelegatedChildren(
            of: taskID, visited: nextVisited, lifecycle: lifecycle,
            requester: effectiveRequester, stopsTheTree: supersedesResumes
        ) else { return }
        guard await pauseActiveSteps(taskID: taskID, within: lifecycle) else { return }
        taskEngines[taskID]?.pause()
        if let task = loadedTask(taskID) {
            syncEngineStateFromRun(taskID: taskID, task: task)
        }
    }

    private func preparePauseStop(
        taskID: Int,
        cause: Run.PauseCause,
        requester: ControlActor?,
        stopsSomething: Bool,
        supersedesResumes: Bool,
        within lifecycle: WorkFolderLifecycle
    ) async -> Bool {
        if supersedesResumes { pauseEpochs[taskID, default: 0] += 1 }
        if stopsSomething {
            taskEngines[taskID]?.pausedIterationLimit = nil
            await recordPauseCauseIfNeeded(
                taskID: taskID, cause: cause, requester: requester
            )
            guard isCurrentFolderLifecycle(lifecycle) else { return false }
        }
        return true
    }

    private func recordPauseCauseIfNeeded(
        taskID: Int, cause: Run.PauseCause, requester: ControlActor?
    ) async {
        guard let run = loadedTask(taskID)?.runs.last,
              !Self.keepsThePersonsPause(of: run, against: requester),
              run.pauseCause != cause || run.pauseRequestedBy != requester || requester != nil else { return }
        await mutateTask(taskID: taskID) { task in
            guard let last = task.runs.indices.last else { return }
            task.runs[last].pauseCause = cause
            task.runs[last].pauseRequestedBy = requester
            if let requester {
                task.runs[last].supervisorEvents.append(SupervisorTimelineEvent(kind: .runPaused, by: requester))
            }
        }
    }

    private func pauseDelegatedChildren(
        of taskID: Int, visited: Set<Int>, lifecycle: WorkFolderLifecycle,
        requester: ControlActor?, stopsTheTree: Bool
    ) async -> Bool {
        for childID in childTaskIDs(of: taskID) {
            await pauseRun(
                taskID: childID, visited: visited, lifecycle: lifecycle,
                cause: .requested, requestedBy: requester, stopsTheTree: stopsTheTree
            )
            guard isCurrentFolderLifecycle(lifecycle) else { return false }
        }
        return true
    }

    private func pauseActiveSteps(taskID: Int, within lifecycle: WorkFolderLifecycle) async -> Bool {
        guard let run = loadedTask(taskID)?.runs.last else {
            llmExecutionService.cancelExecutions(forTaskID: taskID)
            return true
        }
        for step in run.steps {
            if let childID = step.activeDelegationChildID, completionAwaiter.hasWaiters(for: childID) { continue }
            await llmExecutionService.cancelStepExecution(stepID: step.id, taskID: taskID)
            guard isCurrentFolderLifecycle(lifecycle) else { return false }
            if step.status == .running || step.status == .needsSupervisorInput {
                await pauseStep(stepID: step.id, taskID: taskID)
                guard isCurrentFolderLifecycle(lifecycle) else { return false }
            }
        }
        return true
    }

    /// Whether `run`'s standing requested Pause is the person's and `requester` is automated — a
    /// Pause that must not be re-attributed (see `pauseRun`). A requested Pause recorded before
    /// the requester was (`nil`) is the person's.
    nonisolated static func keepsThePersonsPause(of run: Run, against requester: ControlActor?) -> Bool {
        guard let requester, requester.isAutomated, run.pauseCause == .requested else { return false }
        return (run.pauseRequestedBy ?? .person) == .person
    }

    /// Whether a Resume that lifted this task's pause is still under way — recorded, but not yet
    /// done restarting. The task no longer stands paused then: its cause reads `.resumed`, the
    /// agent may have been told `resumed`, and the steps still parked are the ones the Resume is
    /// about to restart. A Pause there stops the Resume, so it is the later click and stands
    /// like any Pause that stops something (`pauseEpochs`), though it parks no step itself. Until
    /// the review of 2026-11-13 it read "the run stands paused", stopped nothing, and the Resume
    /// went on: the click lost, and an agent's `control_task pause` answered `paused` — or
    /// `already paused`, engineless — for a task about to run (D-M18).
    func interruptsAResume(taskID: Int) -> Bool {
        resumesLiftingAPause[taskID, default: 0] > 0
    }

    /// Whether a Pause of this task would stop anything — what the private `pauseRun` acts on:
    /// a team generation it cancels, a run start it aborts, an engine `TeamEngine.pause()` moves
    /// to `.paused`, or a step it parks. False means the run already stands paused (or never
    /// ran), so that Pause leaves the run's `pauseCause` to the pause that stands.
    private func pauseWouldStopSomething(taskID: Int) -> Bool {
        if isGeneratingTeam(taskID: taskID) || engineState.isInitializingRun(taskID) { return true }
        if taskEngines[taskID]?.isPausable == true { return true }
        guard let run = loadedTask(taskID)?.runs.last else { return false }
        return run.steps.contains { $0.status == .running || $0.status == .needsSupervisorInput }
    }

    /// True iff the task's latest run has a step whose `delegate_to_team` handler is
    /// suspended RIGHT NOW awaiting a child task.
    ///
    /// Renamed from `stepHasActiveDelegation` (2026-08-25). The old name is what made a
    /// durable marker read as an answer to a liveness question: it claimed "live handler"
    /// in its doc comment while testing a field that outlives the process (#79 — a name
    /// or comment that misdescribes the mechanism is what hides it). `hasWaiters` is the
    /// process-lifetime fact, and it is the one `resumeRun`'s short-circuit needs: the
    /// short-circuit exists so a second `runStep` does not land on top of a suspended one.
    private func stepHasSuspendedDelegationHandler(taskID: Int) -> Bool {
        guard let task = loadedTask(taskID),
              let run = task.runs.last
        else { return false }
        return run.steps.contains {
            guard let childID = $0.activeDelegationChildID else { return false }
            return completionAwaiter.hasWaiters(for: childID)
        }
    }

    /// Resumes a task's run: restarts its interrupted steps and wakes (or creates) its engine.
    ///
    /// The resume belongs to the folder described when it began, and asks that lifecycle before
    /// each of its writes, each `runStep`, the team-generation re-entry and the engine it
    /// creates — after every suspension, since each write and each step start awaits. Every
    /// caller reaches it this way — the Resume button, the queue's wake, `answerSupervisorQuestion`,
    /// `control_task resume`, a delegation's resume — and none of them could stop a resume that
    /// was already running: one begun while the next folder was read restarted the folder being
    /// left's steps and created an engine after the boundary had stopped every engine, which then
    /// resolved its task id against the next folder's task of the same number.
    func resumeRun(taskID: Int) async {
        await resumeRun(taskID: taskID, by: .person)
    }

    /// A Resume `actor` asked for. When it lifts a pause it says so before it restarts anything:
    /// a `runResumed` timeline event on the run, and the event feed's `resumed` with the actor,
    /// which the agent that resumed it is not told back (`ControlActor.isExternalAgent`).
    func resumeRun(taskID: Int, by actor: ControlActor) async {
        let lifecycle = currentFolderLifecycle
        await resumeRun(taskID: taskID, visited: [], lifecycle: lifecycle, by: actor)
    }

    /// Internal recursive variant with a visited-set cycle guard, mirroring
    /// `pauseRun(taskID:visited:lifecycle:)`.
    private func resumeRun(taskID: Int, visited: Set<Int>, lifecycle: WorkFolderLifecycle, by actor: ControlActor) async {
        guard !visited.contains(taskID),
              isCurrentFolderLifecycle(lifecycle),
              !isDormantAutovisorManagerTask(taskID) else { return }
        var nextVisited = visited
        nextVisited.insert(taskID)
        let pauseEpoch = pauseEpochs[taskID, default: 0]
        await ensureTaskLoaded(taskID)
        guard resumeIsStillWanted(taskID: taskID, lifecycle: lifecycle, pauseEpoch: pauseEpoch),
              !isDormantAutovisorManagerTask(taskID),
              let task = loadedTask(taskID), let run = task.runs.last, task.closedAt == nil else { return }

        var remainingDirectStarts = configuration.roleConcurrencyMode.maxConcurrentRoles.map { max(1, $0) }
        let liftsAPause = autovisorPauseReason(of: task) != nil
        if liftsAPause { resumesLiftingAPause[taskID, default: 0] += 1 }
        defer { finishResumeLiftingPause(taskID: taskID, liftsAPause: liftsAPause) }

        guard await clearResumePauseLatchIfNeeded(
            task: task, taskID: taskID, liftsAPause: liftsAPause, by: actor,
            lifecycle: lifecycle, pauseEpoch: pauseEpoch
        ) else { return }
        guard await resumeDelegatedChildren(
            of: taskID, visited: nextVisited, by: actor, lifecycle: lifecycle, pauseEpoch: pauseEpoch
        ) else { return }
        if needsTeamGeneration(taskID: taskID) {
            spawnTeamGeneration(taskID: taskID, clearingPriorSteps: true)
            return
        }
        guard await restartStepsForResume(
            taskID: taskID, run: run, remainingDirectStarts: &remainingDirectStarts,
            lifecycle: lifecycle, pauseEpoch: pauseEpoch
        ) else { return }
        startOrResumeTaskEngine(taskID)
    }

    private func restartStepsForResume(
        taskID: Int,
        run: Run,
        remainingDirectStarts: inout Int?,
        lifecycle: WorkFolderLifecycle,
        pauseEpoch: Int
    ) async -> Bool {
        guard await reviveFailedStepsForResume(
            taskID: taskID, remainingDirectStarts: &remainingDirectStarts,
            lifecycle: lifecycle, pauseEpoch: pauseEpoch
        ) else { return false }
        if stepHasSuspendedDelegationHandler(taskID: taskID) {
            return true
        }
        guard await restorePendingSupervisorQuestions(
            taskID: taskID, run: run, lifecycle: lifecycle, pauseEpoch: pauseEpoch
        ) else { return false }
        guard await restartAnsweredStepsForResume(
            taskID: taskID, run: run, remainingDirectStarts: &remainingDirectStarts,
            lifecycle: lifecycle, pauseEpoch: pauseEpoch
        ) else { return false }
        guard let updatedRun = loadedTask(taskID)?.runs.last else { return false }
        return await restartInterruptedStepsForResume(
            taskID: taskID, updatedRun: updatedRun, remainingDirectStarts: &remainingDirectStarts,
            lifecycle: lifecycle, pauseEpoch: pauseEpoch
        )
    }

    private func finishResumeLiftingPause(taskID: Int, liftsAPause: Bool) {
        guard liftsAPause else { return }
        let remaining = resumesLiftingAPause[taskID, default: 1] - 1
        resumesLiftingAPause[taskID] = remaining > 0 ? remaining : nil
    }

    private static func claimDirectStartSlot(_ remainingDirectStarts: inout Int?) -> Bool {
        guard let remaining = remainingDirectStarts else { return true }
        guard remaining > 0 else { return false }
        remainingDirectStarts = remaining - 1
        return true
    }

    private func startOrResumeTaskEngine(_ taskID: Int) {
        let engine = engineForTask(taskID)
        if engine.state == .pending {
            engine.start()
        } else {
            engine.resume()
        }
    }

    private func clearResumePauseLatchIfNeeded(
        task: NTMSTask, taskID: Int, liftsAPause: Bool, by actor: ControlActor,
        lifecycle: WorkFolderLifecycle, pauseEpoch: Int
    ) async -> Bool {
        guard task.status == .paused || liftsAPause else { return true }
        await mutateTask(taskID: taskID) { task in
            task.clearRecoveryPauseLatch()
            guard liftsAPause, let last = task.runs.indices.last else { return }
            task.runs[last].supervisorEvents.append(SupervisorTimelineEvent(kind: .runResumed, by: actor))
            task.runs[last].pauseCause = .resumed
            task.runs[last].pauseRequestedBy = nil
        }
        guard resumeIsStillWanted(taskID: taskID, lifecycle: lifecycle, pauseEpoch: pauseEpoch) else { return false }
        if liftsAPause, task.parentTaskID == nil {
            autovisorEventFeed.recordResumed(taskID: taskID, by: actor)
        }
        return true
    }

    private func resumeDelegatedChildren(
        of taskID: Int, visited: Set<Int>, by actor: ControlActor,
        lifecycle: WorkFolderLifecycle, pauseEpoch: Int
    ) async -> Bool {
        for childID in childTaskIDs(of: taskID) where completionAwaiter.hasWaiters(for: childID) {
            await resumeRun(taskID: childID, visited: visited, lifecycle: lifecycle, by: actor)
            guard resumeIsStillWanted(taskID: taskID, lifecycle: lifecycle, pauseEpoch: pauseEpoch) else { return false }
        }
        return true
    }

    private func reviveFailedStepsForResume(
        taskID: Int, remainingDirectStarts: inout Int?,
        lifecycle: WorkFolderLifecycle, pauseEpoch: Int
    ) async -> Bool {
        guard let failedRun = loadedTask(taskID)?.runs.last else { return true }
        for step in failedRun.steps where step.status == .failed && step.activeDelegationChildID == nil {
            let roleID = step.effectiveRoleID
            let roleStatus = failedRun.roleStatuses[roleID]
            guard roleStatus == .failed || roleStatus == .working else { continue }
            guard await reviveSingleFailedStep(
                taskID: taskID, stepID: step.id, roleID: roleID,
                lifecycle: lifecycle, pauseEpoch: pauseEpoch
            ) else { return false }
            guard loadedTask(taskID)?.runs.last?.roleStatuses[roleID] == .working,
                  Self.claimDirectStartSlot(&remainingDirectStarts) else { continue }
            await runStep(stepID: step.id, taskID: taskID, within: lifecycle)
            guard resumeIsStillWanted(taskID: taskID, lifecycle: lifecycle, pauseEpoch: pauseEpoch) else { return false }
        }
        return true
    }

    private func reviveSingleFailedStep(
        taskID: Int, stepID: String, roleID: String,
        lifecycle: WorkFolderLifecycle, pauseEpoch: Int
    ) async -> Bool {
        await mutateTask(taskID: taskID) { task in
            guard let ri = task.runs.indices.last,
                  let si = task.runs[ri].steps.firstIndex(
                      where: { $0.id == stepID && $0.status == .failed }
                  )
            else { return }
            task.runs[ri].steps[si].status = .paused
            task.runs[ri].steps[si].completedAt = nil
            task.runs[ri].roleStatuses[roleID] = .working
            task.runs[ri].updatedAt = MonotonicClock.shared.now()
        }
        guard resumeIsStillWanted(taskID: taskID, lifecycle: lifecycle, pauseEpoch: pauseEpoch) else { return false }
        let post = loadedTask(taskID)?.runs.last
        guard post?.steps.first(where: { $0.id == stepID })?.status == .paused,
              post?.roleStatuses[roleID] == .working else {
            lastErrorMessage = "Couldn't revive failed step after retry: task state changed concurrently"
            return true
        }
        retireRoleBannerDismissals(taskID: taskID, roleIDs: [roleID])
        return true
    }

    private func restorePendingSupervisorQuestions(
        taskID: Int, run: Run, lifecycle: WorkFolderLifecycle, pauseEpoch: Int
    ) async -> Bool {
        for step in run.steps where step.status == .paused && step.needsSupervisorInput && step.effectiveSupervisorAnswer == nil {
            let roleID = step.effectiveRoleID
            await mutateTask(taskID: taskID) { task in
                guard let location = task.locateStepInLatestRun(stepID: step.id) else { return }
                task.runs[location.runIndex].steps[location.stepIndex].status = .needsSupervisorInput
                task.runs[location.runIndex].steps[location.stepIndex].updatedAt = MonotonicClock.shared.now()
            }
            guard resumeIsStillWanted(taskID: taskID, lifecycle: lifecycle, pauseEpoch: pauseEpoch) else { return false }
            if run.roleStatuses[roleID] != .working {
                await setLatestRunRoleWorking(taskID: taskID, roleID: roleID)
                guard resumeIsStillWanted(taskID: taskID, lifecycle: lifecycle, pauseEpoch: pauseEpoch) else { return false }
            }
        }
        return true
    }

    private func restartAnsweredStepsForResume(
        taskID: Int, run: Run, remainingDirectStarts: inout Int?,
        lifecycle: WorkFolderLifecycle, pauseEpoch: Int
    ) async -> Bool {
        for step in run.steps where Self.isAnsweredResumableStep(step) {
            let roleID = step.effectiveRoleID
            guard let proceed = await ensureAnsweredRoleWorking(
                taskID: taskID, roleID: roleID, roleStatus: run.roleStatuses[roleID],
                lifecycle: lifecycle, pauseEpoch: pauseEpoch
            ) else { return false }
            guard proceed, Self.claimDirectStartSlot(&remainingDirectStarts) else { continue }
            await runStep(stepID: step.id, taskID: taskID, within: lifecycle)
            guard resumeIsStillWanted(taskID: taskID, lifecycle: lifecycle, pauseEpoch: pauseEpoch) else { return false }
        }
        return true
    }

    private static func isAnsweredResumableStep(_ step: StepExecution) -> Bool {
        (step.status == .paused || step.status == .pending) && step.effectiveSupervisorAnswer != nil
    }

    private func ensureAnsweredRoleWorking(
        taskID: Int,
        roleID: String,
        roleStatus: RoleExecutionStatus?,
        lifecycle: WorkFolderLifecycle,
        pauseEpoch: Int
    ) async -> Bool? {
        guard roleStatus == .idle || roleStatus == .working || roleStatus == .ready else { return false }
        guard roleStatus != .working else { return true }
        await setLatestRunRoleWorking(taskID: taskID, roleID: roleID)
        guard resumeIsStillWanted(taskID: taskID, lifecycle: lifecycle, pauseEpoch: pauseEpoch) else { return nil }
        guard loadedTask(taskID)?.runs.last?.roleStatuses[roleID] == .working else {
            lastErrorMessage = "Couldn't restart role after restart: task state changed concurrently"
            return false
        }
        return true
    }

    private func restartInterruptedStepsForResume(
        taskID: Int, updatedRun: Run, remainingDirectStarts: inout Int?,
        lifecycle: WorkFolderLifecycle, pauseEpoch: Int
    ) async -> Bool {
        for step in updatedRun.steps where step.status == .paused {
            let roleID = step.effectiveRoleID
            let roleStatus = updatedRun.roleStatuses[roleID]
            guard let needsWorkingWrite = Self.interruptedStepWorkingTransition(step, roleStatus: roleStatus) else {
                continue
            }
            if needsWorkingWrite {
                await setLatestRunRoleWorking(taskID: taskID, roleID: roleID)
                guard resumeIsStillWanted(taskID: taskID, lifecycle: lifecycle, pauseEpoch: pauseEpoch) else { return false }
            }
            guard Self.claimDirectStartSlot(&remainingDirectStarts) else { continue }
            await runStep(stepID: step.id, taskID: taskID, within: lifecycle)
            guard resumeIsStillWanted(taskID: taskID, lifecycle: lifecycle, pauseEpoch: pauseEpoch) else { return false }
        }
        return true
    }

    private static func interruptedStepWorkingTransition(
        _ step: StepExecution,
        roleStatus: RoleExecutionStatus?
    ) -> Bool? {
        if roleStatus == .working { return false }
        if roleStatus == .idle, (!step.messages.isEmpty || !step.llmConversation.isEmpty) { return true }
        return nil
    }

    private func setLatestRunRoleWorking(taskID: Int, roleID: String) async {
        await mutateTask(taskID: taskID) { task in
            guard let ri = task.runs.indices.last else { return }
            task.runs[ri].roleStatuses[roleID] = .working
            task.runs[ri].updatedAt = MonotonicClock.shared.now()
        }
    }

    /// Whether a Resume of `taskID` begun at `pauseEpoch` in `lifecycle` may still restart
    /// anything — asked after each of its suspensions, beside the folder lifecycle.
    ///
    /// A Pause that stopped something since the Resume began is the later click, and it stands
    /// (`pauseEpochs`, bumped by `pauseRun`). The Resume records itself, then suspends on that
    /// record's write, on each child resume and on each step start; where the steps were not
    /// parked when it began — the engine's iteration-limit pause, a delegating task's step still
    /// awaiting its child — a Pause pressed in that window parked them, and the Resume then found
    /// them `.paused` and restarted exactly those: the person's last click lost, the task running,
    /// and the agent told `paused` and then `resumed` (D-M18, measured 2026-11-13). Past such a
    /// Pause the Resume stops where it is and tells the feed nothing more; the timeline keeps both,
    /// in the order they landed.
    private func resumeIsStillWanted(taskID: Int, lifecycle: WorkFolderLifecycle, pauseEpoch: Int) -> Bool {
        isCurrentFolderLifecycle(lifecycle) && pauseEpochs[taskID, default: 0] == pauseEpoch
    }

    func restartRun(taskID: Int) async {
        let lifecycle = currentFolderLifecycle
        guard isCurrentFolderLifecycle(lifecycle) else { return }
        switch taskEngineStates[taskID] {
        case .running, .needsSupervisorInput, .needsAcceptance:
            await pauseRun(taskID: taskID)
        default:
            break
        }
        guard isCurrentFolderLifecycle(lifecycle) else { return }
        await startRun(taskID: taskID)
    }

}
