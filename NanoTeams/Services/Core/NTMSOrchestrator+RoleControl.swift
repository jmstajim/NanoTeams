import Foundation

/// Role-level control: restart, finish advisory, accept, request revision, correct, skip waiting.
///
/// Every verb here writes and then follows up by task id — a wake, a resume, a re-read, a
/// dismissal retired. Each one belongs to the folder described when it began: it takes that
/// lifecycle at entry and asks it after every suspension (a step's cancellation, the write),
/// and once a folder transition has ended it, nothing follows — `NTMSTask.id` is per folder,
/// so the id would name the next folder's task of the same number. A write begun before the
/// transition lands in the folder the verb was asked in, as it would have.
extension NTMSOrchestrator {

    // MARK: - Role Control

    /// Restarts a role and cascades the reset to all downstream dependents.
    ///
    /// `actor` is who asks: `nil` for the person, else the Autovisor. It is recorded on the
    /// comment's step message, which is all that is left of it after the reset (`task_log`
    /// lists it from there — DEBTS D-M15).
    func restartRole(taskID: Int, roleID: String, comment: String?, by actor: AutovisorActor? = nil) async {
        let lifecycle = currentFolderLifecycle
        guard let (team, waitsForThePersonsResume) = await prepareRestartTarget(
            taskID: taskID, roleID: roleID, by: actor, within: lifecycle
        ) else { return }
        let roles = team.roles
        let roleName = roles.first(where: { $0.id == roleID })?.name ?? roleID
        let rolesToReset = Set([roleID]).union(ArtifactDependencyResolver.getDownstreamRoles(of: roleID, roles: roles))
        let engine = engineForTask(taskID)
        engine.cancelRoleTasks(for: rolesToReset)
        await cancelStepsForReset(taskID: taskID, rolesToReset: rolesToReset)
        guard isCurrentFolderLifecycle(lifecycle) else { return }
        await resetRolesAndSteps(
            taskID: taskID, primaryRoleID: roleID, rolesToReset: rolesToReset, comment: comment, by: actor
        )
        guard isCurrentFolderLifecycle(lifecycle) else { return }
        retireRoleBannerDismissals(taskID: taskID, roleIDs: rolesToReset)
        guard let resetRun = loadedTask(taskID)?.runs.last,
              resetRun.roleStatuses[roleID] == .idle,
              resetRun.steps.first(where: { $0.effectiveRoleID == roleID })?.status == .pending else {
            lastErrorMessage = "Couldn't restart '\(roleName)' — its task state changed during the reset. Please try again."
            return
        }
        await captureTaskSnapshots(
            Self.roundBoundarySnapshots(newRound: resetRun.round, ending: .restart),
            taskID: taskID, runID: resetRun.id, within: lifecycle, waitBudget: taskSnapshotWaitBudget
        )
        guard isCurrentFolderLifecycle(lifecycle), !waitsForThePersonsResume else { return }
        if engine.state == .pending {
            engine.start()
        } else {
            engine.notifyExternalEvent()
        }
    }

    private func prepareRestartTarget(
        taskID: Int, roleID: String, by actor: AutovisorActor?, within lifecycle: WorkFolderLifecycle
    ) async -> (team: Team, waitsForThePersonsResume: Bool)? {
        guard !roleID.hasPrefix(StepExecution.teamGenerationIDPrefix) else {
            lastErrorMessage = "Team generation isn't a role — restart doesn't apply. "
                + "Use Retry in the team panel to re-run generation."
            return nil
        }
        guard isCurrentFolderLifecycle(lifecycle) else {
            lastErrorMessage = "Cannot restart role while switching work folders."
            return nil
        }
        guard !isDormantAutovisorManagerTask(taskID) else { return nil }
        await ensureTaskLoaded(taskID)
        guard !isDormantAutovisorManagerTask(taskID) else { return nil }
        guard let task = loadedTask(taskID), task.runs.last != nil else {
            lastErrorMessage = "Couldn't restart the role — the task has no active run."
            return nil
        }
        if let snapshot,
           let strictTeam = TeamResolution.team(for: task, in: snapshot.projection),
           let refusal = RoleRosterGuard.refusal(roleID: roleID, team: strictTeam) {
            lastErrorMessage = refusal
            return nil
        }
        return (resolvedTeam(for: task), decisionWaitsForThePersonsResume(taskID: taskID, by: actor))
    }

