import Foundation

/// Step execution: run, pause, answer Supervisor questions, find/create steps.
extension NTMSOrchestrator {

    // MARK: - Step Execution

    /// Synchronous variant for `LLMStateDelegate.setLastErrorMessageForUI`.
    /// Surfaces a user-visible error banner (auto-dismissing, red).
    func setLastErrorMessageForUI(_ message: String) {
        lastErrorMessage = message
    }

    /// Synchronous variant for `LLMStateDelegate.setLastInfoMessageForUI`.
    /// Surfaces a user-visible info banner (auto-dismissing, neutral style).
    // periphery:ignore - protocol conformance (LLMStateDelegate)
    func setLastInfoMessageForUI(_ message: String) {
        lastInfoMessage = message
    }

    /// `LLMStateDelegate.reportPrefixCacheMiss`. The service detects the miss; every user-visible
    /// surface is owned here.
    ///
    /// The count always moves — that is the always-on surface, and it is idempotent under
    /// repetition, which the 4-second single-slot banner is not. The banner fires only when
    /// `PrefixCacheReporter` says this miss earns one (once per task+run+cause, on-screen task
    /// only).
    // periphery:ignore - protocol conformance (LLMStateDelegate)
    func reportPrefixCacheMiss(_ miss: PrefixCacheMiss) {
        guard let message = prefixCacheReporter.report(miss) else { return }
        lastErrorMessage = message
    }

    /// Registers a request against a prompt-prefix chain on behalf of a taskless service that
    /// has no ledger of its own. Routes to THIS orchestrator's execution service — never a
    /// global (CLAUDE.md Swift Style #49), which is the whole reason the ledger is an injected
    /// instance rather than a singleton.
    func recordPrefixChainForTasklessCall(
        owner: LLMCallOwner, config: LLMConfig, messages: [ChatMessage]
    ) async {
        _ = await llmExecutionService.prefixLedger.record(
            baseURL: config.baseURLString,
            model: config.modelName,
            owner: owner,
            messages: messages,
            toolSchemaText: "")
    }

    /// Marks a step running and starts its execution — for every caller: a resume's branches,
    /// the engine's role start, a correction.
    ///
    /// `TaskEngineStoreAdapter` passes the lifecycle the engine was created in (`within:`), while
    /// direct callers pass `callerLifecycle` (or default to `currentFolderLifecycle`). The step
    /// starts in that lifecycle, asked before the mark and again
    /// between the mark and the execution: the mark awaits its write, and an execution started
    /// after a folder transition began would run for a folder whose engines that transition has
    /// stopped — writing through whatever folder is open, under a `TaskStepKey` the next folder's
    /// same-numbered task may hold.
    func runStep(stepID: String, taskID: Int, within callerLifecycle: WorkFolderLifecycle? = nil) async {
        let lifecycle = callerLifecycle ?? currentFolderLifecycle
        guard isCurrentFolderLifecycle(lifecycle) else { return }
        guard let task = loadedTask(taskID) else { return }
        guard let runIndex = task.runs.indices.last else { return }
        guard task.runs[runIndex].steps.contains(where: { $0.id == stepID }) else { return }

        await mutateTask(taskID: taskID) { task in
            StepExecutionService.markStepRunning(stepID: stepID, in: &task)
        }
        guard isCurrentFolderLifecycle(lifecycle) else { return }

        if let updatedTask = loadedTask(taskID),
           let updatedRunIndex = updatedTask.runs.indices.last,
           let updatedStepIndex = updatedTask.runs[updatedRunIndex].steps.firstIndex(where: { $0.id == stepID }) {
            llmExecutionService.startStepExecution(
                stepID: stepID,
                taskID: taskID,
                task: updatedTask,
                runIndex: updatedRunIndex,
                stepIndex: updatedStepIndex
            )
        }
    }

