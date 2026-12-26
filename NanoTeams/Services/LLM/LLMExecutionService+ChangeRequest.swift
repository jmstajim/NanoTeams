import Foundation

/// Change request flow: validate → voting meeting → tally → amend → propagate downstream.
extension LLMExecutionService {

    // MARK: - Change Requests

    /// Orchestrates the full change request flow: validate → meeting → vote → amend.
    func handleChangeRequest(
        stepID: String,
        targetRoleID: String,
        changes: String,
        reasoning: String,
        requestingRole: Role,
        task: NTMSTask,
        runIndex: Int,
        stepIndex: Int,
        client: any LLMClient,
        config: LLMConfig,
        networkLogger: NetworkLogger? = nil
    ) async -> CollaborationReply {
        let tid = task.id
        return await withLiveCollaborationContext(
            action: "process change request", stepID: stepID, taskID: tid
        ) { delegate, lifecycle in
            @MainActor func stillLive() -> Bool {
                delegate.isCurrentFolderLifecycle(lifecycle) && isExecutionLive(stepID: stepID, taskID: tid)
            }

            let team = resolveTeam(task: task)
            let teamSettings = team?.settings ?? .default
            if let unavailableMessage = changeRequestMeetingUnavailableMessage(for: team) {
                return .failed(unavailableMessage)
            }
            let run = currentRun(task: task, taskID: tid, runIndex: runIndex, delegate: delegate)
            let validation = ChangeRequestService.validateChangeRequest(
                targetRoleID: targetRoleID, requestingRole: requestingRole,
                team: team, teamSettings: teamSettings, run: run)
            if let error = validation.error { return .failed(error) }
            guard let targetRoleDef = validation.targetRoleDef else { return .failed("Validation failed.") }

            var changeRequest = ChangeRequest(
                requestingRoleID: requestingRole.baseID, targetRoleID: targetRoleDef.id,
                changes: changes, reasoning: reasoning, status: .pending)
            await recordChangeRequest(taskID: tid, changeRequest: changeRequest, within: lifecycle)

            let resolvedTargetID = targetRoleDef.id
            let seat = TeamMeetingService.InitiatorSeat.presentsOnly(targetRoleID: resolvedTargetID)
            guard case .chair(let chair) = effectiveCoordinator(
                team: team, initiator: requestingRole, requesterRoleID: stepID,
                seat: seat, targetRoleID: resolvedTargetID)
            else {
                await settleChangeRequest(&changeRequest, status: .rejected, taskID: tid, within: lifecycle)
                return .failed(
                    "A change-request vote needs a chair who is neither the requester nor the "
                        + "target; this team has none. Raise the point with \(targetRoleDef.name) "
                        + "directly, or record it as an unresolved concern in your own output.")
            }

            let participantIDs = changeRequestParticipantIDs(
                team: team, targetRoleDef: targetRoleDef, stepID: stepID,
                requestingRole: requestingRole, teamSettings: teamSettings)
            let voting = ChangeRequestService.buildVotingContext(
                requestingRole: requestingRole, targetRoleDef: targetRoleDef,
                changes: changes, reasoning: reasoning)
            let meetingReply = await handleTeamMeeting(
                stepID: stepID, topic: voting.topic, participantIDs: participantIDs,
                context: voting.context, kind: .changeRequestVote,
                initiatingRole: requestingRole, initiatorSeat: seat,
                task: task, runIndex: runIndex, stepIndex: stepIndex,
                client: client, config: config, networkLogger: networkLogger)
            if let abortReply = await validateVoteCompletion(
                meetingReply: meetingReply, changeRequest: &changeRequest,
                taskID: tid, lifecycle: lifecycle, stillLive: stillLive)
            {
                return abortReply
            }

            let meeting = delegate.loadedTask(tid)?.runs.last?.meetings.last
            changeRequest.meetingID = meeting?.id
            let voteResult = ChangeRequestService.tallyVotes(
                meetingMessages: meeting?.messages ?? [], coordinator: chair,
                target: Role.fromDefinition(targetRoleDef))
            return await resolveChangeRequestVote(
                voteResult, changeRequest: &changeRequest, targetRoleDef: targetRoleDef,
                changes: changes, reasoning: reasoning, requestingRoleID: requestingRole.baseID,
                requesterStepID: stepID, meetingID: meeting?.id, taskID: tid,
                team: team, lifecycle: lifecycle, stillLive: stillLive)
        }
    }