    private func cancelStepsForReset(taskID: Int, rolesToReset: Set<String>) async {
        guard let run = loadedTask(taskID)?.runs.last else { return }
        for step in run.steps where rolesToReset.contains(step.effectiveRoleID) {
            await llmExecutionService.cancelStepExecution(stepID: step.id, taskID: taskID)
            clearStreamingPreview(stepID: step.id, taskID: taskID)
            contextFill.removeStep(stepID: step.id, taskID: taskID)
        }
    }

    private func resetRolesAndSteps(
        taskID: Int, primaryRoleID: String, rolesToReset: Set<String>,
        comment: String?, by actor: AutovisorActor?
    ) async {
        await mutateTask(taskID: taskID) { task in
            guard let runIndex = task.runs.indices.last else { return }
            let now = MonotonicClock.shared.now()
            task.closedAt = nil
            task.clearRecoveryPauseLatch()
            for resetRoleID in rolesToReset {
                if let stepIndex = task.runs[runIndex].steps.firstIndex(
                    where: { $0.effectiveRoleID == resetRoleID }
                ) {
                    let supervisorComment: String? =
                        (resetRoleID == primaryRoleID && !(comment ?? "").isEmpty)
                            ? MessageSourceContext.supervisorMessagePrefix + comment!
                            : nil
                    task.runs[runIndex].steps[stepIndex].reset(
                        supervisorComment: supervisorComment,
                        commentAuthorLabel: actor?.agentLabel,
                        commentIsFromAutomatedSupervisor: actor != nil
                    )
                }
                task.runs[runIndex].roleStatuses[resetRoleID] = .idle
            }
            task.runs[runIndex].round += 1
            task.runs[runIndex].roundStartedAt = now
            task.runs[runIndex].updatedAt = now
        }
    }

    /// The snapshots of a round boundary a restart or a revision makes: the end of the round it
    /// closed (none before round 1), then the start of `newRound`.
    nonisolated static func roundBoundarySnapshots(newRound: Int, ending phase: TaskSnapshotPhase) -> [TaskSnapshotRequest] {
        var requests: [TaskSnapshotRequest] = []
        if newRound > 1 {
            requests.append(TaskSnapshotRequest(round: newRound - 1, phase: phase))
        }
        requests.append(TaskSnapshotRequest(round: newRound, phase: .start))
        return requests
    }

    /// Whether a role decision by `actor` leaves the run asleep: the Autovisor's acceptance,
    /// request for changes, restart or finish on a task the person paused in the app is recorded
    /// and waits for their Resume (`isPausedInTheApp`). Each of those verbs woke the engine, and
    /// waking a paused engine resumes it — so until 2026-11-09 any of them lifted the person's
    /// Pause as a side effect, which a message or an answer no longer did. The person's own
    /// decision (`actor == nil`) wakes the run as it always did.
    func decisionWaitsForThePersonsResume(taskID: Int, by actor: AutovisorActor?) -> Bool {
        actor != nil && isPausedInTheApp(taskID: taskID)
    }