    func pauseStep(stepID: String, taskID: Int) async {
        await llmExecutionService.cancelStepExecution(stepID: stepID, taskID: taskID)

        await mutateTask(taskID: taskID) { task in
            StepExecutionService.pauseStep(stepID: stepID, in: &task)
        }
    }

    /// Submits a Supervisor answer. Returns `true` on success, `false` if attachment finalization failed.
    /// `origin` names who is resolving the park (``SupervisorAnswerOrigin``): `.automated`
    /// flags answers produced by an automated supervisor path (a delegating parent role, the
    /// Autovisor's `answer_task_question`) so the activity feed shows the "Auto-answered"
    /// badge only for those; human call sites use the default `.supervisor`.
    /// - Parameter submission: what a HUMAN's questionnaire card produced — the decisions, and
    ///   the prose they typed beside the form. Non-nil ONLY when the step is actually parked on
    ///   a questionnaire and a person answered it; the automated paths reply in prose and leave
    ///   it nil, and that prose is read back against the questionnaire at the one seam both
    ///   origins pass through (`StepMessagingService.answerSupervisorQuestion`). Note that
    ///   `answer` and `submission.note` are different strings by design: the first is the
    ///   assembled reply the model receives, the second the words the Supervisor typed.
    @discardableResult
    func answerSupervisorQuestion(
        stepID: String,
        taskID: Int,
        answer: String,
        attachments: [StagedAttachment] = [],
        origin: SupervisorAnswerOrigin = .supervisor,
        submission: SupervisorInquirySubmission? = nil,
        author: String? = nil,
        by answerer: ControlActor? = nil,
        within callerLifecycle: WorkFolderLifecycle? = nil,
        isFeedback: Bool = false
    ) async -> Bool {
        // The answer belongs to the folder described now. Its write suspends, and once a folder
        // transition has ended this lifecycle the task id names the next folder's task of the
        // same number: the answer stands where it was given, and nothing follows it — no
        // banner, no resume, no ledger, no dismissal retired. The unread marker is keyed by the
        // folder's own id, taken here, so it is retired for the right task either way.
        let lifecycle = callerLifecycle ?? currentFolderLifecycle
        guard isCurrentFolderLifecycle(lifecycle),
              !isDormantAutovisorManagerTask(taskID)
        else { return false }
        let workFolderID = snapshot?.projection.id
        let answerer = resolveQuestionAnswerer(origin: origin, explicit: answerer)
        let leavesThePauseStanding = answerer.isAutomated && isPausedInTheApp(taskID: taskID)
        let pauseStands = taskHasStandingPause(taskID: taskID)

        guard let finalPaths = finalizeAnswerAttachments(attachments, taskID: taskID) else {
            return false
        }

        // Capture whether the closure actually located the step. `mutateTask` itself
        // returns `true` for "persisted" even when the closure short-circuits
        // (CLAUDE.md §7), so we relay applied-state via this captured flag.
        var applied = false
        var answeredBannerKey: WatchtowerDismissKey?
        await mutateTask(taskID: taskID) { task in
            answeredBannerKey = task.locateStepInLatestRun(stepID: stepID)
                .flatMap(task.step(at:))
                .flatMap { SupervisorQuestionInbox.dismissKey(forStep: $0, taskID: taskID) }
            applied = StepMessagingService.answerSupervisorQuestion(
                stepID: stepID,
                answer: answer,
                attachmentPaths: finalPaths,
                origin: origin,
                submission: submission,
                author: author,
                keepingPause: pauseStands,
                isFeedback: isFeedback,
                in: &task
            )
        }
        guard applied else {
            if isCurrentFolderLifecycle(lifecycle) {
                lastErrorMessage = "This question is no longer active — the role may have been restarted. Please pick another recipient and try again."
            }
            return false
        }

        retireQuestionMarkers(workFolderID: workFolderID, taskID: taskID, bannerKey: answeredBannerKey)
        guard isCurrentFolderLifecycle(lifecycle) else { return true }
        noteSupervisorQuestionResolved(taskID: taskID)
        await resumeOrNotifyAfterAnswer(
            taskID: taskID, answerer: answerer, leavesThePauseStanding: leavesThePauseStanding
        )
        return true
    }

