import Foundation

/// Typed result of a work-folder-context generation pass. Lets the caller
/// route the generic "no usable context" info banner ONLY to a genuinely-empty
/// model response, while a real failure (e.g. a context-window overflow)
/// surfaces its own message. Defined next to its single consumer.
nonisolated enum WorkFolderContextGenerationOutcome: Equatable {
    case success(String)
    case emptyOutput
    case cancelled
    case failure(String)
}

/// One folder lifecycle — an open, from its first line, or an action that began while a folder
/// was open — as the steps after its suspensions ask about it
/// (`NTMSOrchestrator.folderLifecycleStillCurrent`). Captured ONCE, by whoever owns the
/// lifecycle — `openWorkFolder` at its start (its own, new generation), any other action at its
/// own entry (`currentFolderLifecycle`: the folder the process describes) — and handed to every
/// helper that checks after a suspension; no helper takes the current one as its own baseline. A
/// helper entered after a later open began would otherwise ask about THAT open, and every check
/// of it would pass.
nonisolated struct WorkFolderLifecycle: Hashable, Sendable {
    /// The `NTMSOrchestrator.workFolderOpenGeneration` of the open this lifecycle belongs to.
    let generation: Int
}

/// The points after a suspension where a folder lifecycle asks whether it is still the current
/// one (`NTMSOrchestrator.folderLifecycleStillCurrent`), each named for the step it is about to
/// run. Production reads none of these names: they are the documented test seam
/// `NTMSOrchestrator._testWorkFolderOpenGate` holds a lifecycle at — the `_testRunLaunchGate`
/// precedent — so `WorkFolderOpenSupersessionTests` can start a later open while an earlier one
/// is suspended at exactly one of them. The first eleven are `openWorkFolder`'s own and the
/// helpers that also run outside an open (the scheduler, the search index, the Autovisor's
/// pass); the rest are the Autovisor chain's (`ensureAutovisorTask` and what it calls).
///
/// A hold at a check stands for a suspension right before it, so the check reads everything —
/// its lifecycle argument included — AFTER the hold returns: the argument is an autoclosure,
/// evaluated once the gate lets the lifecycle go. A hold at a check followed by a later open that
/// commits therefore shows which lifecycle the check is asked about: a check asked with
/// `currentFolderLifecycle` instead of its own would then answer for the later open and go on.
nonisolated enum WorkFolderOpenStep: Sendable {
    case delegationHistory
    case staleStatusSweep
    case automationScheduler
    /// `startAutomationScheduler`: its reconcile done, before its poll loop starts.
    case automationLoop
    case autovisorTeam
    case autovisorTask
    case autovisorPass
    case sleepTimer
    case searchIndexInstall
    case mcpServers
    case restoreTarget
    /// `ensureAutovisorTask`: the existing manager loaded, before its recurrence is re-enabled.
    case autovisorManagerRecurrence
    /// `ensureAutovisorTask`: before the Autovisor team is synced to its template.
    case autovisorTeamSync
    /// `ensureAutovisorTask`: before the goal and memory defaults are seeded.
    case autovisorDefaults
    /// `seedAutovisorDefaultsAndSyncBrief`: the defaults written, before the brief is synced.
    case autovisorBrief
    /// `syncAutovisorGoalToManagerBrief`: before the manager is loaded to take the brief.
    case autovisorBriefLoad
    /// `syncAutovisorGoalToManagerBrief`: the manager loaded, before its brief is written.
    case autovisorBriefWrite
    /// `createAutovisorTask`: the team ensured, before the manager task is created.
    case autovisorTaskCreate
    /// `createAutovisorTask`: the task created and its id pinned — in one synchronous stretch —
    /// before it is loaded.
    case autovisorTaskLoad
    /// `createAutovisorTask`: the task loaded, before its review recurrence is seeded.
    case autovisorTaskRecurrence
}

/// Work folder lifecycle: open/close folders, update settings, manage teams and tools.
extension NTMSOrchestrator {

    /// The folder lifecycle an action beginning NOW belongs to — captured once, at the start of
    /// whatever owns it (`WorkFolderLifecycle`): the lifecycle of the open that COMMITTED the
    /// folder the process describes (`committedWorkFolderGeneration`), never merely the latest
    /// open's. While a later open is between its first line and its commit the process still
    /// describes the folder being left — its URL, its snapshot — so an action beginning then acts
    /// on that folder, whose lifecycle has already ended: its first check stops it. Until
    /// 2026-10-28 this was the latest open's generation, so such an action held the NEXT
    /// folder's token while writing through the previous folder's URL and snapshot — every check
    /// passed, and a chain that straddled the commit wrote into both. An open names its own
    /// lifecycle — the new generation — at its first line.
    var currentFolderLifecycle: WorkFolderLifecycle {
        WorkFolderLifecycle(generation: committedWorkFolderGeneration)
    }

    /// Whether `lifecycle` — an open, or an action that captured `currentFolderLifecycle` when it
    /// began — may go on into `step`: no later open has started since. The ONE question every
    /// post-read step of an open, and every step of the Autovisor chain, asks after a suspension
    /// (CLAUDE.md #54 — re-check a stop condition after every suspension point), so a superseded
    /// open starts and writes nothing for its folder in the process that now belongs to another:
    /// no MCP connection, search index, scheduler, Autovisor pass or sleep timer, no banner of its
    /// own, no launch-time restore target, and no write through the folder that is now open.
    /// Until 2026-10-28 an open asked only after its read; resumed after a later open's
    /// teardown, it ran every one of those for the folder the person had left.
    ///
    /// A later open bumps the generation at its very start, before its teardown, so a `false`
    /// here also means that teardown has run or is running — anything this lifecycle started
    /// after it would outlive it.
    ///
    /// `step` is read by the DEBUG test seam alone (`WorkFolderOpenStep`), and the seam stands for
    /// a suspension right BEFORE the check — so the check reads everything after it: `lifecycle`
    /// is an autoclosure, evaluated once the gate returns (and once before, to tell the gate which
    /// lifecycle is asking). In a release build there is no gate and it is evaluated once, at the
    /// comparison — the same as a plain argument.
    func folderLifecycleStillCurrent(
        _ lifecycle: @autoclosure () -> WorkFolderLifecycle, into step: WorkFolderOpenStep
    ) async -> Bool {
        #if DEBUG
        if let gate = Self._testWorkFolderOpenGate { await gate(lifecycle(), step) }
        #endif
        return isCurrentFolderLifecycle(lifecycle())
    }

    /// No open has started since `lifecycle` began — the condition itself, spelled once: the read
    /// guard and the failure guard of `openWorkFolder` ask it directly, every step after a
    /// suspension through `folderLifecycleStillCurrent`.
    func isCurrentFolderLifecycle(_ lifecycle: WorkFolderLifecycle) -> Bool {
        lifecycle.generation == workFolderOpenGeneration
    }

    /// Whether a folder transition — an open, a close, a reset — is between its first line and
    /// its commit: the stretch in which the process still describes the folder being left while
    /// that folder's lifecycle is over. Nothing starts in that stretch (`claimRunStart` refuses),
    /// and the queued-message flush waits it out (`QuickCaptureController.tryFlushQueuedMessages`):
    /// whether the queue is still for the folder it names is the commit's decision.
    var isFolderTransitionInProgress: Bool {
        committedWorkFolderGeneration != workFolderOpenGeneration
    }

    /// The first, synchronous stretch of every folder transition — `openWorkFolder`,
    /// `closeProject`, `resetAllData`: it ends the lifecycle the process is in and returns the
    /// next one, before anything suspends. From here on every action that captured the ended
    /// lifecycle stops at its next check, nothing of the folder being left keeps running — its
    /// engines with their run starts and team generations, its poll loop, its step executions —
    /// and nothing new starts in it until the next open commits
    /// (`isFolderTransitionInProgress`).
    ///
    /// One function rather than the same lines at three call sites: while only `openWorkFolder`
    /// ended the lifecycle, `resetAllData` tore its folder down and deleted it with that folder's
    /// lifecycle still current and its poll loop still ticking.
    @discardableResult
    private func beginFolderTransition() -> WorkFolderLifecycle {
        workFolderOpenGeneration &+= 1
        let lifecycle = WorkFolderLifecycle(generation: workFolderOpenGeneration)
        stopAllEngines()
        stopAutomationScheduler()
        // Clear the previous folder's auto-off deadline BEFORE any new poll loop starts: its
        // first tick sleeps only until the next minute boundary and could fire
        // `evaluateAutovisorAutoDisable` with a stale (possibly expired) deadline against the
        // NEW folder's snapshot — spuriously disabling its Autovisor. Clear only —
        // `rearmAutovisorAutoDisable()` here would re-arm from the OLD folder's still-loaded
        // snapshot; the next open re-arms for its own folder after `ensureAutovisorTask()`.
        clearAutovisorAutoDisable()
        lastExternalAutovisorActivityAt = nil
        autovisorCreationLedger.resetForFolderTransition()
        autovisorEventFeed.disarmForFolderTransition()
        externalActivityLog.disarmForFolderTransition()
        // Drain the old folder's queued log lines and full-call files NOW: a reset deletes
        // `.nanoteams/` next, and a write landing after that recreated the tree it lives in —
        // the "reset" folder came back with the previous session's tail, bodies included.
        externalActivityLog.flush()
        externalAutovisorReadinessSignal.wakeAll(reason: .folderChanged)
        llmExecutionService.cancelAllExecutions()
        return lifecycle
    }

    // MARK: - Bootstrap