    /// Strict-pipeline hold for an approved change-request revision (see the
    /// `LLMStateDelegate` declaration). Every transitive downstream role still
    /// RUNNING on the revised role's now-stale output is cancelled and queued for
    /// revision so it cannot keep working in parallel with the upstream; the
    /// existing `startableRevisionRoleIDs` gating serializes the re-runs after the
    /// upstream produces a fresh artifact.
    ///
    /// The requester (`requesterRoleID`) is special: it triggered the change from
    /// inside its own running tool loop and is `await`-blocked in
    /// `handleChangeRequest`. Task-cancelling it would tear down its own context and
    /// leave its step `.running` forever — breaking `resetStepForRevision`, which
    /// acts only on `.done`/`.failed`. So the requester is NOT cancelled: only
    /// flagged `.revisionRequested`. Its loop finishes naturally to `.done` (the
    /// `handleRoleCompleted` `.working` guard stops that completion from clobbering
    /// the flag), and it is gated behind the revised target so it re-runs last.
    ///
    /// `requesterRoleID` is a role id (== `StepExecution.id` == `effectiveRoleID`),
    /// the SAME namespace as `runningRoleIDs`, so the `roleID != requesterRoleID`
    /// comparison is sound. A `requesterRoleID` absent from `runningRoleIDs` (the
    /// requester wasn't a downstream consumer of the target — so it correctly should
    /// NOT re-run) just means every entry is treated as a peer.
    func holdDownstreamForRevision(
        taskID: Int,
        runningRoleIDs: [String],
        requesterRoleID: String,
        within lifecycle: WorkFolderLifecycle
    ) async {
        guard !runningRoleIDs.isEmpty,
              isCurrentFolderLifecycle(lifecycle),
              !isDormantAutovisorManagerTask(taskID) else { return }
        let engine = engineForTask(taskID)
        let peers = runningRoleIDs.filter { $0 != requesterRoleID }
        await cancelPeerRoleTasks(engine: engine, taskID: taskID, peers: peers)
        guard isCurrentFolderLifecycle(lifecycle) else { return }
        await queueRolesForRevision(taskID: taskID, runningRoleIDs: runningRoleIDs, requesterRoleID: requesterRoleID)
        guard isCurrentFolderLifecycle(lifecycle) else { return }
        reportStrandedRevisionPeers(taskID: taskID, peers: peers)
        retireRoleBannerDismissals(taskID: taskID, roleIDs: runningRoleIDs)
        if engine.state != .running && engine.state != .pending {
            engine.notifyExternalEvent()
        }
    }

    private func cancelPeerRoleTasks(engine: TeamEngine, taskID: Int, peers: [String]) async {
        guard !peers.isEmpty else { return }
        engine.cancelRoleTasks(for: Set(peers))
        guard let run = loadedTask(taskID)?.runs.last else { return }
        for step in run.steps where peers.contains(step.effectiveRoleID) {
            await llmExecutionService.cancelStepExecution(stepID: step.id, taskID: taskID)
            clearStreamingPreview(stepID: step.id, taskID: taskID)
        }
    }

    private func queueRolesForRevision(taskID: Int, runningRoleIDs: [String], requesterRoleID: String) async {
        await mutateTask(taskID: taskID) { task in
            guard let runIndex = task.runs.indices.last else { return }
            let now = MonotonicClock.shared.now()
            for roleID in runningRoleIDs {
                guard let stepIndex = task.runs[runIndex].steps.firstIndex(
                    where: { $0.effectiveRoleID == roleID }
                ) else { continue }
                if roleID != requesterRoleID {
                    task.runs[runIndex].steps[stepIndex].status = .done
                    task.runs[runIndex].steps[stepIndex].completedAt = now
                }
                task.runs[runIndex].roleStatuses[roleID] = .revisionRequested
                task.runs[runIndex].steps[stepIndex].updatedAt = now
            }
            task.runs[runIndex].updatedAt = now
        }
    }

    private func reportStrandedRevisionPeers(taskID: Int, peers: [String]) {
        guard let run = loadedTask(taskID)?.runs.last else { return }
        let stranded = peers.filter { peer in
            run.steps.contains(where: { $0.effectiveRoleID == peer })
                && run.roleStatuses[peer] != .revisionRequested
        }
        if !stranded.isEmpty {
            lastErrorMessage = "Revision hold incomplete — downstream role(s) \(stranded.joined(separator: ", ")) were cancelled but not queued for revision. Please restart the affected role(s)."
        }
    }

    /// Finishes an advisory role immediately — sets step and role to `.done`.
    /// Can be called at any point once the role is ready or working. Fire-and-forget
    /// wrapper around `finishAdvisoryRoleAwaiting` for UI call sites (button actions).
    func finishAdvisoryRole(taskID: Int, roleID: String) {
        Task { _ = await self.finishAdvisoryRoleAwaiting(taskID: taskID, roleID: roleID) }
    }

