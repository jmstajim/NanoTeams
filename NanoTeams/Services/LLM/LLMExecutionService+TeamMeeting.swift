import Foundation

/// Team meeting orchestration: request_team_meeting tool handling, turn loop, and participant filtering.
extension LLMExecutionService {

    // MARK: - Team Meetings

    func withLiveCollaborationContext(
        action: String,
        stepID: String,
        taskID: Int,
        _ body: @MainActor (LLMExecutionDelegate, WorkFolderLifecycle) async -> CollaborationReply
    ) async -> CollaborationReply {
        guard let delegate else {
            return .failed("Unable to \(action) — delegate not available.")
        }
        let lifecycle = delegate.currentFolderLifecycle
        guard delegate.isCurrentFolderLifecycle(lifecycle), isExecutionLive(stepID: stepID, taskID: taskID) else {
            return .failed("Unable to \(action) — no task context.")
        }
        return await body(delegate, lifecycle)
    }

    func handleTeamMeeting(
        stepID: String,
        topic: String,
        participantIDs: [String],
        context: String?,
        kind: TeamMeetingKind = .discussion,
        initiatingRole: Role,
        initiatorSeat: TeamMeetingService.InitiatorSeat,
        task: NTMSTask,
        runIndex: Int,
        stepIndex: Int,
        client: any LLMClient,
        config: LLMConfig,
        networkLogger: NetworkLogger? = nil
    ) async -> CollaborationReply {
        let taskID = task.id
        return await withLiveCollaborationContext(
            action: "conduct meeting", stepID: stepID, taskID: taskID
        ) { delegate, lifecycle in
            guard let workFolderRoot = delegate.workFolderURL else {
                return .failed("Unable to conduct meeting — no work folder.")
            }

            let setupResult = prepareMeetingSetup(
                stepID: stepID,
                topic: topic,
                participantIDs: participantIDs,
                context: context,
                kind: kind,
                initiatingRole: initiatingRole,
                initiatorSeat: initiatorSeat,
                task: task,
                runIndex: runIndex,
                workFolderRoot: workFolderRoot,
                lifecycle: lifecycle,
                delegate: delegate
            )
            guard case .ready(let setup) = setupResult else {
                if case .failed(let reply) = setupResult { return reply }
                return .failed("Unable to conduct meeting.")
            }

            var meeting = TeamMeetingService.createMeeting(
                topic: topic,
                initiatedBy: initiatingRole,
                participants: setup.participants,
                context: context,
                kind: kind
            )
            let activeIDs = Self.activeMeetingParticipantIDs(
                participants: setup.participants, initiatingRole: initiatingRole, team: setup.team
            )
            delegate.setActiveMeetingParticipants(activeIDs, for: taskID)
            defer {
                Task { @MainActor in
                    guard delegate.isCurrentFolderLifecycle(lifecycle) else { return }
                    delegate.clearActiveMeetingParticipants(for: taskID)
                }
            }

            return await runMeetingSession(
                meeting: &meeting,
                setup: setup,
                stepID: stepID,
                initiatingRole: initiatingRole,
                task: task,
                stepIndex: stepIndex,
                client: client,
                config: config,
                delegate: delegate,
                networkLogger: networkLogger
            )
        }
    }

    private struct MeetingSetup {
        let workFolderRoot: URL
        let team: Team?
        let teamSettings: TeamSettings
        let participants: [Role]
        let coordinator: Role
        let voteTargetRoleID: String?
        let lifecycle: WorkFolderLifecycle
        let run: Run
        let isDefaultStorage: Bool
    }

    private enum MeetingSetupResult {
        case ready(MeetingSetup)
        case failed(CollaborationReply)
    }

    private enum MeetingRosterResult {
        case ready(participants: [Role], coordinator: Role, voteTargetRoleID: String?)
        case failed(CollaborationReply)
    }