    /// Starts initial work-folder restoration in the background at orchestrator launch
    /// (when `hostedMCPEnvironment.allowAutoStart` is true) so the last work folder is
    /// already open even when NanoTeams starts or runs without a visible window (§11, Ш24).
    func startStartupBootstrapIfNeeded() {
        guard workFolderURL == nil,
              workFolderOpenGeneration == 0,
              bootstrapDefaultStorageTask == nil
        else { return }
        bootstrapDefaultStorageTask = Task { @MainActor [weak self] in
            defer { self?.bootstrapDefaultStorageTask = nil }
            await self?.performBootstrapDefaultStorageIfNeeded()
        }
    }

    /// Opens the last work folder (or default storage) if no project is loaded or opening.
    /// Idempotent across concurrent or sequential calls from orchestrator startup and `MainLayoutView`.
    func bootstrapDefaultStorageIfNeeded() async {
        if let inFlight = bootstrapDefaultStorageTask {
            await inFlight.value
            return
        }
        guard workFolderURL == nil, workFolderOpenGeneration == 0 else { return }
        let task = Task { @MainActor [weak self] in
            defer { self?.bootstrapDefaultStorageTask = nil }
            await self?.performBootstrapDefaultStorageIfNeeded()
        }
        bootstrapDefaultStorageTask = task
        await task.value
    }