    private func changeRequestMeetingUnavailableMessage(for team: Team?) -> String? {
        switch team?.meetingAvailability ?? .available {
        case .switchedOff:
            return "Change requests are decided in a team meeting, and meetings are off for this team. Continue without one."
        case .noPartner:
            return "Change requests are decided in a team meeting, and this team has no teammate to meet with. Continue without one."
        case .available:
            return nil
        }
    }

    private func currentRun(
        task: NTMSTask, taskID: Int, runIndex: Int, delegate: any LLMStateDelegate
    ) -> Run {
        if let freshTask = delegate.loadedTask(taskID), runIndex < freshTask.runs.count {
            return freshTask.runs[runIndex]
        }
        return task.runs[runIndex]
    }

    private func changeRequestParticipantIDs(
        team: Team?,
        targetRoleDef: TeamRoleDefinition,
        stepID: String,
        requestingRole: Role,
        teamSettings: TeamSettings
    ) -> [String] {
        let targetArtifacts = Set(targetRoleDef.dependencies.producesArtifacts)
        let resolvedTargetID = targetRoleDef.id
        let downstreamRoleIDs = (team?.roles ?? []).compactMap { roleDef -> String? in
            guard !roleDef.isSupervisor,
                  roleDef.id != stepID,
                  roleDef.id != resolvedTargetID,
                  !Set(roleDef.dependencies.requiredArtifacts).isDisjoint(with: targetArtifacts)
            else { return nil }
            return roleDef.id
        }
        let filtered = MeetingParticipantResolver.filterParticipants(
            participantIDs: [resolvedTargetID] + downstreamRoleIDs,
            initiatingRole: requestingRole, team: team, teamSettings: teamSettings)
        return filtered.participants.map(\.baseID)
    }

    private func settleChangeRequest(
        _ changeRequest: inout ChangeRequest,
        status: ChangeRequestStatus,
        taskID: Int,
        within lifecycle: WorkFolderLifecycle
    ) async {
        changeRequest.status = status
        changeRequest.resolvedAt = MonotonicClock.shared.now()
        await recordChangeRequest(taskID: taskID, changeRequest: changeRequest, within: lifecycle)
    }

    private func validateVoteCompletion(
        meetingReply: CollaborationReply,
        changeRequest: inout ChangeRequest,
        taskID: Int,
        lifecycle: WorkFolderLifecycle,
        stillLive: () -> Bool
    ) async -> CollaborationReply? {
        guard stillLive(), !Task.isCancelled else {
            guard delegate?.isCurrentFolderLifecycle(lifecycle) == true else {
                return .failed(DeferredCallReplies.folderChanged)
            }
            await settleChangeRequest(&changeRequest, status: .failed, taskID: taskID, within: lifecycle)
            return .failed(DeferredCallReplies.voteInterrupted)
        }
        guard meetingReply.succeeded else {
            await settleChangeRequest(&changeRequest, status: .rejected, taskID: taskID, within: lifecycle)
            return .failed("Change request could not be voted on — the voting meeting did not run: \(meetingReply.text)")
        }
        return nil
    }

    private func resolveChangeRequestVote(
        _ voteResult: ChangeRequestService.VoteResult,
        changeRequest: inout ChangeRequest,
        targetRoleDef: TeamRoleDefinition,
        changes: String,
        reasoning: String,
        requestingRoleID: String,
        requesterStepID: String,
        meetingID: UUID?,
        taskID: Int,
        team: Team?,
        lifecycle: WorkFolderLifecycle,
        stillLive: () -> Bool
    ) async -> CollaborationReply {
        switch voteResult {
        case .approved, .tied:
            let outcomeLabel = voteResult == .tied
                ? "Change request had a TIED VOTE — auto-approved"
                : "Change request APPROVED by team vote"
            return await applyApprovedChangeRequest(
                outcomeLabel: outcomeLabel, changeRequest: &changeRequest,
                targetRoleDef: targetRoleDef, changes: changes, reasoning: reasoning,
                requestingRoleID: requestingRoleID, requesterStepID: requesterStepID,
                meetingID: meetingID, taskID: taskID, team: team,
                lifecycle: lifecycle, stillLive: stillLive)
        case .rejected:
            await settleChangeRequest(&changeRequest, status: .rejected, taskID: taskID, within: lifecycle)
            guard stillLive() else { return .failed(DeferredCallReplies.folderChanged) }
            return .ok("Change request REJECTED by team vote. The existing work stands.")
        case .noVotes:
            await settleChangeRequest(&changeRequest, status: .rejected, taskID: taskID, within: lifecycle)
            guard stillLive() else { return .failed(DeferredCallReplies.folderChanged) }
            return .ok(
                "Change request NOT carried — the voting meeting produced no votes. "
                    + "Participants must reply with `VOTE: APPROVE` or `VOTE: REJECT`. "
                    + "The existing work stands; ask again with a clearer request if the change is still needed.")
        }
    }