    private func prepareMeetingSetup(
        stepID: String,
        topic _: String,
        participantIDs: [String],
        context _: String?,
        kind _: TeamMeetingKind,
        initiatingRole: Role,
        initiatorSeat: TeamMeetingService.InitiatorSeat,
        task: NTMSTask,
        runIndex: Int,
        workFolderRoot: URL,
        lifecycle: WorkFolderLifecycle,
        delegate: any LLMStateDelegate
    ) -> MeetingSetupResult {
        let team = resolveTeam(task: task)
        let teamSettings = team?.settings ?? .default
        if let unavailability = Self.meetingAvailabilityFailure(for: team) {
            return .failed(.failed(unavailability))
        }
        let rosterResult = resolveMeetingParticipantsAndChair(
            participantIDs: participantIDs,
            initiatingRole: initiatingRole,
            initiatorSeat: initiatorSeat,
            stepID: stepID,
            team: team,
            teamSettings: teamSettings
        )
        guard case .ready(let participants, let coordinator, let voteTargetRoleID) = rosterResult else {
            if case .failed(let reply) = rosterResult { return .failed(reply) }
            return .failed(.failed("No valid participants for this meeting."))
        }
        let run = task.runs[runIndex]
        let freshMeetings = Self.freshRunMeetings(
            task: task, taskID: task.id, runIndex: runIndex, delegate: delegate
        )
        if TeamMeetingService.hasReachedMeetingLimit(meetings: freshMeetings, limits: teamSettings.limits) {
            return .failed(.failed("Meeting limit reached for this run (\(teamSettings.limits.maxMeetingsPerRun)). Cannot conduct another meeting."))
        }
        let isDefaultStorage = workFolderRoot == NTMSOrchestrator.defaultStorageURL
        return .ready(MeetingSetup(
            workFolderRoot: workFolderRoot,
            team: team,
            teamSettings: teamSettings,
            participants: participants,
            coordinator: coordinator,
            voteTargetRoleID: voteTargetRoleID,
            lifecycle: lifecycle,
            run: run,
            isDefaultStorage: isDefaultStorage
        ))
    }

    private nonisolated static func meetingAvailabilityFailure(for team: Team?) -> String? {
        switch team?.meetingAvailability ?? .available {
        case .switchedOff:
            return "Team meetings are off for this team. Continue without one."
        case .noPartner:
            return "This team has no teammate to meet with. Continue without a meeting."
        case .available:
            return nil
        }
    }

    private func resolveMeetingParticipantsAndChair(
        participantIDs: [String],
        initiatingRole: Role,
        initiatorSeat: TeamMeetingService.InitiatorSeat,
        stepID: String,
        team: Team?,
        teamSettings: TeamSettings
    ) -> MeetingRosterResult {
        let filtered = MeetingParticipantResolver.filterParticipants(
            participantIDs: participantIDs,
            initiatingRole: initiatingRole,
            team: team,
            teamSettings: teamSettings
        )
        if filtered.participants.isEmpty {
            let available = MeetingParticipantResolver.availableTeammatesList(
                team: team, teamSettings: teamSettings, excludeRoleID: initiatingRole.baseID
            )
            let rejected = filtered.rejectedReasons.isEmpty
                ? ""
                : " Rejected: \(filtered.rejectedReasons.joined(separator: ", "))."
            return .failed(.failed("No valid participants for this meeting.\(rejected) Available teammates: \(available)"))
        }
        let voteTargetRoleID: String?
        if case .presentsOnly(let targetRoleID) = initiatorSeat {
            voteTargetRoleID = targetRoleID
        } else {
            voteTargetRoleID = nil
        }
        let chairResolution = effectiveCoordinator(
            team: team,
            initiator: initiatingRole,
            requesterRoleID: stepID,
            seat: initiatorSeat,
            targetRoleID: voteTargetRoleID
        )
        guard case .chair(let coordinator) = chairResolution else {
            return .failed(.failed(
                "This vote has no impartial chair — every non-Supervisor role in the team is "
                    + "either the requester or the target."))
        }
        reportOrphanCoordinatorIfNeeded(team: team)
        let participants = Self.seatStructuralMeetingRoles(
            filtered.participants,
            initiatingRole: initiatingRole,
            coordinator: coordinator,
            initiatorSeat: initiatorSeat
        )
        return .ready(participants: participants, coordinator: coordinator, voteTargetRoleID: voteTargetRoleID)
    }