    /// Awaitable core of advisory finish. Returns `true` iff a matching step was
    /// found and set to `.done` — so callers that need a real outcome (the Folder
    /// Manager's `finish_advisory`) can report success/failure instead of assuming
    /// the fire-and-forget `Task` succeeded.
    ///
    /// Once a folder transition has ended the lifecycle the finish began in, the verdict is the
    /// write's own — whether the closure found the step — since the task id would read the next
    /// folder's task, and the wake does not happen.
    @discardableResult
    func finishAdvisoryRoleAwaiting(taskID: Int, roleID: String, by actor: AutovisorActor? = nil) async -> Bool {
        let lifecycle = currentFolderLifecycle
        // Read before the finish: finishing the step the Pause parked can leave none paused.
        let waitsForThePersonsResume = decisionWaitsForThePersonsResume(taskID: taskID, by: actor)
        // 1. Cancel running LLM task if step is active. Resolve by `effectiveRoleID` —
        // the same predicate stages 2/3 use — so cancel and mutate can't target
        // different steps when a role has (legacy) duplicate effectiveRoleIDs; the
        // `stepsByRoleBaseID()` dict kept the LAST such step while the mutation keeps
        // the FIRST.
        if let step = loadedTask(taskID)?.runs.last?.steps.first(where: { $0.effectiveRoleID == roleID }) {
            await llmExecutionService.cancelStepExecution(stepID: step.id, taskID: taskID)
            clearStreamingPreview(stepID: step.id, taskID: taskID)
            guard isCurrentFolderLifecycle(lifecycle) else { return false }
        }

        // 2. Mutate: step → .done, role → .done
        var finishedTheStep = false
        await mutateTask(taskID: taskID) { task in
            RunService.mutateActiveRun(in: &task) { run in
                if let s = run.steps.firstIndex(where: { $0.effectiveRoleID == roleID }) {
                    run.steps[s].status = .done
                    run.steps[s].completedAt = MonotonicClock.shared.now()
                    finishedTheStep = true
                }
                run.roleStatuses[roleID] = .done
                run.updatedAt = MonotonicClock.shared.now()
            }
        }
        guard isCurrentFolderLifecycle(lifecycle) else { return finishedTheStep }

        // 3. Wake engine to check completion / start dependents. Total (creates the engine after
        // a restart, starts a `.pending` one) — the raw `taskEngines[taskID]?` this replaced was
        // a silent no-op exactly when no engine existed, which is the post-restart shape this
        // method is reachable in from the graph node menu on a `.ready` advisory role.
        // `wakeEngine`'s `runs.last` guard is load-bearing HERE specifically: this method has no
        // run guard of its own (pinned by `FinishAdvisoryRoleTests.testFinishAdvisoryRole_noRuns_doesNotCrash`).
        // Not on a task the person paused: the finish stands, and their Resume runs on from it.
        if !waitsForThePersonsResume { wakeEngine(taskID: taskID) }

        // Verify the step actually reached .done (mutateTask returning true means
        // "persisted", not "did something" — CLAUDE.md §7).
        return loadedTask(taskID)?.runs.last?.steps
            .first(where: { $0.effectiveRoleID == roleID })?.status == .done
    }

    /// Supervisor accepts a role's work, advancing it to `.accepted`.
    /// Returns `true` if the role was accepted and persisted successfully.
    func acceptRole(taskID: Int, roleID: String) async -> Bool {
        await acceptRole(taskID: taskID, roleID: roleID, by: nil)
    }

    /// `actor` is who accepts: `nil` for the person, else the Autovisor — whose acceptance names
    /// it on the timeline and, on a task the person paused in the app, waits for their Resume
    /// (`decisionWaitsForThePersonsResume`).
    func acceptRole(taskID: Int, roleID: String, by actor: AutovisorActor?) async -> Bool {
        let lifecycle = currentFolderLifecycle
        let waitsForThePersonsResume = decisionWaitsForThePersonsResume(taskID: taskID, by: actor)
        guard let task = loadedTask(taskID), let run = task.runs.last else {
            lastErrorMessage = "Cannot accept role: task \(taskID) has no active run."
            return false
        }
        // Only a role genuinely awaiting acceptance (`.needsAcceptance`) can be accepted.
        // Pre-check (NOT inside the closure): `mutateTask == true` means "persisted", not
        // "mutated" (CLAUDE.md §7), so validating inside and skipping the write would still
        // return true. Both UI accept paths already gate on `.needsAcceptance`, so this only
        // makes the Autovisor's `manage_role accept` honest — accepting an already-`.done`
        // role no longer overwrites `.done` → `.accepted` and falsely reports success.
        if let reason = AcceptanceService.validateAcceptance(roleID: roleID, roleStatuses: run.roleStatuses) {
            lastErrorMessage = reason
            return false
        }
        let trimmedAuthor = actor?.agentLabel?.trimmingCharacters(in: .whitespacesAndNewlines)
        let success = await mutateTask(taskID: taskID) { task in
            RunService.mutateActiveRun(in: &task) { run in
                let now = MonotonicClock.shared.now()
                run.roleStatuses[roleID] = .accepted
                if let trimmedAuthor, !trimmedAuthor.isEmpty {
                    run.supervisorEvents.append(SupervisorTimelineEvent(
                        createdAt: now,
                        kind: .roleAccepted,
                        authorLabel: trimmedAuthor,
                        roleID: roleID
                    ))
                }
                run.updatedAt = now
            }
        }
        guard success else { return false }
        // The acceptance stands in the folder it was given in; what follows is that folder's.
        guard isCurrentFolderLifecycle(lifecycle) else { return true }
        retireRoleBannerDismissals(taskID: taskID, roleIDs: [roleID])
        // Total wake. Worse than the revision case if it no-ops: `.accepted` is
        // `isComplete: true`, so the role leaves every attention surface (the Watchtower banner
        // self-dismisses, the acceptance card vanishes) while the released mid-pipeline gate
        // lands in a dead engine — nothing left on screen says the pipeline stalled.
        // Not on a task the person paused: the acceptance stands, and their Resume runs it.
        if !waitsForThePersonsResume { wakeEngine(taskID: taskID) }
        return true
    }