    private func performBootstrapDefaultStorageIfNeeded() async {
        guard workFolderURL == nil, workFolderOpenGeneration == 0 else { return }
        // Try to restore last-opened folder first
        var unreachableRestoreTarget: String?
        if let path = configuration.lastOpenedWorkFolderPath {
            let url = URL(fileURLWithPath: path)
            var isDir: ObjCBool = false
            if fileManager.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
                await openWorkFolder(url)
                if holdsWorkFolderInstanceLock(for: url) {
                    try? repository.cleanupAllStagedDrafts(at: url)
                }
                return
            }
            // Only a folder that ACTUALLY opened is ever recorded here (see `openWorkFolder`),
            // so a stored path that no longer resolves is a real signal, not a stale guess:
            // an unmounted volume, an evicted iCloud folder, a project moved between launches.
            // Silently booting into Application Support instead made that indistinguishable
            // from data loss, and invited the user to start creating tasks in the wrong place.
            unreachableRestoreTarget = url.lastPathComponent
        }
        // Fall back to default storage
        let defaultURL = Self.defaultStorageURL
        try? fileManager.createDirectory(at: defaultURL, withIntermediateDirectories: true)
        await openWorkFolder(defaultURL)
        if holdsWorkFolderInstanceLock(for: defaultURL) {
            try? repository.cleanupAllStagedDrafts(at: defaultURL)
        }
        if let unreachableRestoreTarget {
            lastInfoMessage = "Couldn't reopen “\(unreachableRestoreTarget)” — it isn't where it "
                + "was. Using internal storage; reopen the folder once it's available."
        }
    }

    // MARK: - Open / Close

    func openWorkFolder(_ url: URL) async {
        // This open's own lifecycle — the new generation — and not `currentFolderLifecycle`.
        let lifecycle = beginFolderTransition()
        bundledUpdateReport = nil
        await tearDownSearchIndexCoordinator()
        await tearDownMCPServerManager()
        guard isCurrentFolderLifecycle(lifecycle) else { return }
        do {
            try takeWorkFolderInstanceLock(for: url)
            var snapshot = try await workFolderManagementService.openOrCreateWorkFolder(at: url)
            guard isCurrentFolderLifecycle(lifecycle) else { return }
            workFolderURL = url
            committedWorkFolderGeneration = lifecycle.generation
            recoverActiveTaskInOpeningSnapshot(&snapshot, at: url)
            let reopenedSameFolder = activateOpenedWorkFolder(snapshot, at: url)
            await refreshAgentInstructions()
            await refreshAgentSkills()
            guard await runPostOpenRecoveryAndScheduling(
                reopenedSameFolder: reopenedSameFolder, at: url, within: lifecycle
            ) else { return }
            await startOpenedFolderIntegrations(for: snapshot, at: url, within: lifecycle)
        } catch {
            handleOpenWorkFolderFailure(error, at: url, within: lifecycle)
        }
        await refreshOpenedFolderServices()
    }

    private func recoverActiveTaskInOpeningSnapshot(_ snapshot: inout WorkFolderContext, at url: URL) {
        guard var activeTask = snapshot.activeTask else { return }
        let team = TeamResolution.team(for: activeTask, in: snapshot.projection)
        guard StatusRecoveryService.recoverStaleStatuses(in: &activeTask, team: team) else { return }
        snapshot.activeTask = activeTask
        do {
            try repository.updateTaskOnly(at: url, task: activeTask)
        } catch {
            lastErrorMessage = "Couldn't save the recovered status for task "
                + "#\(activeTask.id): \(error.localizedDescription). In-memory state "
                + "may diverge from disk."
        }
        let refreshed = activeTask.toSummary()
        if let index = snapshot.tasksIndex.tasks.firstIndex(where: { $0.id == activeTask.id }) {
            snapshot.tasksIndex.tasks[index] = refreshed
        }
    }

    private func activateOpenedWorkFolder(_ snapshot: WorkFolderContext, at url: URL) -> Bool {
        let reopenedSameFolder = self.snapshot?.projection.id == snapshot.projection.id
        apply(snapshot, settings: .adopt)
        autovisorEventFeed.activateFolder(folderID: snapshot.projection.id)
        if hasRealWorkFolder {
            externalActivityLog.activateFolder(
                logURL: NTMSPaths(workFolderRoot: url).externalActivityLogJSONL
            )
            restoreExternalCreationWindow(workFolderRoot: url)
        }
        return reopenedSameFolder
    }

    private func runPostOpenRecoveryAndScheduling(
        reopenedSameFolder: Bool,
        at url: URL,
        within lifecycle: WorkFolderLifecycle
    ) async -> Bool {
        guard await folderLifecycleStillCurrent(lifecycle, into: .delegationHistory) else { return false }
        syncOpenedTaskEngineStates(reopenedSameFolder: reopenedSameFolder)
        await ensureDelegationDescendantsLoaded(of: self.activeTaskID)
        guard await folderLifecycleStillCurrent(lifecycle, into: .staleStatusSweep) else { return false }
        await recoverStaleStatusesAcrossIndex(folderURL: url, lifecycle: lifecycle)
        if reopenedSameFolder, isCurrentFolderLifecycle(lifecycle) {
            messageQueue.tryFlushQueuedMessages()
        }
        guard await folderLifecycleStillCurrent(lifecycle, into: .automationScheduler) else { return false }
        await startAutomationScheduler(lifecycle: lifecycle)
        guard await folderLifecycleStillCurrent(lifecycle, into: .autovisorTeam) else { return false }
        await ensureAutovisorTeam()
        guard await folderLifecycleStillCurrent(lifecycle, into: .autovisorTask) else { return false }
        await ensureAutovisorTask(lifecycle: lifecycle)
        return true
    }

    private func syncOpenedTaskEngineStates(reopenedSameFolder: Bool) {
        if let activeTask = self.activeTask {
            syncEngineStateFromRun(taskID: activeTask.id, task: activeTask)
        }
        guard reopenedSameFolder, let preservedTasks = self.snapshot?.loadedTasks else { return }
        for (taskID, task) in preservedTasks where taskID != self.activeTask?.id {
            syncEngineStateFromRun(taskID: taskID, task: task)
        }
    }

    private func startOpenedFolderIntegrations(
        for snapshot: WorkFolderContext,
        at url: URL,
        within lifecycle: WorkFolderLifecycle
    ) async {
        guard await folderLifecycleStillCurrent(lifecycle, into: .sleepTimer) else { return }
        rearmAutovisorAutoDisable()
        surfaceOpenedFolderBanners(for: snapshot, at: url)
        await setUpSearchIndexCoordinatorIfEnabled(lifecycle: lifecycle)
        guard await folderLifecycleStillCurrent(lifecycle, into: .mcpServers) else { return }
        await setUpMCPServerManager()
        guard await folderLifecycleStillCurrent(lifecycle, into: .restoreTarget) else { return }
        if hasRealWorkFolder {
            configuration.lastOpenedWorkFolderPath = url.path
        }
    }

    private func surfaceOpenedFolderBanners(for snapshot: WorkFolderContext, at url: URL) {
        bundledUpdateReport = snapshot.bundledUpdate
        if let message = snapshot.bundledUpdate?.bannerMessage {
            if snapshot.bundledUpdate?.bannerIsError == true {
                lastErrorMessage = message
            } else {
                lastInfoMessage = message
            }
        }
        if workFolderHold.lock(for: url)?.excludesOtherProcesses == false {
            lastInfoMessage = Self.folderWithoutAdvisoryLocksMessage
        }
    }

    private func handleOpenWorkFolderFailure(
        _ error: Error,
        at url: URL,
        within lifecycle: WorkFolderLifecycle
    ) {
        guard isCurrentFolderLifecycle(lifecycle) else { return }
        workFolderURL = url
        committedWorkFolderGeneration = lifecycle.generation
        self.lastErrorMessage = error.localizedDescription
        discardWorkFolderState()
    }

    private func refreshOpenedFolderServices() async {
        await refreshAgentInstructions()
        await refreshAgentSkills()
        await reconcileEmbeddingLifecycle()
        await adoptResidentReferencedModels()
        await reconcileAndReportResidency()
    }

    // MARK: - The folder's lock

    /// Takes `url`'s lock and lets go of the folder held so far. Called by an open only once it is
    /// still the current one, after its teardowns (`openWorkFolder`); by Reset All Data before it
    /// deletes anything; and by a folder reset after it, to keep its lock. A lock this orchestrator already holds on `url`'s lock file is kept, not
    /// let go and taken again — there is no instant in which another process could take it. A
    /// refusal records who holds the folder (`workFolderHeldByAnotherProcess`) and throws, holding
    /// nothing.
    func takeWorkFolderInstanceLock(for url: URL) throws {
        workFolderHeldByAnotherProcess = nil
        if let held = workFolderHold.lock(for: url), held.locksTheFileAtItsPath { return }
        releaseWorkFolderInstanceLock()
        do {
            workFolderHold.hold(try workFolderLocking.acquire(url), for: url)
        } catch let refusal as WorkFolderInstanceLock.AcquireError {
            if case .heldByAnotherProcess(let holder) = refusal {
                workFolderHeldByAnotherProcess = holder
            }
            throw refusal
        }
    }

    /// Gives the held folder's lock back. Who holds a refused folder stays recorded — that fact is
    /// about the folder, and the next open clears it.
    func releaseWorkFolderInstanceLock() {
        workFolderHold.release()
    }

    /// Whether this orchestrator holds the lock of the folder at `url` — what a write made outside
    /// an open's own sequence asks first (the staged-draft sweep after a launch-time open).
    func holdsWorkFolderInstanceLock(for url: URL) -> Bool {
        workFolderHold.holds(url)
    }

    /// What an open on a volume without advisory locks tells the person (D-M18 R6).
    static let folderWithoutAdvisoryLocksMessage = "This work folder is on a volume that doesn't "
        + "support file locks, so NanoTeams can't keep a second NanoTeams out of it. Don't open it "
        + "in another NanoTeams while it is open here."

    // MARK: - Stale Status Sweep

    /// Startup sweep: recovers stale "active-looking" statuses for every task in
    /// the index that has no live engine, then evicts what the UI doesn't need.
    /// Error banners are aggregated into ONE summary message (same pattern as
    /// `ensureDelegationDescendantsLoaded` — a serial loop without aggregation
    /// would silently show only the last failure). Per-iteration restores go to
    /// the banner value captured just before that iteration's calls (not a
    /// pre-loop snapshot), so a banner set by a concurrent path during an
    /// earlier iteration's awaits isn't destroyed.
    ///
    /// `lifecycle` is the open's, and the sweep asks it — not whether `workFolderURL` is still
    /// `folderURL` — before every persist-capable call, after every suspension before it seeds an
    /// engine state or evicts, and before its banner: the next open ends it at its first line and
    /// moves the URL only at its commit, and a reopen of the SAME folder never moves it at all. A
    /// sweep asking the URL went on recovering, loading and evicting through the next open's read
    /// — seeding engine states into a mirror that open had already emptied — and ran to its end
    /// beside a reopen's own sweep. `folderURL` stays the write target.
    private enum IndexRecoveryOutcome {
        case recovered(evict: Bool)
        case failed(evict: Bool)
        case lifecycleEnded
    }

    func recoverStaleStatusesAcrossIndex(folderURL: URL, lifecycle: WorkFolderLifecycle) async {
        let staleEntries = staleStatusIndexEntries()
        guard !staleEntries.isEmpty else { return }
        let protectedDescendants = activeTaskID.map {
            Set(snapshot?.tasksIndex.descendantIDs(of: $0) ?? [])
        } ?? []
        var failedIDs: [Int] = []
        for entry in staleEntries {
            let taskID = entry.id
            guard taskID != activeTaskID, taskEngines[taskID] == nil else { continue }
            guard isCurrentFolderLifecycle(lifecycle) else { break }
            let outcome = await recoverSingleStaleIndexEntry(
                entry, folderURL: folderURL, protectedDescendants: protectedDescendants, within: lifecycle
            )
            if case .lifecycleEnded = outcome { break }
            if case .failed = outcome { failedIDs.append(taskID) }
        }
        guard isCurrentFolderLifecycle(lifecycle), !failedIDs.isEmpty else { return }
        lastErrorMessage = "Could not recover status for \(failedIDs.count) task(s): " +
            failedIDs.map { "#\($0)" }.joined(separator: ", ")
    }

    private func staleStatusIndexEntries() -> [TaskSummary] {
        (snapshot?.tasksIndex.tasks ?? []).filter {
            $0.status == .running || $0.status == .needsSupervisorInput
                || ($0.supervisorWaitFactsPredateAField
                    && ($0.status == .paused || $0.status == .failed))
        }
    }

    private func recoverSingleStaleIndexEntry(
        _ entry: TaskSummary,
        folderURL: URL,
        protectedDescendants: Set<Int>,
        within lifecycle: WorkFolderLifecycle
    ) async -> IndexRecoveryOutcome {
        let bannerBefore = lastErrorMessage
        let outcome: IndexRecoveryOutcome
        if let probe = loadedTask(entry.id) {
            outcome = await recoverLoadedStaleTask(
                probe, entry: entry, folderURL: folderURL,
                within: lifecycle, bannerBefore: bannerBefore
            )
        } else {
            outcome = await loadAndConvergeStaleTask(
                taskID: entry.id, entry: entry, folderURL: folderURL,
                within: lifecycle, bannerBefore: bannerBefore
            )
        }
        switch outcome {
        case .lifecycleEnded:
            return .lifecycleEnded
        case .recovered(let evict), .failed(let evict):
            if evict {
                evictIfReclaimable(entry.id, protectedDescendants: protectedDescendants, within: lifecycle)
            }
            return outcome
        }
    }

    private func recoverLoadedStaleTask(
        _ initialProbe: NTMSTask,
        entry: TaskSummary,
        folderURL: URL,
        within lifecycle: WorkFolderLifecycle,
        bannerBefore: String?
    ) async -> IndexRecoveryOutcome {
        var probe = initialProbe
        let team = snapshot.map { TeamResolution.team(for: probe, in: $0.projection) } ?? nil
        guard StatusRecoveryService.recoverStaleStatuses(in: &probe, team: team) else {
            return convergeUnchangedTaskSummary(probe, entry: entry, folderURL: folderURL)
        }
        let persisted = await mutateTask(taskID: entry.id) {
            _ = StatusRecoveryService.recoverStaleStatuses(in: &$0, team: team)
        }
        guard isCurrentFolderLifecycle(lifecycle) else { return .lifecycleEnded }
        if let recovered = loadedTask(entry.id) {
            syncEngineStateFromRun(taskID: entry.id, task: recovered)
        }
        guard persisted else {
            lastErrorMessage = bannerBefore
            return .failed(evict: true)
        }
        return .recovered(evict: true)
    }

    private func convergeUnchangedTaskSummary(
        _ probe: NTMSTask,
        entry: TaskSummary,
        folderURL: URL
    ) -> IndexRecoveryOutcome {
        guard probe.toSummary() != entry else { return .recovered(evict: false) }
        do {
            try repository.updateTaskOnly(at: folderURL, task: probe)
            refreshBackgroundTaskInMemory(probe)
            return .recovered(evict: false)
        } catch {
            return .failed(evict: false)
        }
    }

    private func loadAndConvergeStaleTask(
        taskID: Int,
        entry: TaskSummary,
        folderURL: URL,
        within lifecycle: WorkFolderLifecycle,
        bannerBefore: String?
    ) async -> IndexRecoveryOutcome {
        let persisted = await ensureTaskLoaded(taskID)
        guard isCurrentFolderLifecycle(lifecycle) else { return .lifecycleEnded }
        guard let loaded = loadedTask(taskID) else {
            lastErrorMessage = bannerBefore
            return .failed(evict: false)
        }
        lastErrorMessage = bannerBefore
        guard !persisted, loaded.toSummary() != entry else { return .recovered(evict: true) }
        do {
            try repository.updateTaskOnly(at: folderURL, task: loaded)
            return .recovered(evict: true)
        } catch {
            return .failed(evict: true)
        }
    }

    // MARK: - Search Index Coordinator Lifecycle

    /// Creates a coordinator bound to the current work folder (if exploratory search
    /// is enabled) and kicks off an initial ensure-fresh pass.
    ///
    /// Skipped for default internal storage (Application Support) — that
    /// directory holds NanoTeams's own metadata for template/chat teams
    /// without a real project, and indexing it just surfaces bookkeeping
    /// files. Exploratory search only makes sense against a user-selected project.
    ///
    /// Idempotent: repeated calls with a coordinator already installed return
    /// early WITHOUT creating a second one. The install-after-await guard
    /// also protects against a concurrent caller entering during our
    /// `coordinator.start()` await — if someone else won the race, we tear
    /// down the one we built before returning so no FSEventStream is orphaned.
    ///
    /// `lifecycle` is the caller's — the open's, captured at its start, or the setting change's
    /// — never the current one read here: entered after a later open began, this would ask about
    /// that open and install a coordinator for the folder being left.
    func setUpSearchIndexCoordinatorIfEnabled(lifecycle: WorkFolderLifecycle) async {
        guard configuration.exploratorySearchEnabled,
              hasRealWorkFolder,
              let url = workFolderURL,
              searchIndexCoordinator == nil else { return }

        let paths = NTMSPaths(workFolderRoot: url)
        // MainActor-isolated provider: the closure runs on the same actor as
        // `configuration` (the orchestrator), so reads are safe. Snapshot
        // happens on each rebuild call — settings changes take effect on
        // the next build without re-creating the coordinator.
        let config = configuration
        let coordinator = SearchIndexCoordinator(
            workFolderRoot: url,
            internalDir: paths.internalDir,
            embeddingConfigProvider: { @MainActor [weak config] in
                config?.effectiveEmbeddingConfig ?? .defaultNomicLMStudio
            },
            embeddingClient: searchEmbeddingClient,
            fileManager: fileManager,
            makeWatcher: FileSystemWatcher.live,
            watcherDebounce: configuration.searchIndexWatcherDebounceSeconds
        )
        // `start()` awaits — a concurrent caller could install a coordinator
        // in the meantime. Install AFTER start so the observed ordering is
        // "create → start → publish", never "publish with a half-initialized
        // watcher".
        await coordinator.start()
        let stillCurrent = await folderLifecycleStillCurrent(lifecycle, into: .searchIndexInstall)

        // Three ways to lose the race, and only the first used to be checked.
        //
        // (1) A concurrent caller installed one — tear ours down.
        // (2) The FOLDER moved. `start()` suspends into the vector-index actor, and a Close
        //     Project / Open Recent inside that window has already run its own
        //     `tearDownSearchIndexCoordinator` against a still-nil slot, so publishing here
        //     installs a coordinator bound to a folder that is no longer open and nothing
        //     will ever tear it down. Its FSEventStream, index walks and `search_index.json`
        //     writes keep running against the previous project; default storage — which this
        //     method's own doc says must never be indexed — ends up with an index; and
        //     `exploratory_search` matches filenames against the old folder's roster while
        //     executing against the new root.
        // (3) An open BEGAN while it started. During that open's read the folder is still this
        //     one, so (2) passes; the newer open's teardown ran against a still-nil slot, and
        //     its own set-up then found this coordinator installed and kept it — indexing the
        //     folder the person left while showing the next. The open generation says
        //     what the folder check cannot.
        guard searchIndexCoordinator == nil, workFolderURL == url, stillCurrent else {
            await coordinator.stop()
            return
        }
        searchIndexCoordinator = coordinator
    }

    /// Shuts down the coordinator: stops the FS watcher, cancels in-flight builds, and WRITES
    /// the in-memory index. Does NOT delete it — re-opening the folder then re-reads only what
    /// changed while it was closed.
    ///
    /// This is the closing half of the index lifecycle, so it is also the last moment a
    /// persist failure can reach a human: there is no next build to report one. Read at the same
    /// moment the toggle-off path reads `searchIndexClearFailure`, and for the same reason — the
    /// coordinator is the only object that knows, and the next line is the last at which it
    /// exists.
    ///
    /// `saveFailure`, not the `lastError` aggregate: that one also carries the last build's walk
    /// warnings ("Index built with 2 warning(s)"), which are true about the index and say
    /// nothing about the save. Closing a folder holding one outward symlink would otherwise
    /// raise a banner about a write that succeeded.
    func tearDownSearchIndexCoordinator() async {
        #if DEBUG
        if let gate = Self._testSearchIndexTeardownGate { await gate() }
        #endif
        guard let coordinator = searchIndexCoordinator else { return }
        await coordinator.stop()
        if let saveFailure = coordinator.saveFailure {
            lastInfoMessage = saveFailure
        }
        searchIndexCoordinator = nil
    }

    /// Hook: user toggled the "Exploratory Search" setting. Creates or destroys the
    /// coordinator and (on disable) deletes the on-disk `search_index.json`.
    ///
    /// When the user enables exploratory search while on default internal storage
    /// (no real project folder), `setUpSearchIndexCoordinatorIfEnabled` is a
    /// no-op — broadcast an info message so the toggle's "ON" state doesn't
    /// silently contradict the index-status card reading "disabled".
    ///
    /// Rapid toggle sequencing: `ExploratorySearchToggleCard.onChanged` spawns a
    /// detached `Task { await ... }` per click, so three rapid clicks race
    /// without inline awaits. We chain them through `pendingExploratorySearchToggle`
    /// so the effects apply in FIFO click order — otherwise the final state
    /// could disagree with the last click.
    func onExploratorySearchSettingChanged() async {
        let prior = pendingExploratorySearchToggle
        let myTask = Task { [weak self] in
            _ = await prior?.value
            guard let self else { return }
            await self.applyExploratorySearchSettingChange()
        }
        pendingExploratorySearchToggle = myTask
        _ = await myTask.value
        if pendingExploratorySearchToggle == myTask {
            pendingExploratorySearchToggle = nil
        }
    }

    private func applyExploratorySearchSettingChange() async {
        let lifecycle = currentFolderLifecycle
        if configuration.exploratorySearchEnabled {
            searchIndexClearFailure = nil       // re-enabling supersedes any leftover warning
            if searchIndexCoordinator == nil {
                // The setting change is its own lifecycle, begun here: nothing above suspends.
                await setUpSearchIndexCoordinatorIfEnabled(lifecycle: lifecycle)
                if searchIndexCoordinator == nil, !hasRealWorkFolder {
                    lastInfoMessage = "Exploratory Search needs an open project folder — default storage isn't indexed."
                }
            }
        } else {
            if let coordinator = searchIndexCoordinator {
                await coordinator.clear()
                // Read the outcome BEFORE dropping the coordinator — it is the only object
                // that knows whether the on-disk index was actually deleted, and the next
                // line is the last moment it exists. `clear()` calls `stop()` first (which
                // nils `watcherError`) and then assigns `buildError` in all three of its
                // arms, so `lastError` here is the clear's own verdict and nothing else.
                searchIndexClearFailure = coordinator.lastError
                searchIndexCoordinator = nil
            }
        }
        await reconcileEmbeddingLifecycle()
    }

    /// User changed the embed-model URL or name in `ExploratorySearchEmbeddingsCard`.
    /// Chains on the same FIFO sequencer as toggle events so a rapid model swap
    /// can't interleave with a toggle ON/OFF and leave us with the wrong state.
    ///
    /// I7: the `exploratorySearchEnabled` guard runs INSIDE the queued task body,
    /// not before enqueueing — otherwise a config change observed while a
    /// toggle-OFF is still queued would read the not-yet-applied (stale) value
    /// and schedule a reconcile that fires after the toggle-OFF has already
    /// torn down the coordinator.
    func onExploratorySearchEmbeddingConfigChanged() async {
        let prior = pendingExploratorySearchToggle
        let myTask = Task { [weak self] in
            _ = await prior?.value
            guard let self else { return }
            // Read AFTER the prior task drained — this is now the post-FIFO
            // state, the only state the user actually committed to.
            guard self.configuration.exploratorySearchEnabled else { return }
            await self.reconcileEmbeddingLifecycle()
        }
        pendingExploratorySearchToggle = myTask
        _ = await myTask.value
        if pendingExploratorySearchToggle == myTask {
            pendingExploratorySearchToggle = nil
        }
    }

    /// Drives `embeddingLifecycle` toward the desired state: model loaded
    /// when a coordinator is active. Called from every public lifecycle hook.
    ///
    /// I4: this is a *target* state, not an enforced invariant — when
    /// `ensureLoaded` throws, the coordinator stays installed but
    /// `embeddingLifecycle.loaded == nil`. The next reconcile retries.
    ///
    /// Load failures are deliberately NOT surfaced as a global red banner.
    /// Settings → Exploratory Search → Semantic Query Expansion already shows
    /// the failure (model picker carries "Failed to load embedding models",
    /// vector-index state transitions to `.modelUnavailable`). A second
    /// surface across the entire app is noisy — keyword search keeps working
    /// and the user discovers the issue exactly where they enable the feature.
    /// I8: unload failures still surface via `lastInfoMessage` so the user
    /// knows VRAM may not have been reclaimed (server-side state, harder to
    /// inspect from the UI).
    ///
    /// No "Loading embedding model…" progress banner: the C1 adoption path
    /// (`listLoadedInstances` ahead of `loadModel`) makes the common case a
    /// near-instant adopt, and a banner that appears every reconcile is
    /// noise. If the user's actual first-time download is slow, LM Studio's
    /// own UI surfaces the download progress.
    private func reconcileEmbeddingLifecycle() async {
        if searchIndexCoordinator != nil {
            do {
                try await embeddingLifecycle.ensureLoaded(configuration.effectiveEmbeddingConfig)
            } catch {
                // Swallow — the Exploratory Search settings card surfaces it.
            }
        } else {
            do {
                try await embeddingLifecycle.ensureUnloaded()
            } catch {
                // I8: don't go fully silent — surface as info so the user
                // knows VRAM may not have been reclaimed. The native client
                // swallows the common 404/"no such instance" cases, so
                // anything reaching here is rare and worth a note.
                lastInfoMessage = "Couldn't unload previous embedding model: \(error.localizedDescription). It may still be loaded on the server; retry from settings or restart LM Studio."
            }
        }
    }

    /// Closes the current work folder and returns to default internal storage.
    func closeProject() async {
        // The folder's lifecycle ends at the close's first line, not at the open of default
        // storage below — the same boundary every transition crosses.
        beginFolderTransition()
        // Cancel any in-flight active-task pointer write — its captured URL
        // is for the OLD workfolder, so letting it fire after we've opened
        // the default storage would write a ghost `activeTaskID` into the
        // old `workfolder.json` minutes after the user closed the project.
        pendingActiveTaskWrite?.cancel()
        pendingActiveTaskWrite = nil
        configuration.lastOpenedWorkFolderPath = nil
        let defaultURL = Self.defaultStorageURL
        try? fileManager.createDirectory(at: defaultURL, withIntermediateDirectories: true)
        await openWorkFolder(defaultURL)
    }

    /// Deletes all data in Application Support and re-bootstraps from scratch.
    func resetAllData() async {
        // The folder's lifecycle ends HERE, before the teardown below suspends and before the
        // delete: until the open of default storage commits, nothing starts or writes in the
        // folder being reset — its poll loop is stopped, a run start is refused, an action that
        // captured the folder stops at its next check.
        let lifecycle = beginFolderTransition()
        // Cancel before the `.nanoteams/` delete below — otherwise the chain
        // task can fire mid-delete and `setActiveTaskID` will throw
        // `.fileNoSuchFile` once `workfolder.json` is gone, surfacing as a
        // spurious "Could not save active-task pointer" banner immediately
        // after the user hit "Reset All Data".
        pendingActiveTaskWrite?.cancel()
        pendingActiveTaskWrite = nil
        // Tear down BEFORE deleting the .nanoteams tree — otherwise the FS
        // watcher can fire against the half-deleted folder and kick off a
        // rebuild that races the re-bootstrap.
        await tearDownSearchIndexCoordinator()
        await tearDownMCPServerManager()
        configuration.lastOpenedWorkFolderPath = nil

        let defaultURL = Self.defaultStorageURL
        try? fileManager.createDirectory(at: defaultURL, withIntermediateDirectories: true)
        // Reported, not swallowed. `try?` here meant a refused delete produced NO signal while
        // `openWorkFolder` below re-read the intact tree and `apply`d it — so every task and
        // team the user asked to destroy came back, silently, under a dialog that promised to
        // "restore the application to its initial state". A PARTIAL delete is worse: the
        // recovery wrappers regenerate whatever went missing, so the app boots on a mix of
        // surviving and freshly-defaulted data with nothing to indicate it.
        //
        // Default storage is this process's before anything of it is deleted: its lock is taken
        // first, and the delete goes through the repository, which writes only into the folder
        // held and keeps the lock file (`removeWorkFolderData`). Until 2026-11-12 the delete was
        // a bare `removeItem`, so a NanoTeams that did not hold default storage deleted another
        // one's live tasks, teams and lock file under it, and the two then wrote it together
        // (D-M18 R3). Held elsewhere, nothing is deleted, and the open below is refused as well.
        var deleteFailure: String?
        var heldElsewhere = false
        // An open begun during the teardowns owns the process and its lock now (D-M18 R1).
        guard isCurrentFolderLifecycle(lifecycle) else { return }
        do {
            try takeWorkFolderInstanceLock(for: defaultURL)
            try repository.removeWorkFolderData(at: defaultURL)
        } catch WorkFolderInstanceLock.AcquireError.heldByAnotherProcess {
            heldElsewhere = true
        } catch {
            deleteFailure = error.localizedDescription
        }
        await openWorkFolder(defaultURL)
        // After the re-open, so the open's own banner can't displace it.
        if heldElsewhere {
            lastErrorMessage = Self.resetAllDataHeldElsewhereMessage
        } else if let deleteFailure {
            lastErrorMessage = "Reset incomplete — couldn't delete the existing data: "
                + "\(deleteFailure). Some tasks or teams may still be present."
        }
    }

    /// What Reset All Data says when another NanoTeams holds default storage (D-M18 R3).
    static let resetAllDataHeldElsewhereMessage = "Nothing was reset: the internal storage is open "
        + "in another NanoTeams process. Quit the other NanoTeams, then reset again."

    // MARK: - Agent Instruction Files

    /// How long a DISCOVERY walk stays good — "which instruction files exist in
    /// this folder", not what they say.
    ///
    /// Sixty seconds, and the number is a statement about the CALLER's regime. The
    /// value was 5 s until 2026-08-27, chosen to collapse a recurrence tick that
    /// fires several tasks at once into one walk — true of that regime, and silently
    /// false of the one this actually runs in. A person composing a message takes
    /// longer than five seconds, so on the interactive path the memo could never hit
    /// and every single Send paid the walk (CLAUDE.md #82).
    ///
    /// Discovery is the only thing behind it: CONTENT is re-read on every call, so
    /// editing a `CLAUDE.md` still reaches the very next prompt. What the window
    /// delays is a NEWLY CREATED instruction file — and any Settings edit or folder
    /// re-open bypasses it, because those change the scan key.
    private static let agentInstructionsDiscoveryTTL: TimeInterval = 60

    /// Bring the in-memory `agentInstructions` snapshot up to date: re-read what the
    /// known instruction files say, and re-walk the folder for new ones when the
    /// discovery window has lapsed or the user's overrides changed. Both run off the
    /// main actor. In default storage / no folder there is nothing to scan →
    /// snapshot cleared to `nil`.
    ///
    /// Returns whether the published snapshot is AUTHORITATIVE for the inputs this call read —
    /// `false` only when a newer refresh superseded this one mid-flight. Callers that merely want
    /// the snapshot fresh ignore it; the one caller that draws a CONCLUSION from the absence of
    /// a path (`setAgentInstructionInjected`) must not treat a superseded pass as evidence, or
    /// it rolls back a setting that was persisted correctly and blames a file that is fine.
    @discardableResult
    func refreshAgentInstructions() async -> Bool {
        guard hasRealWorkFolder, let root = workFolderURL else {
            agentInstructionsScanGeneration += 1  // drop in-flight old-folder scans
            agentInstructionsLastScanKey = nil
            if agentInstructions != nil { agentInstructions = nil }
            return true
        }
        let extras = workFolder?.settings.agentInstructionExtraPaths ?? []
        let excluded = workFolder?.settings.agentInstructionExcludedPaths ?? []
        let injected = workFolder?.settings.agentInstructionInjectedPaths ?? []
        let key = AgentInstructionsScanKey(
            root: root, extraPaths: extras, excludedPaths: excluded, injectedPaths: injected)
        // A previous snapshot is what `reread` refreshes; with none there is nothing
        // to re-read and the walk is the only way to answer at all.
        let previous = agentInstructions
        let discoveryLapsed = agentInstructionsLastScanAt.map {
            Date().timeIntervalSince($0) >= Self.agentInstructionsDiscoveryTTL
        } ?? true
        let needsWalk = previous == nil || key != agentInstructionsLastScanKey || discoveryLapsed

        agentInstructionsScanGeneration += 1
        let expected = agentInstructionsScanGeneration
        // `.userInitiated`, not `.utility`: every caller AWAITS this, and awaiting from
        // the MainActor does not escalate a detached task's priority — so a throttled
        // QoS here is time the user spends waiting, with no thread of theirs blocked to
        // show for it. `.utility` would be right for a scan nobody is waiting on; there
        // is no such caller. Same reasoning as `mutateTask`'s detached write.
        let scanned = await Task.detached(priority: .userInitiated) {
            guard needsWalk else {
                return AgentInstructionsScanner.reread(previous ?? .empty, workFolderRoot: root)
            }
            return AgentInstructionsScanner.scan(
                workFolderRoot: root, manualPaths: extras,
                excludedPaths: excluded, injectedPaths: injected)
        }.value
        // CLAUDE.md #38: a newer refresh started during the await (or the folder
        // switched/closed, which also bumps the generation) supersedes this scan.
        guard agentInstructionsScanGeneration == expected else { return false }
        // Stamped only by a WALK: a content re-read says nothing about whether new
        // files appeared, so letting it renew the window would keep discovery from
        // ever running again on a folder someone sends to every minute.
        if needsWalk {
            agentInstructionsLastScanKey = key
            agentInstructionsLastScanAt = Date()
        }
        // Equality guard: @Observable fires on every write regardless of value;
        // skipping no-op writes keeps open preview sheets / Settings from
        // re-rendering on every run start (CLAUDE.md View Conventions #9/#11).
        if agentInstructions != scanned { agentInstructions = scanned }
        return true
    }

    // MARK: - Agent Skills

    /// Bring the in-memory `roleSkills` snapshot up to date: take the cached
    /// CATALOGUE and re-read the BODIES of every skill some role has attached.
    ///
    /// Cheap by construction — a JSON decode plus one read per attached id, and on a
    /// default install the attached set is empty, so this touches no file at all.
    /// That matters because `launchRun` awaits it: until 2026-08-27 this method
    /// walked every skill root on the machine (project, `~/.claude/skills`,
    /// `~/.codex/prompts`, every enabled plugin, 8 KB probed per file found) before
    /// each first prompt, to build a catalogue nothing on that path reads. See
    /// `AgentSkillsCatalogueStore` for where discovery lives now.
    ///
    /// **Deliberate divergence from `refreshAgentInstructionContents`: no
    /// `hasRealWorkFolder` bail.** Instruction files exist only inside a work folder,
    /// so clearing the snapshot there is right. Skills do not — `~/.claude/skills`,
    /// `~/.codex/prompts` and enabled plugin skills are available with no folder open
    /// at all, and the scanner takes an OPTIONAL root precisely for that case.
    /// Copying the bail would silently drop every attached global skill in the mode
    /// the app boots into.
    func refreshAgentSkills() async {
        await applySkillsSnapshot(rescanCatalogue: false)
    }

    /// Re-walk every skill root and republish. The user's own "I just installed a
    /// skill" verb, wired to the Refresh control beside both catalogue lists.
    ///
    /// The only caller-facing way to pay for discovery, and that is the point: a
    /// timer cannot know when a skill is installed, and staleness here is visible —
    /// the missing skill is absent from a list the user is looking at — so the honest
    /// control sits next to the list rather than behind a TTL.
    func rescanAgentSkillCatalogue() async {
        await applySkillsSnapshot(rescanCatalogue: true)
    }

    /// Shared body of both verbs: resolve a catalogue, read the attached bodies
    /// against it, publish.
    ///
    /// The catalogue is resolved a second time when an attached id does not resolve
    /// against the first one. Without it, a skill installed since the cache was
    /// taken and attached in Settings would read as "unresolved" forever — the cache
    /// would be wrong and nothing would ever ask it to look again.
    ///
    /// That retry is bounded to ONCE per attachment set (`roleSkillsRescanAttemptedFor`),
    /// and the bound is the load-bearing half: an id that dangles because its file
    /// was deleted is unresolvable, so an unbounded retry would walk every skill
    /// root on every run start — the exact cost this cache exists to remove, and
    /// invisible, because the outcome would look identical either way.
    private func applySkillsSnapshot(rescanCatalogue: Bool) async {
        let root = hasRealWorkFolder ? workFolderURL : nil
        // Union of every role's attachments across all teams: these are the only
        // ids whose bodies are worth reading. A typical install discovers 130+
        // skills totalling half a megabyte — reading them all would be waste.
        let attachedIDs = attachedSkillIDsAcrossTeams()

        roleSkillsScanGeneration += 1
        let expected = roleSkillsScanGeneration
        let store = skillsCatalogueStore
        // Asked BEFORE the await so a concurrent refresh cannot see a half-updated
        // answer, and recorded unconditionally: whether the retry runs or is
        // refused, this set has now had its one look.
        let mayRetry = !rescanCatalogue && roleSkillsRescanAttemptedFor != attachedIDs
        if mayRetry { roleSkillsRescanAttemptedFor = attachedIDs }
        if rescanCatalogue { roleSkillsRescanAttemptedFor = nil }
        // `.userInitiated`, not `.utility`: every caller AWAITS this, and awaiting
        // from the MainActor does not escalate a detached task's priority — so a
        // throttled QoS here is time the user spends waiting, with no thread of
        // theirs blocked to show for it (CLAUDE.md #136).
        let scanned = await Task.detached(priority: .userInitiated) {
            var items = rescanCatalogue
                ? store.rescan(projectRoot: root).items
                : store.loadOrScan(projectRoot: root).items
            var resolved = Self.readSkillBodies(attachedIDs: attachedIDs, catalogue: items)
            if mayRetry, !resolved.unresolved.isEmpty {
                items = store.rescan(projectRoot: root).items
                resolved = Self.readSkillBodies(attachedIDs: attachedIDs, catalogue: items)
            }
            return RoleSkillsSnapshot(items: items, bodies: resolved.bodies,
                                      unresolvedIDs: resolved.unresolved)
        }.value
        // CLAUDE.md #38: a newer refresh started during the await supersedes this one.
        guard roleSkillsScanGeneration == expected else { return }
        // Equality guard: @Observable fires on every write regardless of value;
        // skipping no-op writes keeps open preview sheets / Settings from
        // re-rendering on every run start (CLAUDE.md View Conventions #9/#11).
        if roleSkills != scanned { roleSkills = scanned }
    }

    /// Reads the body of each attached id against a catalogue. An id the catalogue
    /// does not carry, or whose file has been deleted, moved, emptied or made
    /// non-UTF-8, lands in `unresolved` — recorded, never silently dropped.
    private nonisolated static func readSkillBodies(
        attachedIDs: [String], catalogue: [AgentSkillsSnapshot.Item]
    ) -> (bodies: [String: String], unresolved: Set<String>) {
        guard !attachedIDs.isEmpty else { return ([:], []) }
        let byID = Dictionary(catalogue.map { ($0.id, $0) },
                              uniquingKeysWith: { first, _ in first })
        var bodies: [String: String] = [:]
        var unresolved: Set<String> = []
        for id in attachedIDs {
            guard let item = byID[id],
                  let body = AgentSkillsScanner.readFullContent(at: item.fileURL)
            else {
                unresolved.insert(id)
                continue
            }
            bodies[id] = body
        }
        return (bodies, unresolved)
    }

    /// Every skill id attached to any role of any team, de-duplicated and sorted
    /// so the memo key is order-stable. Sorting is safe here precisely because
    /// this feeds the body CACHE — per-role render order comes from
    /// `TeamRoleDefinition.attachedSkillIDs` and is never sorted.
    private func attachedSkillIDsAcrossTeams() -> [String] {
        var ids: Set<String> = []
        for team in workFolder?.teams ?? [] {
            for role in team.roles { ids.formUnion(role.attachedSkillIDs) }
        }
        // Generated teams live on tasks, not in `workFolder.teams`; the active
        // task is deliberately absent from `loadedTasks`, so check both.
        for task in ([activeTask] + Array(snapshot?.loadedTasks.values ?? [:].values)).compactMap({ $0 }) {
            for role in task.generatedTeam?.roles ?? [] {
                ids.formUnion(role.attachedSkillIDs)
            }
        }
        return ids.sorted()
    }

    /// Reads full bodies for `ids` that the current `roleSkills` snapshot does
    /// not already carry, resolved against the snapshot's catalogue.
    ///
    /// Exists because the snapshot deliberately caches bodies only for ids some
    /// role has **persisted** (`attachedSkillIDsAcrossTeams`) — which is exactly
    /// wrong for the Role editor. A skill the user just ticked is unsaved, so
    /// its body, and therefore its token cost, is absent from the one surface
    /// whose entire job is stating that cost *before* the user commits to it.
    /// Without this the cost banner silently under-reports the very skill being
    /// decided about, and an over-budget prompt is truncated from the HEAD with
    /// no error.
    ///
    /// Returns only what it managed to read; an id that resolves to nothing is
    /// omitted, matching `RoleSkillsSnapshot.unresolvedIDs` semantics. Reads run
    /// off the main actor.
    func skillBodies(forIDs ids: [String]) async -> [String: String] {
        let known = roleSkills ?? .empty
        let byID = Dictionary(known.items.map { ($0.id, $0) },
                              uniquingKeysWith: { first, _ in first })
        let targets: [(String, URL)] = ids
            .filter { known.bodies[$0] == nil }
            .compactMap { id in byID[id].map { (id, $0.fileURL) } }
        guard !targets.isEmpty else { return [:] }
        return await Task.detached(priority: .utility) {
            var out: [String: String] = [:]
            for (id, url) in targets {
                if let body = AgentSkillsScanner.readFullContent(at: url) { out[id] = body }
            }
            return out
        }.value
    }

    /// Attach files as agent instructions (Settings grid "+" / file picker).
    /// Only files INSIDE the work folder qualify — the sandbox refuses
    /// `read_file` outside it, so an outside path would be uninjectable dead
    /// weight; `internal/` is likewise rejected (hidden from LLM tools).
    /// Accepted paths persist to `settings.agentInstructionExtraPaths`.
    func addAgentInstructions(urls: [URL]) async {
        guard hasRealWorkFolder, let root = workFolderURL else { return }
        let (accepted, rejected) = partitionAgentInstructionURLs(urls, paths: NTMSPaths(workFolderRoot: root))
        var persistFailed = false
        if !accepted.isEmpty {
            persistFailed = !(await persistAcceptedAgentInstructions(accepted))
        }
        if !rejected.isEmpty, !persistFailed {
            lastErrorMessage =
                "Only files inside the work folder can be attached — skipped: \(rejected.joined(separator: ", "))"
        }
    }

    private func partitionAgentInstructionURLs(
        _ urls: [URL],
        paths: NTMSPaths
    ) -> (accepted: [String], rejected: [String]) {
        var accepted: [String] = []
        var rejected: [String] = []
        for url in urls {
            let relative = paths.relativePathFromProjectRoot(for: url)
            var isDir: ObjCBool = false
            let exists = fileManager.fileExists(atPath: url.path, isDirectory: &isDir)
            if relative.isEmpty || paths.isInternalURL(url) || !exists || isDir.boolValue {
                rejected.append(url.lastPathComponent)
            } else {
                accepted.append(relative)
            }
        }
        return (accepted, rejected)
    }

    private func persistAcceptedAgentInstructions(_ accepted: [String]) async -> Bool {
        await mutateWorkFolder { projection in
            var extras = projection.settings.agentInstructionExtraPaths
            for relative in accepted where !extras.contains(relative) { extras.append(relative) }
            projection.settings.agentInstructionExtraPaths = extras
            projection.settings.agentInstructionExcludedPaths.removeAll { accepted.contains($0) }
        }
        let stored = workFolder?.settings.agentInstructionExtraPaths ?? []
        let persisted = accepted.allSatisfy(stored.contains)
        if persisted { await refreshAgentInstructions() }
        return persisted
    }

    /// Remove an instruction from CONTENT injection (Settings grid "×"). A
    /// manually attached file is dropped from the extras entirely; an
    /// auto-discovered file is added to the persisted exclusions — it stays in
    /// the grid (dimmed, restorable) AND in the prompt's path list, it just
    /// stops riding the system prompt as content.
    func removeAgentInstruction(relativePath: String) async {
        await mutateWorkFolder { projection in
            projection.settings.agentInstructionInjectedPaths.removeAll { $0 == relativePath }
            if let index = projection.settings.agentInstructionExtraPaths.firstIndex(of: relativePath) {
                projection.settings.agentInstructionExtraPaths.remove(at: index)
                projection.settings.agentInstructionExcludedPaths.removeAll { $0 == relativePath }
            } else if !projection.settings.agentInstructionExcludedPaths.contains(relativePath) {
                projection.settings.agentInstructionExcludedPaths.append(relativePath)
            }
        }
        await refreshAgentInstructions()
    }

    /// Quick injection toggle from the "All files" list. `injected: true`
    /// promotes a listed file into content injection (readable text only —
    /// a binary is reported and stays listed); `false` demotes it back to the
    /// path list.
    func setAgentInstructionInjected(relativePath: String, injected: Bool) async {
        await mutateWorkFolder { projection in
            if injected {
                projection.settings.agentInstructionExcludedPaths.removeAll { $0 == relativePath }
                if !projection.settings.agentInstructionInjectedPaths.contains(relativePath) {
                    projection.settings.agentInstructionInjectedPaths.append(relativePath)
                }
            } else {
                projection.settings.agentInstructionInjectedPaths.removeAll { $0 == relativePath }
                if !projection.settings.agentInstructionExcludedPaths.contains(relativePath) {
                    projection.settings.agentInstructionExcludedPaths.append(relativePath)
                }
            }
        }
        // Did the override actually land? When the settings.json write fails,
        // `mutateWorkFolder` RE-READS the folder from disk and applies that — so the override
        // is gone, and the scan below would find the file un-injected for a reason that has
        // nothing to do with the file. Reporting that as "isn't readable text"
        // was a false diagnosis over a real disk failure, and its `lastInfoMessage` write
        // displaced the write-failure banner in the single banner slot.
        //
        // The durable state is checked rather than `errorSurfaceCount`: it is exact, needs no
        // baseline, and cannot be tripped by an unrelated error surfacing during the scan's
        // await (CLAUDE.md ranks a durable signal above the counter for this reason). It is
        // also the question asked — is this path injected now — where the outcome
        // `mutateWorkFolder` returns would answer whether a write was needed and landed.
        let persisted = workFolder?.settings.agentInstructionInjectedPaths.contains(relativePath) ?? false
        guard !injected || persisted else { return }

        // …and is the scan we are about to read OURS? A concurrent refresh — a second grid tick,
        // or any `startRun` while the Settings window is open — bumps the generation and this
        // walk's result is discarded, leaving a snapshot that predates the write. Concluding
        // "no text to inject" from it would roll back a setting that persisted correctly and
        // blame a perfectly readable file. Superseded ⇒ conclude nothing; the superseding scan
        // reads the same settings and produces the right answer.
        let authoritative = await refreshAgentInstructions()
        if injected, authoritative,
           !(agentInstructions?.injectedFiles.contains { $0.relativePath == relativePath } ?? false) {
            // Drop the dangling override and say what happened — WITHOUT naming a cause the
            // scan cannot distinguish. The write succeeded, so the file itself did not yield
            // injectable text, and the reachable reasons are several: it is binary, it is
            // EMPTY or whitespace-only (a placeholder `AGENTS.md` is the commonest of all, and
            // "isn't readable text" is simply wrong about it), or it vanished / became
            // unreadable between the grid render and the click. The old wording asserted one
            // of them.
            await mutateWorkFolder { projection in
                projection.settings.agentInstructionInjectedPaths.removeAll { $0 == relativePath }
            }
            lastInfoMessage = "\(relativePath) yielded no text to inject — it may be empty, "
                + "binary, or unreadable. It stays listed for on-demand reading."
        }
    }

    /// Re-include a previously excluded auto-discovered instruction file.
    func restoreAgentInstruction(relativePath: String) async {
        await mutateWorkFolder { projection in
            projection.settings.agentInstructionExcludedPaths.removeAll { $0 == relativePath }
        }
        await refreshAgentInstructions()
    }

    // MARK: - Work Folder Settings

    /// The context and the scheme are written as every other settings field is — through
    /// `mutateWorkFolder`, from the settings in memory with the one field changed. Until
    /// 2026-11-12 both had writers of their own that read `settings.json` back, set the field and
    /// adopted the whole file: what any other writer had put there, the Autovisor's enabled flag
    /// and driver included, replaced memory without the Autovisor's seam (D-M18 R9).
    ///
    /// `expectedRevision` is the revision of the text the writer read
    /// (`ProjectSettings.contextRevision`, published by the hosted server): when given and the
    /// stored text's is another, nothing is written. The comparison runs inside the mutation, so
    /// no write can land between it and the replacement. The Settings editor passes the revision of
    /// the text it knows is stored; an external agent passes the `expected_revision` it must send;
    /// Generate and the built-in manager pass `nil` and write unconditionally.
    @discardableResult
    func updateWorkFolderContext(_ context: String, expectedRevision: String? = nil) async -> WorkFolderContextWrite {
        guard workFolderURL != nil else { return .noFolder }
        let trimmed = context.trimmingCharacters(in: .whitespacesAndNewlines)
        var write = WorkFolderContextWrite.written
        let outcome = await mutateWorkFolder { projection in
            if let expectedRevision, projection.settings.contextRevision != expectedRevision {
                write = .changedSinceRead
                return
            }
            projection.settings.context = trimmed
            // Stamped on every save, the same text included, as the context's own writer did.
            projection.settings.contextUpdatedAt = Date()
        }
        if let reason = outcome.failureReason { return .failed(reason: reason) }
        return write
    }

    /// What `updateWorkFolderContext` did. `written` means the text is in `settings.json` and in
    /// memory — the Settings page records its own save on it (`WorkFolderContextDraftSync.saved`).
    enum WorkFolderContextWrite: Equatable {
        case written
        /// `expectedRevision` named another text than the stored one; nothing was written. It
        /// carries no current revision: the agent gets that from a read, beside the text it names.
        case changedSinceRead
        /// No work folder is open; nothing was written.
        case noFolder
        /// `settings.json` could not be written, or the folder's contents were not loaded; memory
        /// holds what is on disk. `reason` is also what `lastErrorMessage` showed, so a caller's
        /// error scope has it already.
        case failed(reason: String)
    }

    func updateSelectedScheme(_ scheme: String?) async {
        guard workFolderURL != nil else { return }
        await mutateWorkFolder { $0.settings.selectedScheme = scheme }
    }

    /// Runs one context-generation pass and reports a typed outcome so the
    /// caller can distinguish a genuinely-empty model response (generic info
    /// banner) from a real failure whose message — e.g. a context-window
    /// overflow — must reach the user verbatim. Does NOT set any banner itself;
    /// the caller owns that so the routing is in one place.
    func generateWorkFolderContext() async -> WorkFolderContextGenerationOutcome {
        guard let workFolderRoot = workFolderURL else {
            return .failure("No work folder is open.")
        }
        do {
            // Always the global model, and it sends a large one-shot prompt — a textbook
            // interleaver against whatever step is mid-run on the same model.
            await llmExecutionService.noteInterleavingCall(
                label: "work folder context", config: globalLLMConfig)
            if let context = try await workFolderManagementService.generateWorkFolderContext(
                workFolderRoot: workFolderRoot,
                config: globalLLMConfig,
                customPrompt: workFolder?.settings.contextPrompt
            ) {
                return .success(context)
            }
            return .emptyOutput
        } catch is CancellationError {
            return .cancelled
        } catch {
            return .failure(error.localizedDescription)
        }
    }

    /// Spawns a generation task whose lifecycle is owned by the orchestrator,
    /// so Settings and the Sidebar both observe a single shared
    /// `isGeneratingWorkFolderContext` flag. Idempotent — if a generation
    /// is already in flight, the call is a no-op.
    ///
    /// Cancel-then-restart safety: the lambda captures `workFolderContextGenerationGeneration`
    /// at spawn time. If the user cancels and starts a new generation while
    /// the prior LLM stream is still draining, the prior lambda's late tail
    /// finds its captured generation no longer matches and skips the
    /// flag/task-handle reset — otherwise the new run's state would be clobbered.
    func startGeneratingWorkFolderContext() {
        guard !isGeneratingWorkFolderContext, workFolderURL != nil else { return }
        isGeneratingWorkFolderContext = true
        workFolderContextGenerationGeneration += 1
        let myGeneration = workFolderContextGenerationGeneration
        workFolderContextGenerationTask = Task { [weak self] in
            guard let self else { return }
            let outcome = await self.generateWorkFolderContext()
            guard self.workFolderContextGenerationGeneration == myGeneration else { return }
            if !Task.isCancelled {
                await self.applyGeneratedContextOutcome(outcome)
            }
            self.isGeneratingWorkFolderContext = false
            self.workFolderContextGenerationTask = nil
        }
    }

    private func applyGeneratedContextOutcome(_ outcome: WorkFolderContextGenerationOutcome) async {
        switch outcome {
        case let .success(context):
            await updateWorkFolderContext(context)
        case .emptyOutput:
            lastInfoMessage = "Model returned no usable context. Try a more descriptive prompt or check that your LLM is responding."
        case let .failure(message):
            lastErrorMessage = message
        case .cancelled:
            break
        }
    }

    /// Cancels an in-flight generation. Safe to call when nothing is running.
    /// Bumps `workFolderContextGenerationGeneration` so any lambda from the
    /// cancelled run that completes after this returns can detect it lost the
    /// race and skip its tail.
    func cancelWorkFolderContextGeneration() {
        guard isGeneratingWorkFolderContext else { return }
        workFolderContextGenerationTask?.cancel()
        workFolderContextGenerationTask = nil
        workFolderContextGenerationGeneration += 1
        isGeneratingWorkFolderContext = false
        lastInfoMessage = "Generation stopped"
    }

    private func updateProjectSetting<Value>(
        _ path: WritableKeyPath<ProjectSettings, Value>,
        to value: Value
    ) async {
        await mutateWorkFolder { projection in
            projection.settings[keyPath: path] = value
        }
    }

    func updateContextPrompt(_ prompt: String) async {
        await updateProjectSetting(\.contextPrompt, to: prompt)
    }

    // MARK: - Autovisor settings

    func updateAutovisorGoal(_ goal: String) async {
        let lifecycle = currentFolderLifecycle
        await updateProjectSetting(\.autovisorGoal, to: goal)
        // The manager's brief (rendered as "## Supervisor Goal") IS its goal —
        // `syncAutovisorGoalToManagerBrief` keeps the task's `supervisorTask` (plus
        // goal clips + attachment paths) in lock-step. It owns the manager-loaded
        // guard and the `autovisorTaskID == nil` (pre-Enable) no-op.
        await syncAutovisorGoalToManagerBrief(lifecycle: lifecycle)
    }

    /// Persists the Autovisor's standing memory. Used by both the Settings
    /// editor and the manager's own `update_scratchpad` write-through.
    func updateAutovisorMemory(_ memory: String) async {
        await updateProjectSetting(\.autovisorMemory, to: memory)
    }

    /// Persists the Autovisor's event-wake triggers + auto-off timer.
    /// `clamped()` re-floors `autoDisableAfterSeconds` here because the editor's
    /// bindings mutate the fields directly, bypassing the init clamp (same rationale
    /// as `updateAutovisorTuning`).
    func updateAutovisorActivation(_ activation: AutovisorActivation) async {
        let oldAutoOff = snapshot?.workFolder.settings.autovisorActivation.effectiveAutoDisableAfterSeconds
        await mutateWorkFolder { proj in
            proj.settings.autovisorActivation = activation.clamped()
        }
        // Sleep timer: any persisted change to the EFFECTIVE duration (toggle or
        // value) re-arms from "now" — that's the sleep-timer contract. Compare
        // PERSISTED old vs new (post-clamp, post-write) so flipping an unrelated
        // wake trigger — the whole struct arrives via `.onChange(of: activation)` —
        // never resets a running timer, and a failed write re-arms nothing.
        let newAutoOff = snapshot?.workFolder.settings.autovisorActivation.effectiveAutoDisableAfterSeconds
        if oldAutoOff != newAutoOff {
            rearmAutovisorAutoDisable()
        }
    }

    /// Persists the Autovisor's numeric behaviour caps (throughput + stuck
    /// detection). Read live by `createManagedTask` and the stuck detector — no
    /// engine restart needed. `clamped()` re-applies the floors here because the
    /// editor's `$tuning.field` bindings mutate fields directly, bypassing the
    /// init clamps.
    func updateAutovisorTuning(_ tuning: AutovisorTuning) async {
        await mutateWorkFolder { proj in
            proj.settings.autovisorTuning = tuning.clamped()
        }
    }

    func fetchAvailableSchemes() async -> [String] {
        guard let workFolderRoot = workFolderURL else { return [] }
        return await workFolderManagementService.fetchAvailableSchemes(workFolderRoot: workFolderRoot)
    }

    func saveToolDefinitions(_ tools: [ToolDefinitionRecord]) async {
        guard let url = workFolderURL else { return }
        do {
            let snapshot = try settingsService.saveToolDefinitions(tools, at: url)
            apply(snapshot, settings: .keepInMemory)
        } catch {
            self.lastErrorMessage = error.localizedDescription
        }
    }

    func resetWorkFolderSettings() async {
        guard let url = workFolderURL else { return }
        // Removing `.nanoteams/` and recreating defaults is a folder boundary: the old folder's
        // tasks, runs, and engines are destroyed, so its lifecycle ends here before any teardown
        // suspends.
        let lifecycle = beginFolderTransition()
        bundledUpdateReport = nil
        pendingActiveTaskWrite?.cancel()
        pendingActiveTaskWrite = nil
        await tearDownSearchIndexCoordinator()
        await tearDownMCPServerManager()
        // Tip-dismissal state lives in UserDefaults (not in the work folder), and
        // clearing it cannot fail — so do it unconditionally regardless of whether
        // the disk reset succeeds. The user pressed "reset"; tips should reappear.
        configuration.dismissedFeatureTipIDs = []
        do {
            guard isCurrentFolderLifecycle(lifecycle) else { return }
            let snapshot = try settingsService.resetWorkFolderSettings(at: url)
            try takeWorkFolderInstanceLock(for: url)
            committedWorkFolderGeneration = lifecycle.generation
            apply(snapshot, settings: .adopt)
            autovisorEventFeed.activateFolder(folderID: snapshot.projection.id)
            if hasRealWorkFolder {
                externalActivityLog.activateFolder(
                    logURL: NTMSPaths(workFolderRoot: url).externalActivityLogJSONL
                )
                restoreExternalCreationWindow(workFolderRoot: url)
            }
            await bootstrapAfterWorkFolderReset(within: lifecycle)
        } catch {
            guard isCurrentFolderLifecycle(lifecycle) else { return }
            committedWorkFolderGeneration = lifecycle.generation
            self.lastErrorMessage = error.localizedDescription
            // Whatever failed — the folder another process's, or a delete or a bootstrap that
            // stopped partway — the snapshot in memory no longer describes what is on disk. It is
            // let go with the lock, as a failed open's: kept, it described deleted tasks and its
            // engines could be restarted over a half-reset folder (D-M18 R7).
            discardWorkFolderState()
        }
        await refreshAgentInstructions()
        await refreshAgentSkills()
        await reconcileEmbeddingLifecycle()
    }

    private func bootstrapAfterWorkFolderReset(within lifecycle: WorkFolderLifecycle) async {
        await ensureAutovisorTeam()
        guard await folderLifecycleStillCurrent(lifecycle, into: .automationScheduler) else { return }
        await startAutomationScheduler(lifecycle: lifecycle)
        guard await folderLifecycleStillCurrent(lifecycle, into: .autovisorTask) else { return }
        await ensureAutovisorTask(lifecycle: lifecycle)
        guard await folderLifecycleStillCurrent(lifecycle, into: .sleepTimer) else { return }
        rearmAutovisorAutoDisable()
        await setUpSearchIndexCoordinatorIfEnabled(lifecycle: lifecycle)
        guard await folderLifecycleStillCurrent(lifecycle, into: .mcpServers) else { return }
        await setUpMCPServerManager()
    }

    // MARK: - Team Management

    /// Switches to a different team and syncs roleStatuses in the current run.
    func switchTeam(to teamID: NTMSID) async {
        // Both mis-teaming guards (re-teaming the Autovisor manager itself, and
        // re-teaming a normal task ONTO the Autovisor team) are delegated to the pure
        // `TeamSwitchPlanner.canSwitchTeam`, which unwraps `activeTaskID` before the id
        // compare so two nil ids don't wrongly block the switch. The UI
        // (TeamActivityFeedView.teamHeaderMenu) renders a static label for the manager,
        // so this is defense-in-depth.
        guard let currentSnapshot = snapshot,
              let team = currentSnapshot.workFolder.teams.first(where: { $0.id == teamID }),
              TeamSwitchPlanner.canSwitchTeam(
                  activeTaskID: activeTaskID, autovisorTaskID: autovisorTaskID, target: team)
        else { return }

        // Writes only workfolder.json (activeTeamID diff).
        await mutateWorkFolder { proj in
            proj.setActiveTeam(teamID)
        }

        guard let taskID = activeTaskID, let folderURL = workFolderURL else { return }

        // If engine is running, pause it first to cancel in-flight LLM and role tasks
        if let state = taskEngineStates[taskID],
           state == .running || state == .needsAcceptance || state == .needsSupervisorInput {
            await pauseRun(taskID: taskID)
        }

        // `pauseRun` is a LONG suspension — it awaits the running step's cancellation handler
        // (up to `LLMConstants.cancelHandlerTimeoutSeconds`), a recursive child-pause cascade
        // and a disk write. One click on Open Recent inside that window switches folders, and
        // `mutateTask` below would then bind the NEW folder's URL while `teamID`/`taskID` came
        // from the old one. Task ids are per-folder sequential ints, so the collision is the
        // norm (see `apply(_:)`): folder A's team id gets pinned onto folder B's task, and
        // `TeamSwitchPlanner.filteredSteps` deletes every step whose role isn't in A's roster
        // — an unrelated task's run history, on disk. Same guard, same reasoning as
        // `recoverStaleStatusesAcrossIndex`; checked synchronously, with no suspension point
        // before `mutateTask` binds the URL.
        guard workFolderURL == folderURL else { return }

        await mutateTask(taskID: taskID) { task in
            // Update task's preferred team so engine resolves correctly
            task.preferredTeamID = teamID

            // Abandon any transient generated team. `TeamResolution` (and thus
            // `resolvedTeam(for:)` / `buildChatMessages` / `makeStep`) checks
            // `generatedTeam` FIRST, so leaving it set would keep the engine
            // resolving the OLD generated roster while the run is re-pinned to
            // `teamID` below — minting steps / building prompts against the wrong
            // team (a dead run). The switch target is always a real folder team
            // (the generated placeholder is hidden from the picker), so the
            // transient is unconditionally stale here. Also align the task's
            // chat mode to the switched-to team (the getter falls back to
            // `storedIsChatMode` once the generated team is cleared).
            task.clearGeneratedTeam()
            task.setStoredChatMode(team.isChatMode)

            let roleIDs = Set(team.roles.map(\.id))
            RunService.mutateActiveRun(in: &task) { run in
                // Remove steps belonging to roles not in the new team
                run.steps = TeamSwitchPlanner.filteredSteps(run.steps, forTeamRoleIDs: roleIDs)

                run.roleStatuses = RunService.initialRoleStatuses(for: team.roles)
                run.teamID = teamID
                run.updatedAt = MonotonicClock.shared.now()
            }
        }

        // `clearGeneratedTeam()` above de-referenced the transient roster's
        // per-role override models — and this path flows through `mutateTask`,
        // which the `teamsChanged` residency trigger (a `mutateWorkFolder`
        // diff) never sees. Sweep explicitly, silent (housekeeping) — see
        // `sweepResidencyAfterEngineTransition`.
        await reconcileChatModelResidency()
    }
}

// MARK: - Agent Instructions Scan Key

/// Inputs of one `AgentInstructionsScanner.scan` call — the memo key for
/// `refreshAgentInstructions`' short-TTL skip. Any change to the folder or the
/// user's instruction overrides produces a different key, bypassing the memo.
nonisolated struct AgentInstructionsScanKey: Equatable {
    let root: URL
    let extraPaths: [String]
    let excludedPaths: [String]
    let injectedPaths: [String]
}