    private nonisolated static func seatStructuralMeetingRoles(
        _ filteredParticipants: [Role],
        initiatingRole: Role,
        coordinator: Role,
        initiatorSeat: TeamMeetingService.InitiatorSeat
    ) -> [Role] {
        var participants = filteredParticipants
        if case .speaks = initiatorSeat,
           !participants.contains(where: { $0.baseID == initiatingRole.baseID }) {
            participants.insert(initiatingRole, at: 0)
        }
        if !participants.contains(where: { $0.baseID == coordinator.baseID }) {
            participants.append(coordinator)
        }
        return participants
    }

    private static func freshRunMeetings(
        task: NTMSTask,
        taskID: Int,
        runIndex: Int,
        delegate: any LLMStateDelegate
    ) -> [TeamMeeting] {
        if let freshTask = delegate.loadedTask(taskID), runIndex < freshTask.runs.count {
            return freshTask.runs[runIndex].meetings
        }
        return task.runs[runIndex].meetings
    }

    private nonisolated static func activeMeetingParticipantIDs(
        participants: [Role],
        initiatingRole: Role,
        team: Team?
    ) -> Set<String> {
        var activeIDs: Set<String> = []
        for participant in participants {
            activeIDs.insert(team?.findRole(byIdentifier: participant.baseID)?.id ?? participant.baseID)
        }
        activeIDs.insert(team?.findRole(byIdentifier: initiatingRole.baseID)?.id ?? initiatingRole.baseID)
        return activeIDs
    }

    private nonisolated static func collectMeetingArtifacts(run: Run, stepIndex: Int) -> [Artifact] {
        var availableArtifacts: [Artifact] = []
        for index in 0..<stepIndex {
            availableArtifacts.append(contentsOf: run.steps[index].artifacts)
        }
        availableArtifacts.append(contentsOf: run.steps[stepIndex].artifacts)
        return availableArtifacts
    }

    private func runMeetingSession(
        meeting: inout TeamMeeting,
        setup: MeetingSetup,
        stepID: String,
        initiatingRole: Role,
        task: NTMSTask,
        stepIndex: Int,
        client: any LLMClient,
        config: LLMConfig,
        delegate: any LLMStateDelegate,
        networkLogger: NetworkLogger?
    ) async -> CollaborationReply {
        let taskID = task.id
        let availableArtifacts = Self.collectMeetingArtifacts(run: setup.run, stepIndex: stepIndex)
        let meetingContext = TeamMeetingService.MeetingContext(
            initiatedBy: initiatingRole,
            participants: setup.participants,
            availableArtifacts: availableArtifacts,
            artifactReader: { [weak self] artifact in
                guard let workFolderRoot = self?.delegate?.workFolderURL else { return nil }
                return ArtifactService.readContent(artifact: artifact, workFolderRoot: workFolderRoot)
            },
            team: setup.team,
            coordinatorRole: setup.coordinator,
            limits: setup.teamSettings.limits,
            voteTargetRole: setup.voteTargetRoleID
                .flatMap { setup.team?.findRole(byIdentifier: $0) }
                .map(Role.fromDefinition),
            globalContext: delegate.globalLLMContext
        )
        let runtime = makeMeetingToolRuntime(
            setup: setup, taskID: taskID, delegate: delegate, networkLogger: networkLogger
        )
        let toolContext = ToolExecutionContext(
            workFolderRoot: setup.workFolderRoot,
            taskID: taskID,
            runID: setup.run.id,
            roleID: stepID,
            stepID: stepID
        )
        var toolsBySpeaker: [Role: [ToolSchema]] = [:]
        var shouldContinue = true
        do {
            while shouldContinue {
                if Task.isCancelled { throw CancellationError() }
                if meeting.status == .pending { meeting.start() }
                if TeamMeetingService.hasReachedTurnLimit(meeting: meeting, limits: setup.teamSettings.limits) {
                    break
                }
                shouldContinue = try await runSingleMeetingTurn(
                    meeting: &meeting,
                    setup: setup,
                    stepID: stepID,
                    task: task,
                    meetingContext: meetingContext,
                    runtime: runtime,
                    toolContext: toolContext,
                    client: client,
                    config: config,
                    networkLogger: networkLogger,
                    toolsBySpeaker: &toolsBySpeaker
                )
                await recordMeeting(stepID: stepID, taskID: taskID, meeting: meeting)
            }
            Self.applyTurnLimitFallbackIfNeeded(meeting: &meeting, coordinator: setup.coordinator)
            await recordMeeting(stepID: stepID, taskID: taskID, meeting: meeting, within: setup.lifecycle)
            return .ok(TeamMeetingService.generateMeetingResultForConversation(
                meeting: meeting, context: meetingContext))
        } catch is CancellationError {
            meeting.cancel()
            await recordMeeting(stepID: stepID, taskID: taskID, meeting: meeting, within: setup.lifecycle)
            return .failed("Meeting cancelled.")
        } catch {
            meeting.cancel()
            await recordMeeting(stepID: stepID, taskID: taskID, meeting: meeting, within: setup.lifecycle)
            // Classified, never localized — feeds the initiator's tool result (R1.8.2).
            return .failed("Meeting failed: \(ToolErrorHandler.classify(error).message)")
        }
    }