    /// Supervisor corrects an active role while the task is paused.
    /// Two branches distinguished by `step.needsSupervisorInput` (set before pause):
    /// - **Branch A** — step was waiting for Supervisor input when paused. Route through
    ///   `answerSupervisorQuestion` with a "Supervisor Feedback: …" prefix so the existing
    ///   supervisor-continuation path replays the step's `wireTranscript` and appends the
    ///   answer turn, then resume the run if the answer left it paused.
    ///
    /// Either branch RESUMES, whoever paused the task: a correction is an explicit verb — it needs
    /// a paused task and exists to continue it — like `control_task resume`, and unlike an
    /// automated message or answer, which leaves a person's Pause standing. Until 2026-11-09
    /// branch A answered without naming the corrector: the Autovisor's correction of a person's
    /// Pause reported "corrected" and left the task paused, and an external agent's own was told
    /// back to it as somebody else's Resume.
    /// - **Branch B** — step was mid-stream (`.running`) when paused. Append the feedback
    ///   to `step.messages` and set `revisionComment` as the artifact-completion gate.
    ///   On resume `runStep` normally replays a transcript: the cancellation arm DOES
    ///   persist one (`LLMExecutionService+StepLifecycle`'s `catch is CancellationError`),
    ///   so `ConversationReplay.resume` returns it and the revision-continuation branch
    ///   appends the feedback turn and its `.supervisorFeedback` bubble. Only a step
    ///   paused before it ever completed a request has neither a transcript nor an
    ///   `llmConversation`; there `PromptBuilder` relays the `StepMessage` appended here
    ///   as the wire copy and the send site records the bubble separately.
    ///   (This paragraph claimed the opposite — "cancellation did not persist a terminal
    ///   transcript arm, so `runStep` will rebuild from `step.messages`" — from before
    ///   `wireTranscript` existed. CLAUDE.md #79.)
    ///
    /// In both branches the step's current `status` is `.paused` (set by `pauseStep`).
    /// The needsSupervisorInput flag disambiguates what it was doing pre-pause.
    func correctRole(taskID: Int, roleID: String, comment: String) async {
        await correctRole(taskID: taskID, roleID: roleID, comment: comment, by: nil)
    }

    /// `actor` is who corrects: `nil` for the person, else the Autovisor — recorded on the
    /// correction, whichever branch carries it (DEBTS D-M15). Until 2026-11-07 only an external
    /// agent's label was, so the built-in manager's correction of a parked step was filed as
    /// the person's answer.
    func correctRole(taskID: Int, roleID: String, comment: String, by actor: AutovisorActor?) async {
        let lifecycle = currentFolderLifecycle
        let trimmed = MessageSourceContext.rawFeedback(comment)
        guard let step = validateCorrectRoleTarget(
            taskID: taskID, roleID: roleID, trimmed: trimmed, within: lifecycle
        ) else { return }
        let effectiveAuthor = Self.normalizedActorAuthor(actor)
        if step.needsSupervisorInput {
            await applyParkedQuestionCorrection(
                step: step, taskID: taskID, trimmed: trimmed,
                actor: actor, author: effectiveAuthor, within: lifecycle
            )
            return
        }
        await applyMidStreamCorrection(
            stepID: step.id, taskID: taskID, trimmed: trimmed,
            actor: actor, author: effectiveAuthor, within: lifecycle
        )
    }