    private func resolveQuestionAnswerer(
        origin: SupervisorAnswerOrigin,
        explicit: ControlActor?
    ) -> ControlActor {
        if let explicit { return explicit }
        return origin == .automated ? .builtInAutovisor : .person
    }

    private func taskHasStandingPause(taskID: Int) -> Bool {
        loadedTask(taskID).flatMap { autovisorPauseReason(of: $0) } != nil
    }

    private func finalizeAnswerAttachments(
        _ attachments: [StagedAttachment],
        taskID: Int
    ) -> [String]? {
        guard let workFolderRoot = workFolderURL, !attachments.isEmpty else { return [] }
        do {
            return try repository.finalizeAttachments(
                at: workFolderRoot,
                taskID: taskID,
                stagedEntries: attachments.map {
                    (path: $0.stagedRelativePath, isProjectReference: $0.isProjectReference)
                }
            )
        } catch {
            lastErrorMessage = "Failed to finalize attachments: \(error.localizedDescription)"
            return nil
        }
    }

    private func retireQuestionMarkers(
        workFolderID: UUID?,
        taskID: Int,
        bannerKey: WatchtowerDismissKey?
    ) {
        if let workFolderID {
            configuration.unmarkTaskSeen(workFolderID: workFolderID, taskID: taskID)
        }
        if let bannerKey {
            retireSupervisorInputDismissal(key: bannerKey, workFolderID: workFolderID)
        }
    }

    private func resumeOrNotifyAfterAnswer(
        taskID: Int,
        answerer: ControlActor,
        leavesThePauseStanding: Bool
    ) async {
        let engineState = taskEngineStates[taskID] ?? .pending
        if engineState == .paused || engineState == .needsSupervisorInput {
            let pausedMeanwhile = answerer.isAutomated && isPausedInTheApp(taskID: taskID)
            if !leavesThePauseStanding && !pausedMeanwhile {
                await resumeRun(taskID: taskID, by: answerer)
            }
        } else if engineState != .done && engineState != .failed {
            taskEngines[taskID]?.notifyExternalEvent()
        }
    }

    /// Asks a parked role to re-ask its plain question as a questionnaire.
    ///
    /// The Supervisor pressed `[ Ask as form ]` instead of answering. There is exactly one way
    /// to reach a parked step — the tool result of its own `ask_supervisor` — so this rides the
    /// same seam an answer does, and the directive's own first sentence tells the role that the
    /// slot it is reading is not a decision.
    ///
    /// The origin is `.questionnaireRequest`, which is what keeps the directive out of the
    /// Supervisor's voice everywhere it is later read — the feed row, `conversation_log.md`,
    /// and the run summary other roles are shown. No attachments either: this is a request to
    /// re-ask, not a reply.
    ///
    /// - Parameter note: what the Supervisor had already typed in the answer field, which
    ///   narrows the form the role is about to write. Empty or blank is the common case.
    /// - Returns: `false` when nothing is waiting, when the step parked on a questionnaire, or
    ///   when the park is not the role's own ask. Fail-closed against the SAME policy the
    ///   button reads, so an API caller cannot reach a state the UI refuses to offer: a
    ///   directive on a form would go to `SupervisorInquiryReply.compose` and be read back with
    ///   the grammar written for a model's `Q2: 1, 3` reply, and a directive on an app-raised
    ///   park would open by telling a role its question went unanswered when it asked none.
    @discardableResult
    func requestQuestionnaire(stepID: String, taskID: Int, note: String? = nil) async -> Bool {
        guard
            let step = loadedTask(taskID)
                .flatMap({ task in
                    task.locateStepInLatestRun(stepID: stepID).flatMap(task.step(at:))
                })
        else {
            lastErrorMessage =
                "This question is no longer active — the role may have been restarted."
            return false
        }
        guard
            SupervisorQuestionnaireRequest.isAvailable(
                inquiry: step.supervisorInquiry, askCallID: step.activeSupervisorQuestionID)
        else {
            lastErrorMessage = Self.questionnaireRefusal(for: step)
            return false
        }
        return await answerSupervisorQuestion(
            stepID: stepID,
            taskID: taskID,
            answer: SupervisorQuestionnaireRequest.compose(note: note),
            origin: .questionnaireRequest)
    }