    private func makeMeetingToolRuntime(
        setup: MeetingSetup,
        taskID: Int,
        delegate: any LLMStateDelegate,
        networkLogger: NetworkLogger?
    ) -> ToolRuntime {
        let paths = NTMSPaths(workFolderRoot: setup.workFolderRoot)
        let logURL: URL? = delegate.loggingEnabled
            ? paths.toolCallsJSONL(
                taskID: taskID,
                runID: setup.run.id,
                ancestors: delegate.snapshot?.tasksIndex.ancestorIDs(of: taskID) ?? []
            )
            : nil
        let (_, runtime) = ToolRegistry.defaultRegistry(
            workFolderRoot: setup.workFolderRoot,
            toolCallsLogURL: logURL,
            networkLogger: networkLogger,
            isDefaultStorage: setup.isDefaultStorage,
            searchExploratoryByDefault: delegate.searchExploratoryByDefault,
            readFileMaxLines: delegate.readFileMaxLines,
            searchMaxResults: delegate.searchMaxResults,
            searchContextBefore: delegate.searchContextBefore,
            searchContextAfter: delegate.searchContextAfter
        )
        return runtime
    }

    private func resolveMeetingSpeakerTools(
        speaker: Role,
        setup: MeetingSetup,
        task: NTMSTask,
        toolsBySpeaker: inout [Role: [ToolSchema]]
    ) -> [ToolSchema] {
        if let resolved = toolsBySpeaker[speaker] { return resolved }
        let speakerTools = MeetingCoordinator.speakerTools(
            base: Self.filterForGitAvailability(
                Self.filterForDefaultStorage(
                    toolSchemas(
                        for: speaker,
                        team: setup.team,
                        humanPresent: approvalHumanPresent(
                            task: task, supervisorMode: setup.teamSettings.supervisorMode)
                    ),
                    isDefaultStorage: setup.isDefaultStorage
                ),
                workFolderRoot: setup.workFolderRoot
            ),
            isCoordinator: speaker == setup.coordinator
        )
        toolsBySpeaker[speaker] = speakerTools
        return speakerTools
    }