    private func validateCorrectRoleTarget(
        taskID: Int,
        roleID: String,
        trimmed: String,
        within lifecycle: WorkFolderLifecycle
    ) -> StepExecution? {
        guard isCurrentFolderLifecycle(lifecycle) else {
            lastErrorMessage = "Cannot correct role while switching work folders."
            return nil
        }
        guard taskEngineStates[taskID] == .paused else {
            lastErrorMessage = "Correct Role requires the task to be paused."
            return nil
        }
        guard !trimmed.isEmpty else {
            lastErrorMessage = "Correction text cannot be empty."
            return nil
        }
        guard let run = loadedTask(taskID)?.runs.last,
              let step = run.steps.first(where: { $0.effectiveRoleID == roleID && $0.status == .paused })
        else {
            lastErrorMessage = "Could not apply correction — role is no longer paused or step is missing."
            return nil
        }
        return step
    }

    private static func normalizedActorAuthor(_ actor: AutovisorActor?) -> String? {
        guard let trimmed = actor?.agentLabel?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else { return nil }
        return trimmed
    }

    private func applyParkedQuestionCorrection(
        step: StepExecution,
        taskID: Int,
        trimmed: String,
        actor: AutovisorActor?,
        author: String?,
        within lifecycle: WorkFolderLifecycle
    ) async {
        let submission = step.supervisorInquiry.map { _ in
            SupervisorInquirySubmission(answer: SupervisorInquiryAnswer(), note: trimmed)
        }
        let corrector = actor?.controlActor ?? .person
        let answered = await answerSupervisorQuestion(
            stepID: step.id, taskID: taskID,
            answer: MessageSourceContext.supervisorFeedbackPrefix + trimmed,
            origin: actor != nil ? .automated : .supervisor,
            submission: submission,
            author: author,
            by: corrector,
            within: lifecycle,
            isFeedback: true
        )
        guard answered, isCurrentFolderLifecycle(lifecycle), taskEngineStates[taskID] == .paused else { return }
        await resumeRun(taskID: taskID, by: corrector)
    }

    private func applyMidStreamCorrection(
        stepID: String,
        taskID: Int,
        trimmed: String,
        actor: AutovisorActor?,
        author: String?,
        within lifecycle: WorkFolderLifecycle
    ) async {
        let applied = await mutateTask(taskID: taskID) { task in
            guard let runIndex = task.runs.indices.last,
                  let stepIndex = task.runs[runIndex].steps.firstIndex(
                      where: { $0.id == stepID && $0.status == .paused }
                  )
            else { return }
            Self.recordSupervisorRevisionComment(
                trimmed,
                author: author,
                isAutomated: actor != nil,
                runIndex: runIndex,
                stepIndex: stepIndex,
                in: &task
            )
        }
        guard isCurrentFolderLifecycle(lifecycle) else { return }
        if applied,
           let updated = loadedTask(taskID)?.runs.last?.steps.first(where: { $0.id == stepID }),
           updated.revisionComment == trimmed {
            await resumeRun(taskID: taskID, by: actor?.controlActor ?? .person)
        } else {
            lastErrorMessage = "Correction could not be applied — step state changed."
        }
    }

    private static func recordSupervisorRevisionComment(
        _ comment: String,
        author: String?,
        isAutomated: Bool,
        runIndex: Int,
        stepIndex: Int,
        in task: inout NTMSTask
    ) {
        task.runs[runIndex].steps[stepIndex].messages.append(StepMessage(
            role: .supervisor,
            content: MessageSourceContext.supervisorFeedbackPrefix + comment,
            authorLabel: author,
            isFromAutomatedSupervisor: isAutomated
        ))
        // Raw comment — see MessageSourceContext.supervisorFeedbackPrefix for the
        // single-application contract (prefix attached once where it reaches the LLM).
        task.runs[runIndex].steps[stepIndex].revisionComment = comment
        task.runs[runIndex].steps[stepIndex].revisionCommentAuthor = author
        task.runs[runIndex].steps[stepIndex].revisionCommentIsFromAutomatedSupervisor = isAutomated
        task.runs[runIndex].steps[stepIndex].updatedAt = MonotonicClock.shared.now()
        task.runs[runIndex].updatedAt = MonotonicClock.shared.now()
    }