    private func applyApprovedChangeRequest(
        outcomeLabel: String,
        changeRequest: inout ChangeRequest,
        targetRoleDef: TeamRoleDefinition,
        changes: String,
        reasoning: String,
        requestingRoleID: String,
        requesterStepID: String,
        meetingID: UUID?,
        taskID: Int,
        team: Team?,
        lifecycle: WorkFolderLifecycle,
        stillLive: () -> Bool
    ) async -> CollaborationReply {
        await settleChangeRequest(&changeRequest, status: .approved, taskID: taskID, within: lifecycle)
        guard stillLive() else { return .failed(DeferredCallReplies.folderChanged) }
        let amendmentResult = await executeAmendment(
            taskID: taskID, targetRole: targetRoleDef, changes: changes, reasoning: reasoning,
            requestingRoleID: requestingRoleID, requesterStepID: requesterStepID,
            meetingID: meetingID, team: team, within: lifecycle)
        guard stillLive() else { return .failed(DeferredCallReplies.folderChanged) }
        if case .failed = amendmentResult {
            return .failed("\(outcomeLabel), but \(amendmentResult.text)")
        }
        return .ok(
            "\(outcomeLabel). \(amendmentResult.text) "
                + "Your current output will be superseded by your own re-run once "
                + "\(targetRoleDef.name) finishes, and the build runners are withheld "
                + "until then — the tree is being rewritten. Finish this step with what "
                + "you already have.")
    }

    /// Outcome of `executeAmendment`. Typed rather than a bare `String` because the
    /// caller has to ROUTE it: an amendment that never ran must not be reported to the
    /// model inside a `.ok(...)` reply, which is what happens when success and failure
    /// share one return type and the caller string-interpolates it.
    nonisolated enum AmendmentOutcome {
        case initiated(String)
        case failed(String)

        var text: String {
            switch self {
            case .initiated(let t), .failed(let t): return t
            }
        }
    }