    private func runSingleMeetingTurn(
        meeting: inout TeamMeeting,
        setup: MeetingSetup,
        stepID: String,
        task: NTMSTask,
        meetingContext: TeamMeetingService.MeetingContext,
        runtime: ToolRuntime,
        toolContext: ToolExecutionContext,
        client: any LLMClient,
        config: LLMConfig,
        networkLogger: NetworkLogger?,
        toolsBySpeaker: inout [Role: [ToolSchema]]
    ) async throws -> Bool {
        let taskID = task.id
        let speaker = MeetingStreamingService.determineNextSpeaker(
            meeting: meeting,
            participants: setup.participants,
            coordinator: setup.coordinator,
            maxTurns: setup.teamSettings.limits.maxMeetingTurns
        )
        let roleDef = setup.team?.findRole(byIdentifier: speaker.baseID)
        let effective = Self.buildEffectiveConfig(globalConfig: config, roleOverride: roleDef?.llmOverride)
        let speakerConfig = await withResolvedToolCallingMode(
            effective, stepKey: TaskStepKey(taskID: taskID, stepID: stepID)
        )
        let speakerTools = resolveMeetingSpeakerTools(
            speaker: speaker, setup: setup, task: task, toolsBySpeaker: &toolsBySpeaker
        )
        let turnMessages = MeetingStreamingService.buildMeetingMessages(
            speaker: speaker,
            meeting: meeting,
            context: meetingContext,
            tools: speakerTools,
            toolCallingMode: speakerConfig.toolCallingMode
        )
        let meetingChainID = "meeting:\(taskID):\(setup.run.id):\(meeting.id.uuidString):\(speaker.baseID)"
        let meetingRetryDelay = min(retryDelaySeconds, 2)
        await recordMeetingPrefix(
            chainID: meetingChainID,
            speakerConfig: speakerConfig,
            speakerTools: speakerTools,
            messages: turnMessages
        )
        let streamResult = try await MeetingToolExecutor.streamParticipantResponseWithRetry(
            messages: turnMessages,
            client: client,
            config: speakerConfig,
            tools: speakerTools,
            logger: networkLogger,
            stepID: stepID,
            retryDelaySeconds: meetingRetryDelay
        )
        let meetingStepKey = TaskStepKey(taskID: taskID, stepID: stepID)
        let (finalContent, allThinking, finalEnding, toolSummaries, conclusion) =
            try await MeetingToolExecutor.executeTurnToolLoop(
                initialResult: streamResult,
                conversationSoFar: turnMessages,
                meetingContext: meetingContext,
                client: client,
                config: speakerConfig,
                tools: speakerTools,
                runtime: runtime,
                toolContext: MeetingToolExecutor.turnContext(
                    base: toolContext, speaker: speaker, team: setup.team),
                stepID: stepID,
                networkLogger: networkLogger,
                cancellationRegistrar: { [weak self] batchTask in
                    self?.registerMeetingToolBatchTask(batchTask, for: meetingStepKey)
                },
                recordPrefixChain: { [weak self] conversation in
                    await self?.recordMeetingPrefix(
                        chainID: meetingChainID,
                        speakerConfig: speakerConfig,
                        speakerTools: speakerTools,
                        messages: conversation
                    )
                },
                transientRetryDelaySeconds: meetingRetryDelay
            )
        return Self.completeMeetingTurnOutcome(
            meeting: &meeting,
            speaker: speaker,
            coordinator: setup.coordinator,
            finalContent: finalContent,
            allThinking: allThinking,
            finalEnding: finalEnding,
            toolSummaries: toolSummaries,
            conclusion: conclusion,
            context: meetingContext
        )
    }

    private func recordMeetingPrefix(
        chainID: String,
        speakerConfig: LLMConfig,
        speakerTools: [ToolSchema],
        messages: [ChatMessage]
    ) async {
        _ = await prefixLedger.record(
            baseURL: speakerConfig.baseURLString,
            model: speakerConfig.modelName,
            owner: .chain(id: chainID),
            messages: messages,
            toolSchemaText: NativeLMStudioClient.toolSchemaTextForMeasurement(
                tools: speakerTools,
                messages: messages,
                mode: speakerConfig.toolCallingMode)
        )
    }