    /// Supervisor requests changes for a role, appending feedback and transitioning to `.revisionRequested`.
    ///
    /// Requires the role's step to be `.done` or `.failed` — the only states
    /// `resetStepForRevision` can act on. Any other status fails loudly via
    /// `lastErrorMessage`: without the gate, flipping a live step to
    /// `.revisionRequested` makes the engine's revision branch call `runStep` on a
    /// step that never reset, spawning a second concurrent LLM execution into the
    /// same step. The Autovisor `manage_role(request_changes)` wrapper converts the
    /// surfaced error into a failure envelope (honest-results contract).
    func requestRevision(taskID: Int, roleID: String, comment: String) async {
        await requestRevision(taskID: taskID, roleID: roleID, comment: comment, by: nil)
    }

    /// `actor` is who asks: `nil` for the person, else the Autovisor — recorded on the feedback
    /// and carried to the turn the step re-enters with (DEBTS D-M15).
    func requestRevision(taskID: Int, roleID: String, comment: String, by actor: AutovisorActor?) async {
        let lifecycle = currentFolderLifecycle
        let waitsForThePersonsResume = decisionWaitsForThePersonsResume(taskID: taskID, by: actor)
        let raw = MessageSourceContext.rawFeedback(comment)
        guard let step = validateRevisionRequest(taskID: taskID, roleID: roleID, rawComment: raw) else { return }
        let applied = await applyRevisionMutation(
            taskID: taskID, roleID: roleID, stepID: step.id, raw: raw, actor: actor
        )
        guard isCurrentFolderLifecycle(lifecycle) else { return }
        guard applied else {
            lastErrorMessage = "Could not request changes from '\(roleID)' — step state changed."
            return
        }
        retireRoleBannerDismissals(taskID: taskID, roleIDs: [roleID])
        if let currentRun = loadedTask(taskID)?.runs.last {
            await captureTaskSnapshots(
                Self.roundBoundarySnapshots(newRound: currentRun.round, ending: .revision),
                taskID: taskID, runID: currentRun.id, within: lifecycle, waitBudget: taskSnapshotWaitBudget
            )
        }
        guard isCurrentFolderLifecycle(lifecycle), !waitsForThePersonsResume else { return }
        if !wakeEngine(taskID: taskID) {
            lastErrorMessage = "Changes were requested from '\(roleID)', but the run couldn't be "
                + "resumed right now — press Resume on the task."
        }
    }

    private func applyRevisionMutation(
        taskID: Int,
        roleID: String,
        stepID: String,
        raw: String,
        actor: AutovisorActor?
    ) async -> Bool {
        let effectiveAuthor = Self.normalizedActorAuthor(actor)
        let persisted = await mutateTask(taskID: taskID) { task in
            guard let runIndex = task.runs.indices.last,
                  let stepIndex = task.runs[runIndex].steps.firstIndex(where: {
                      $0.id == stepID && ($0.status == .done || $0.status == .failed)
                  }) else { return }
            task.runs[runIndex].roleStatuses[roleID] = .revisionRequested
            task.runs[runIndex].round += 1
            task.runs[runIndex].roundStartedAt = MonotonicClock.shared.now()
            Self.recordSupervisorRevisionComment(
                raw, author: effectiveAuthor, isAutomated: actor != nil,
                runIndex: runIndex, stepIndex: stepIndex, in: &task
            )
        }
        return persisted
            && loadedTask(taskID)?.runs.last?.steps.first(where: { $0.id == stepID })?.revisionComment == raw
    }