    /// Why the request was refused, in the Supervisor's terms. Three shapes reach the same
    /// gate and they are not one message: a form is answered on its card, an app-raised park
    /// has no question to re-ask, and a resolved one is simply gone.
    private static func questionnaireRefusal(for step: StepExecution) -> String {
        guard step.hasActiveSupervisorInput else {
            return "This question is no longer active — the role may have been restarted."
        }
        if step.supervisorInquiry != nil {
            return "This role already asked with a form — answer the questions on the card."
        }
        return "The run paused on its own here — no role asked this, so there is nothing to "
            + "re-ask. Answer it in your own words."
    }

    // MARK: - Step Creation (used by TaskEngineStoreAdapter)

    func findOrCreateStep(
        taskID: Int, roleID: String, within callerLifecycle: WorkFolderLifecycle? = nil
    ) async -> String? {
        let lifecycle = callerLifecycle ?? currentFolderLifecycle
        guard isCurrentFolderLifecycle(lifecycle) else { return nil }
        guard let task = loadedTask(taskID) else { return nil }
        guard let runIndex = task.runs.indices.last else { return nil }

        if let step = task.runs[runIndex].steps.first(where: { $0.effectiveRoleID == roleID }) {
            return step.id
        }

        // Roster-swap guard (defense-in-depth). This is the chokepoint where a
        // deleted-team fallback previously commingled a SECOND roster into one run
        // (e.g. two "Tech Lead" steps from two teams). A nil return marks the role
        // `.failed` in the engine.
        let run = task.runs[runIndex]
        guard validateRosterForNewStep(roleID: roleID, in: run, of: task) else { return nil }
        let taskTeam = resolvedTeam(for: task)
        guard let step = taskTeam.makeStep(forRoleID: roleID) else { return nil }
        let stepID = step.id
        await mutateTask(taskID: taskID) { task in
            task.runs[task.runs.count - 1].steps.append(step)
        }
        guard isCurrentFolderLifecycle(lifecycle) else { return nil }
        return stepID
    }

    private func validateRosterForNewStep(
        roleID: String,
        in run: Run,
        of task: NTMSTask
    ) -> Bool {
        if let pinned = run.teamID {
            let pinnedTeam = (task.generatedTeam?.id == pinned)
                ? task.generatedTeam
                : workFolder?.team(withID: pinned)
            guard let pinnedTeam else {
                lastErrorMessage = "Refusing to seed role '\(roleID)' into run \(run.id): pinned team '\(pinned)' no longer exists."
                return false
            }
            guard pinnedTeam.findRole(byIdentifier: roleID) != nil else {
                lastErrorMessage = "Refusing to seed role '\(roleID)' into run \(run.id): it is not a member of pinned team '\(pinned)'. Roster swap blocked."
                return false
            }
            return true
        }
        if let anchorRoleID = run.steps.first?.effectiveRoleID,
           let rosterTeam = workFolder?.teams.first(where: { $0.findRole(byIdentifier: anchorRoleID) != nil }),
           rosterTeam.findRole(byIdentifier: roleID) == nil {
            lastErrorMessage = "Refusing to seed role '\(roleID)' into run \(run.id): it is not a member of the run's team '\(rosterTeam.name)'. Roster swap blocked."
            return false
        }
        return true
    }

}