    private func registerMeetingToolBatchTask(_ batchTask: Task<[ToolExecutionResult], Never>?, for stepKey: TaskStepKey) {
        if let batchTask {
            executionStates[stepKey]?.currentToolBatchTask = batchTask
        } else if executionStates[stepKey]?.currentToolBatchTask != nil {
            executionStates[stepKey]?.currentToolBatchTask = nil
        }
    }

    private nonisolated static func completeMeetingTurnOutcome(
        meeting: inout TeamMeeting,
        speaker: Role,
        coordinator: Role,
        finalContent: String,
        allThinking: String,
        finalEnding: ModelReplyEnding,
        toolSummaries: [MeetingToolSummary],
        conclusion: TeamMeetingService.MeetingConclusion?,
        context: TeamMeetingService.MeetingContext
    ) -> Bool {
        let thinkingValue = allThinking.isEmpty ? nil : allThinking
        let toolsValue = toolSummaries.isEmpty ? nil : toolSummaries
        guard let conclusion else {
            return TeamMeetingService.completeTurn(
                meeting: &meeting,
                speaker: speaker,
                content: finalContent,
                thinking: thinkingValue,
                ending: finalEnding,
                toolSummaries: toolsValue,
                context: context
            )
        }
        let spoken = ModelTokenCleaner.clean(finalContent).trimmingCharacters(in: .whitespacesAndNewlines)
        _ = TeamMeetingService.completeTurn(
            meeting: &meeting,
            speaker: speaker,
            content: spoken.isEmpty ? conclusion.decision : finalContent,
            thinking: thinkingValue,
            ending: finalEnding,
            toolSummaries: toolsValue,
            context: context,
            messageType: .conclusion
        )
        TeamMeetingService.concludeMeeting(
            meeting: &meeting,
            decision: conclusion.decision,
            rationale: conclusion.rationale,
            nextSteps: conclusion.nextSteps,
            concludedBy: coordinator
        )
        meeting.conclusionKind = .coordinatorCall
        return false
    }

    private nonisolated static func applyTurnLimitFallbackIfNeeded(
        meeting: inout TeamMeeting,
        coordinator: Role
    ) {
        guard meeting.status == .inProgress else { return }
        let lastCoordinatorLine = meeting.messages.last(where: { $0.role == coordinator })?.content
        let summary = lastCoordinatorLine
            ?? meeting.messages.last?.content
            ?? "Meeting ended after \(meeting.turnCount) turns without a decision."
        TeamMeetingService.concludeMeeting(
            meeting: &meeting,
            decision: summary,
            rationale: "Turn limit reached without a conclude_meeting call.",
            nextSteps: nil,
            concludedBy: coordinator
        )
        meeting.conclusionKind = .turnLimitFallback
    }

    // MARK: - Meeting Record

    func recordMeeting(
        stepID: String,
        taskID: Int,
        meeting: TeamMeeting,
        within callerLifecycle: WorkFolderLifecycle? = nil
    ) async {
        guard let delegate else { return }
        let lifecycle = callerLifecycle ?? delegate.currentFolderLifecycle
        guard delegate.isCurrentFolderLifecycle(lifecycle), isExecutionLive(stepID: stepID, taskID: taskID) else { return }

        await delegate.mutateTask(taskID: taskID) { task in
            guard let runIndex = task.runs.indices.last else { return }
            guard let stepIndex = task.runs[runIndex].steps.firstIndex(where: { $0.id == stepID })
            else { return }

            // Upsert: replace existing meeting or append new one
            if let meetingIndex = task.runs[runIndex].meetings.firstIndex(where: { $0.id == meeting.id }) {
                task.runs[runIndex].meetings[meetingIndex] = meeting
            } else {
                task.runs[runIndex].meetings.append(meeting)
                task.runs[runIndex].steps[stepIndex].meetingIDs.append(meeting.id)
            }
            task.runs[runIndex].steps[stepIndex].updatedAt = MonotonicClock.shared.now()
        }
    }

}