    private func validateRevisionRequest(taskID: Int, roleID: String, rawComment: String) -> StepExecution? {
        guard !rawComment.isEmpty else {
            lastErrorMessage = "Revision comment cannot be empty."
            return nil
        }
        guard !roleID.hasPrefix(StepExecution.teamGenerationIDPrefix) else {
            lastErrorMessage = "Team generation isn't a role — request changes doesn't apply. "
                + "Use Retry in the team panel to re-run generation."
            return nil
        }
        guard loadedTask(taskID)?.closedAt == nil else {
            lastErrorMessage = "Task #\(taskID) is closed — use restart to reopen the task and "
                + "re-run the role (it also resets the roles downstream of it)."
            return nil
        }
        if let task = loadedTask(taskID), let snapshot,
           let strictTeam = TeamResolution.team(for: task, in: snapshot.projection),
           let refusal = RoleRosterGuard.refusal(roleID: roleID, team: strictTeam) {
            lastErrorMessage = refusal
            return nil
        }
        guard let step = loadedTask(taskID)?.runs.last?.steps.first(where: { $0.effectiveRoleID == roleID }),
              step.status == .done || step.status == .failed else {
            lastErrorMessage = "Cannot request changes from '\(roleID)' — the role has no completed work to revise."
            return nil
        }
        return step
    }
    // MARK: - Watchtower dismissal retirement

    /// Event-driven half of the dismissal lifecycle: the moment the state that
    /// produced a banner is CONSUMED (acceptance granted, revision requested, role
    /// restarted, failed run revived), any stored dismissal for that step's banners
    /// has done its job and must not outlive it. The sampling GC
    /// (`WatchtowerInboxBuilder.staleDismissals`) cannot express this rule: it only
    /// expires a key whose banner is ABSENT while the task is loaded (or whose task is
    /// gone from the index), so a dismissal
    /// surviving into the NEXT instance of the same banner — the same step failing
    /// again after a restart, a second acceptance round after a revision — would
    /// suppress a banner nobody has read. Retiring both families together is
    /// deliberate: absent keys are a no-op, and the transitions that consume one
    /// state routinely produce the other.
    func retireRoleBannerDismissals(taskID: Int, roleIDs: some Sequence<String>) {
        guard let workFolderID = snapshot?.projection.id else { return }
        let steps = loadedTask(taskID)?.runs.last?.steps ?? []
        var keys: Set<WatchtowerDismissKey> = []
        for roleID in roleIDs {
            let stepID = steps.first(where: { $0.effectiveRoleID == roleID })?.id ?? roleID
            keys.insert(.acceptance(taskID: taskID, stepID: stepID))
            keys.insert(.failed(taskID: taskID, stepID: stepID))
        }
        configuration.undismissNotifications(workFolderID: workFolderID, keys: keys)
    }

    /// The question family's half of the same rule: the answer is the event that
    /// CONSUMES a `.supervisorInput` banner, so the dismissal of exactly that banner
    /// retires with it. The sampling GC (`WatchtowerInboxBuilder.staleDismissals`)
    /// reclaims a key only on positive evidence — its task LOADED and the banner ABSENT
    /// at a refresh, or the task gone from the index — and it samples from ONE place,
    /// `WatchtowerView.refreshNotifications`, which exists only while the Watchtower is
    /// the selected detail view. That rule has two gaps this closes. A flag-only
    /// escalation is keyed on its TEXT, so a key that outlives its answer is
    /// born-dismissing the next same-text escalation, which makes the key ACTIVE again
    /// before any refresh can see it absent. And a chat session lived in the TeamBoard
    /// never mounts the Watchtower: `MainLayoutView` read-dismisses each UUID-keyed
    /// question that arrives while the Supervisor is viewing that chat, every answer
    /// strands that key, and nothing reclaims them until the Watchtower is next shown
    /// with the task still resident — evicted or relaunched first, they wait until it
    /// is. `key` is the identity captured BEFORE the answer landed
    /// (`SupervisorQuestionInbox.dismissKey(forStep:taskID:)`) — afterwards the step no longer
    /// knows which banner it showed. It already carries the task scope. Absent key ⇒
    /// no write (`StoreConfiguration` guards on `contains`).
    func retireSupervisorInputDismissal(key: WatchtowerDismissKey, workFolderID: UUID?) {
        guard let workFolderID else { return }
        configuration.undismissNotification(workFolderID: workFolderID, key: key)
    }

    #if DEBUG
    func holdDownstreamForRevision(taskID: Int, runningRoleIDs: [String], requesterRoleID: String) async {
        let lifecycle = currentFolderLifecycle
        await holdDownstreamForRevision(
            taskID: taskID, runningRoleIDs: runningRoleIDs, requesterRoleID: requesterRoleID,
            within: lifecycle)
    }
    #endif

}