    func executeAmendment(
        taskID: Int,
        targetRole: TeamRoleDefinition,
        changes: String,
        reasoning: String,
        requestingRoleID: String,
        requesterStepID: String,
        meetingID: UUID?,
        team: Team?,
        within callerLifecycle: WorkFolderLifecycle? = nil
    ) async -> AmendmentOutcome {
        // The `roleStatuses` key, which the engine seeds from `role.id`
        // (`RunService.initialRoleStatuses`) — deliberately NOT the step's id, which
        // may be the system role id on the runs `targetStep(in:for:)` exists for.
        let targetRoleID = targetRole.id
        guard let delegate else { return .failed("Amendment failed: no delegate.") }
        let lifecycle = callerLifecycle ?? delegate.currentFolderLifecycle
        guard delegate.isCurrentFolderLifecycle(lifecycle) else { return .failed(DeferredCallReplies.folderChanged) }

        // Read current task state to get step info. Resolved through the SAME predicate
        // validation used — see `ChangeRequestService.targetStep(in:for:)`.
        guard let currentTask = delegate.loadedTask(taskID),
              let run = currentTask.runs.last,
              let targetStep = ChangeRequestService.targetStep(in: run, for: targetRole) else {
            return .failed("Amendment failed: target step not found.")
        }

        // Snapshot current artifacts
        let snapshots = targetStep.artifacts.map { artifact in
            ArtifactSnapshot(
                artifactName: artifact.name,
                relativePath: artifact.relativePath
            )
        }

        // Create amendment record
        let amendment = StepAmendment(
            requestedByRoleID: requestingRoleID,
            reason: changes,
            meetingID: meetingID,
            meetingDecision: "approved",
            previousArtifactSnapshots: snapshots
        )

        await recordAmendmentAndRevision(
            taskID: taskID, targetStepID: targetStep.id, targetRoleID: targetRoleID,
            amendment: amendment, requestingRoleID: requestingRoleID,
            changes: changes, reasoning: reasoning, delegate: delegate)
        guard delegate.isCurrentFolderLifecycle(lifecycle) else { return .failed(DeferredCallReplies.folderChanged) }

        let propagation = await propagateAmendmentDownstream(
            taskID: taskID,
            sourceRoleID: targetRoleID,
            changes: changes,
            team: team,
            within: lifecycle
        )
        guard delegate.isCurrentFolderLifecycle(lifecycle) else { return .failed(DeferredCallReplies.folderChanged) }
        if !propagation.runningRoleIDs.isEmpty {
            await delegate.holdDownstreamForRevision(
                taskID: taskID,
                runningRoleIDs: propagation.runningRoleIDs,
                requesterRoleID: requesterStepID,
                within: lifecycle
            )
            guard delegate.isCurrentFolderLifecycle(lifecycle) else { return .failed(DeferredCallReplies.folderChanged) }
        }

        return .initiated("Amendment initiated for \(targetRoleID). \(propagation.summary)")
    }

    private func recordAmendmentAndRevision(
        taskID: Int,
        targetStepID: String,
        targetRoleID: String,
        amendment: StepAmendment,
        requestingRoleID: String,
        changes: String,
        reasoning: String,
        delegate: LLMExecutionDelegate
    ) async {
        await delegate.mutateTask(taskID: taskID) { task in
            guard let runIndex = task.runs.indices.last,
                  let stepIndex = task.runs[runIndex].steps.firstIndex(where: { $0.id == targetStepID })
            else { return }
            task.runs[runIndex].steps[stepIndex].amendments.append(amendment)
            let amendmentContext = """
            ## AMENDMENT REQUEST
            Requested by: \(requestingRoleID)
            Changes needed: \(changes)
            Reasoning: \(reasoning)
            
            Update your work to address these changes. Your original conversation and artifacts are preserved above. Produce updated artifacts that incorporate the requested changes.
            """
            Self.applyRevisionNotice(amendmentContext, to: &task.runs[runIndex].steps[stepIndex])
            task.runs[runIndex].roleStatuses[targetRoleID] = .revisionRequested
        }
    }

    /// Result of fanning an amendment out to downstream roles.
    /// `runningRoleIDs` are downstream roles caught mid-execution — the caller hands
    /// them to `holdDownstreamForRevision` so they stop (strict pipeline) instead of
    /// finishing on the upstream's now-stale output.
    nonisolated struct PropagationResult {
        var summary: String
        var runningRoleIDs: [String]
    }

    func propagateAmendmentDownstream(
        taskID: Int,
        sourceRoleID: String,
        changes: String,
        team: Team?,
        within callerLifecycle: WorkFolderLifecycle? = nil
    ) async -> PropagationResult {
        guard let delegate else { return PropagationResult(summary: "", runningRoleIDs: []) }
        let lifecycle = callerLifecycle ?? delegate.currentFolderLifecycle
        guard delegate.isCurrentFolderLifecycle(lifecycle) else { return PropagationResult(summary: "", runningRoleIDs: []) }
        let roles = team?.roles ?? []

        let downstreamRoleIDs = ArtifactDependencyResolver.getDownstreamRoles(
            of: sourceRoleID,
            roles: roles
        )

        guard !downstreamRoleIDs.isEmpty else {
            return PropagationResult(summary: "No downstream roles affected.", runningRoleIDs: [])
        }

        var amendedRoles: [String] = []
        var runningRoleIDs: [String] = []

        await delegate.mutateTask(taskID: taskID) { task in
            guard let runIndex = task.runs.indices.last else { return }
            for roleID in downstreamRoleIDs {
                guard let stepIndex = task.runs[runIndex].steps.firstIndex(where: { $0.effectiveRoleID == roleID }) else { continue }
                let outcome = Self.amendDownstreamStep(
                    run: &task.runs[runIndex], stepIndex: stepIndex,
                    roleID: roleID, sourceRoleID: sourceRoleID, changes: changes)
                Self.recordDownstreamOutcome(
                    outcome, roleID: roleID, amendedRoles: &amendedRoles, runningRoleIDs: &runningRoleIDs)
            }
        }
        guard delegate.isCurrentFolderLifecycle(lifecycle) else { return PropagationResult(summary: "", runningRoleIDs: []) }
        return PropagationResult(
            summary: Self.propagationSummary(amendedRoles: amendedRoles, runningRoleIDs: runningRoleIDs),
            runningRoleIDs: runningRoleIDs)
    }

    private enum DownstreamAmendmentOutcome { case amended, heldRunning, ignored }

    private nonisolated static func recordDownstreamOutcome(
        _ outcome: DownstreamAmendmentOutcome,
        roleID: String,
        amendedRoles: inout [String],
        runningRoleIDs: inout [String]
    ) {
        switch outcome {
        case .amended: amendedRoles.append(roleID)
        case .heldRunning: runningRoleIDs.append(roleID)
        case .ignored: break
        }
    }

    private nonisolated static func amendDownstreamStep(
        run: inout Run, stepIndex: Int, roleID: String, sourceRoleID: String, changes: String
    ) -> DownstreamAmendmentOutcome {
        let stepStatus = run.steps[stepIndex].status
        let roleStatus = run.roleStatuses[roleID] ?? .idle
        let isDone = stepStatus == .done && (roleStatus == .done || roleStatus == .accepted || roleStatus == .needsAcceptance)
        let isRunning = stepStatus == .running
        guard isDone || isRunning else { return .ignored }
        let contextMessage = """
        ## UPSTREAM AMENDMENT NOTICE
        Role '\(sourceRoleID)' is amending their work.
        Changes: \(changes)
        
        Review and update your work if affected by these upstream changes.
        """
        applyRevisionNotice(contextMessage, to: &run.steps[stepIndex])
        if isDone {
            run.roleStatuses[roleID] = .revisionRequested
            return .amended
        }
        return .heldRunning
    }

    private nonisolated static func propagationSummary(
        amendedRoles: [String], runningRoleIDs: [String]
    ) -> String {
        var parts: [String] = []
        if !amendedRoles.isEmpty {
            parts.append("Downstream amendments triggered: \(amendedRoles.joined(separator: ", ")).")
        }
        if !runningRoleIDs.isEmpty {
            parts.append("Running downstream roles held for revision: \(runningRoleIDs.joined(separator: ", ")).")
        }
        return parts.isEmpty ? "No downstream roles needed updates." : parts.joined(separator: " ")
    }

    private nonisolated static func applyRevisionNotice(
        _ content: String, to step: inout StepExecution
    ) {
        step.messages.append(StepMessage(role: .supervisor, content: content))
        // Raw revision payload — `resetStepForRevision` prefers this over re-deriving from the
        // last supervisor message. Clears any prior author/auto flags because the team's vote is
        // no Supervisor's words (DEBTS D-M15).
        step.revisionComment = content
        step.revisionCommentAuthor = nil
        step.revisionCommentIsFromAutomatedSupervisor = nil
        step.updatedAt = MonotonicClock.shared.now()
    }

    func recordChangeRequest(
        taskID: Int,
        changeRequest: ChangeRequest,
        within callerLifecycle: WorkFolderLifecycle? = nil
    ) async {
        guard let delegate else { return }
        let lifecycle = callerLifecycle ?? delegate.currentFolderLifecycle
        guard delegate.isCurrentFolderLifecycle(lifecycle) else { return }
        await delegate.mutateTask(taskID: taskID) { task in
            guard let runIndex = task.runs.indices.last else { return }
            // Upsert: replace existing or append new
            if let existingIndex = task.runs[runIndex].changeRequests.firstIndex(where: { $0.id == changeRequest.id }) {
                task.runs[runIndex].changeRequests[existingIndex] = changeRequest
            } else {
                task.runs[runIndex].changeRequests.append(changeRequest)
            }
        }
    }
}

