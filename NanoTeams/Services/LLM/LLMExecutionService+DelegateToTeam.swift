import Foundation

/// `delegate_to_team` tool handler — synchronously runs a child task on another team
/// and returns its produced artifacts to the parent role's tool loop.
///
/// Mirrors the shape of `+TeamMeeting.swift`: an async function that runs a long
/// internal flow (await child engine state transitions, optionally answer the
/// child team's `ask_supervisor` calls via `DelegatedSupervisorAnswerService`)
/// and returns a JSON envelope `String` injected as the tool result.
extension LLMExecutionService {

    func handleDelegateToTeam(
        stepID: String,
        teamIDRaw: String,
        taskBrief: String,
        initiatingRole: Role,
        task: NTMSTask,
        runIndex _: Int,
        stepIndex _: Int,
        client: any LLMClient,
        config: LLMConfig,
        networkLogger: NetworkLogger? = nil
    ) async -> String {
        guard let delegate else {
            return makeErrorEnvelope(code: .commandFailed, message: "delegate unavailable")
        }
        let parentTaskID = task.id
        guard isExecutionLive(stepID: stepID, taskID: parentTaskID) else {
            return makeErrorEnvelope(code: .commandFailed, message: "no task context for step \(stepID)")
        }
        // The folder lifecycle the delegation runs in, read before its first suspension:
        // every write after a suspension re-checks it alongside step liveness.
        let lifecycle = delegate.currentFolderLifecycle
        let folderChanged = makeErrorEnvelope(code: .commandFailed, message: DeferredCallReplies.folderChanged)

        let parentTeam: Team
        let parentRoleDef: TeamRoleDefinition
        switch validateDelegationPreFlight(task: task, initiatingRole: initiatingRole) {
        case .ready(let team, let roleDef):
            parentTeam = team
            parentRoleDef = roleDef
        case .failed(let envelope):
            return envelope
        }

        let targetTeam: Team
        let preferredTeamID: NTMSID
        let isGeneratedFlow: Bool
        let warnings: [String]
        switch await resolveDelegationTargetTeam(
            teamIDRaw: teamIDRaw,
            taskBrief: taskBrief,
            parentRoleDef: parentRoleDef,
            parentTaskID: parentTaskID,
            stepID: stepID,
            client: client,
            config: config,
            delegate: delegate,
            lifecycle: lifecycle,
            folderChanged: folderChanged,
            networkLogger: networkLogger
        ) {
        case .ready(let team, let preferred, let generated, let generationWarnings):
            targetTeam = team
            preferredTeamID = preferred
            isGeneratedFlow = generated
            warnings = generationWarnings
        case .failed(let envelope):
            return envelope
        }

        let childTaskID: Int
        switch await launchDelegatedChildTask(
            targetTeam: targetTeam,
            preferredTeamID: preferredTeamID,
            isGeneratedFlow: isGeneratedFlow,
            taskBrief: taskBrief,
            parentTask: task,
            parentRoleDef: parentRoleDef,
            stepID: stepID,
            delegate: delegate,
            lifecycle: lifecycle,
            folderChanged: folderChanged
        ) {
        case .launched(let id):
            childTaskID = id
        case .failed(let envelope):
            return envelope
        }

        return await awaitDelegationCompletion(
            childTID: childTaskID,
            parentTID: parentTaskID,
            stepID: stepID,
            parentRoleDef: parentRoleDef,
            parentTeam: parentTeam,
            targetTeam: targetTeam,
            isGeneratedFlow: isGeneratedFlow,
            generationWarnings: warnings,
            client: client,
            config: config,
            delegate: delegate,
            networkLogger: networkLogger
        )
    }

    private enum DelegationPreFlightResult {
        case ready(Team, TeamRoleDefinition)
        case failed(String)
    }

    private enum TargetTeamResolution {
        case ready(team: Team, preferredTeamID: NTMSID, isGeneratedFlow: Bool, generationWarnings: [String])
        case failed(String)
    }

    private enum ChildLaunchResult {
        case launched(Int)
        case failed(String)
    }

    private func isDelegationLive(
        lifecycle: WorkFolderLifecycle,
        stepID: String,
        parentTaskID: Int,
        delegate: any LLMStateDelegate
    ) -> Bool {
        delegate.isCurrentFolderLifecycle(lifecycle) && isExecutionLive(stepID: stepID, taskID: parentTaskID)
    }

    private func validateDelegationPreFlight(
        task: NTMSTask,
        initiatingRole: Role
    ) -> DelegationPreFlightResult {
        if task.delegationDepth >= DelegationConstants.maxDelegationDepth {
            return .failed(makeErrorEnvelope(
                code: .delegationDenied,
                message: "Maximum delegation depth (\(DelegationConstants.maxDelegationDepth)) reached for this task chain."
            ))
        }
        guard let parentTeam = resolveTeam(task: task) else {
            return .failed(makeErrorEnvelope(code: .commandFailed, message: "Could not resolve parent team."))
        }
        guard let parentRoleDef = parentTeam.findRole(byIdentifier: initiatingRole.baseID) else {
            return .failed(makeErrorEnvelope(
                code: .commandFailed,
                message: "Could not resolve role \(initiatingRole.baseID) inside parent team."
            ))
        }
        guard parentTeam.roleIsTopLevelDelegator(parentRoleDef) else {
            return .failed(makeErrorEnvelope(
                code: .delegationDenied,
                message: "Role \(parentRoleDef.name) is not peer-level with Supervisor (it has an upstream entry in the team hierarchy). Only peer roles may delegate."
            ))
        }
        return .ready(parentTeam, parentRoleDef)
    }

    private func resolveDelegationTargetTeam(
        teamIDRaw: String,
        taskBrief: String,
        parentRoleDef: TeamRoleDefinition,
        parentTaskID: Int,
        stepID: String,
        client: any LLMClient,
        config: LLMConfig,
        delegate: any LLMStateDelegate,
        lifecycle: WorkFolderLifecycle,
        folderChanged: String,
        networkLogger: NetworkLogger?
    ) async -> TargetTeamResolution {
        let resolution: TargetTeamResolution
        if teamIDRaw == DelegationConstants.generatedTeamSentinel {
            resolution = await generateDelegatedTeam(
                taskBrief: taskBrief,
                parentRoleDef: parentRoleDef,
                parentTaskID: parentTaskID,
                stepID: stepID,
                client: client,
                config: config,
                delegate: delegate,
                lifecycle: lifecycle,
                folderChanged: folderChanged,
                networkLogger: networkLogger
            )
        } else {
            resolution = resolveExistingDelegationTeam(
                teamIDRaw: teamIDRaw,
                parentRoleDef: parentRoleDef,
                delegate: delegate
            )
        }
        if case .ready(let targetTeam, _, _, _) = resolution, targetTeam.isChatMode {
            return .failed(makeErrorEnvelope(
                code: .delegationDenied,
                message: "Chat-mode teams cannot be delegated to — they have no completion criterion."
            ))
        }
        return resolution
    }

    private func resolveExistingDelegationTeam(
        teamIDRaw: String,
        parentRoleDef: TeamRoleDefinition,
        delegate: any LLMStateDelegate
    ) -> TargetTeamResolution {
        let trimmedID = teamIDRaw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard parentRoleDef.allowedDelegationTeamIDs.contains(trimmedID) else {
            return .failed(makeErrorEnvelope(
                code: .delegationDenied,
                message: "Team \(trimmedID) is not in this role's delegation whitelist. See the list embedded in delegate_to_team's description for allowed options."
            ))
        }
        guard let resolved = delegate.snapshot?.workFolder.team(withID: trimmedID) else {
            return .failed(makeErrorEnvelope(
                code: .invalidArgs,
                message: "Team \(trimmedID) does not exist in this project. Choose one of the teams named in delegate_to_team's description."
            ))
        }
        return .ready(team: resolved, preferredTeamID: trimmedID, isGeneratedFlow: false, generationWarnings: [])
    }

    private func generateDelegatedTeam(
        taskBrief: String,
        parentRoleDef: TeamRoleDefinition,
        parentTaskID: Int,
        stepID: String,
        client: any LLMClient,
        config: LLMConfig,
        delegate: any LLMStateDelegate,
        lifecycle: WorkFolderLifecycle,
        folderChanged: String,
        networkLogger: NetworkLogger?
    ) async -> TargetTeamResolution {
        guard parentRoleDef.allowDelegationToGeneratedTeams else {
            return .failed(makeErrorEnvelope(
                code: .delegationDenied,
                message: "This role is not allowed to generate new teams on the fly. Pick an existing team_id from the list embedded in delegate_to_team's description."
            ))
        }
        let generationConfig = await withResolvedToolCallingMode(
            Self.buildEffectiveConfig(
                globalConfig: config,
                roleOverride: parentRoleDef.llmOverride),
            stepKey: TaskStepKey(taskID: parentTaskID, stepID: stepID))
        // Synthetic `create_team` card shows inline progress while generation runs.
        let placeholderToolCallID = UUID()
        let placeholder = StepToolCall(
            id: placeholderToolCallID,
            name: ToolNames.createTeam,
            argumentsJSON: TeamGenerationEnvelopes.makeGenerationArgsJSON(taskDescription: taskBrief),
            resultJSON: TeamGenerationEnvelopes.makeGeneratingEnvelope(),
            isError: false
        )
        await appendToolCalls(stepID: stepID, taskID: parentTaskID, toolCalls: [placeholder])
        do {
            await noteInterleavingCall(label: "team generation", config: generationConfig)
            let buildResult = try await TeamGenerationService.generate(
                taskDescription: taskBrief,
                config: generationConfig,
                client: client,
                logger: networkLogger,
                stepID: stepID
            )
            guard delegate.isCurrentFolderLifecycle(lifecycle) else { return .failed(folderChanged) }
            guard isDelegationLive(lifecycle: lifecycle, stepID: stepID, parentTaskID: parentTaskID, delegate: delegate) else {
                return .failed(makeErrorEnvelope(
                    code: .commandFailed,
                    message: "Parent task was torn down during team generation; delegation aborted."
                ))
            }
            // Strip delegation tools so generated teams stay structurally terminal.
            let targetTeam = stripDelegationTools(from: buildResult.team)
            let successEnvelope = TeamGenerationEnvelopes.makeSuccessEnvelope(
                team: targetTeam,
                warnings: buildResult.warnings
            )
            await recordGenerationPlaceholderResult(
                parentTaskID: parentTaskID,
                stepID: stepID,
                placeholderToolCallID: placeholderToolCallID,
                envelope: successEnvelope,
                isError: false,
                delegate: delegate
            )
            return .ready(
                team: targetTeam,
                preferredTeamID: targetTeam.id,
                isGeneratedFlow: true,
                generationWarnings: buildResult.warnings
            )
        } catch {
            return await handleGenerationFailure(
                error: error,
                parentTaskID: parentTaskID,
                stepID: stepID,
                placeholderToolCallID: placeholderToolCallID,
                delegate: delegate,
                lifecycle: lifecycle,
                folderChanged: folderChanged
            )
        }
    }

    private func recordGenerationPlaceholderResult(
        parentTaskID: Int,
        stepID: String,
        placeholderToolCallID: UUID,
        envelope: String,
        isError: Bool,
        delegate: any LLMStateDelegate
    ) async {
        await delegate.mutateTask(taskID: parentTaskID) { task in
            guard let runIndex = task.runs.indices.last,
                  let stepIndex = task.runs[runIndex].steps.firstIndex(where: { $0.id == stepID }),
                  let toolCallIndex = task.runs[runIndex].steps[stepIndex].toolCalls
                      .firstIndex(where: { $0.id == placeholderToolCallID })
            else { return }
            task.runs[runIndex].steps[stepIndex].toolCalls[toolCallIndex].recordResult(
                envelope,
                isError: isError,
                at: MonotonicClock.shared.now()
            )
        }
    }

    private func handleGenerationFailure(
        error: Error,
        parentTaskID: Int,
        stepID: String,
        placeholderToolCallID: UUID,
        delegate: any LLMStateDelegate,
        lifecycle: WorkFolderLifecycle,
        folderChanged: String
    ) async -> TargetTeamResolution {
        let isCancellation = CancellationClassifier.isCancellation(error)
        let errorEnvelope = TeamGenerationEnvelopes.makeErrorEnvelope(
            message: isCancellation ? "Team generation was cancelled." : error.localizedDescription
        )
        // Folder barrier before liveness so a transition-overtaken failure never writes into the next folder.
        guard delegate.isCurrentFolderLifecycle(lifecycle) else { return .failed(folderChanged) }
        let classifiedMessage = "Failed to generate a delegated team: \(ToolErrorHandler.classify(error).message)"
        guard isDelegationLive(lifecycle: lifecycle, stepID: stepID, parentTaskID: parentTaskID, delegate: delegate) else {
            return .failed(makeErrorEnvelope(code: .commandFailed, message: classifiedMessage))
        }
        await recordGenerationPlaceholderResult(
            parentTaskID: parentTaskID,
            stepID: stepID,
            placeholderToolCallID: placeholderToolCallID,
            envelope: errorEnvelope,
            isError: true,
            delegate: delegate
        )
        guard !isCancellation else {
            return .failed(makeErrorEnvelope(code: .commandFailed, message: classifiedMessage))
        }
        // Surface to the user banner while the LLM envelope stays classified (R1.8.2).
        delegate.setLastErrorMessageForUI("Team generation for delegated task failed: \(error.localizedDescription)")
        return .failed(makeErrorEnvelope(code: .commandFailed, message: classifiedMessage))
    }

    private func launchDelegatedChildTask(
        targetTeam: Team,
        preferredTeamID: NTMSID,
        isGeneratedFlow: Bool,
        taskBrief: String,
        parentTask: NTMSTask,
        parentRoleDef: TeamRoleDefinition,
        stepID: String,
        delegate: any LLMStateDelegate,
        lifecycle: WorkFolderLifecycle,
        folderChanged: String
    ) async -> ChildLaunchResult {
        let parentTaskID = parentTask.id
        guard isDelegationLive(lifecycle: lifecycle, stepID: stepID, parentTaskID: parentTaskID, delegate: delegate) else {
            return .failed(folderChanged)
        }
        let title = isGeneratedFlow
            ? "Delegated · \(targetTeam.name) (generated)"
            : "Delegated · \(targetTeam.name)"
        // `parentRoleID` must be `parentRoleDef.id` to match `StepExecution.id`.
        guard let childTaskID = await delegate.createDelegatedTask(
            parentTaskID: parentTaskID,
            parentRoleID: parentRoleDef.id,
            title: title,
            supervisorTask: taskBrief,
            preferredTeamID: preferredTeamID,
            depth: parentTask.delegationDepth + 1
        ) else {
            return .failed(makeErrorEnvelope(code: .commandFailed, message: "Could not create delegated child task."))
        }

        guard isDelegationLive(lifecycle: lifecycle, stepID: stepID, parentTaskID: parentTaskID, delegate: delegate) else {
            return .failed(folderChanged)
        }
        if isGeneratedFlow,
           let failure = await adoptGeneratedTeamAndVerify(
               childTaskID: childTaskID,
               targetTeam: targetTeam,
               delegate: delegate,
               lifecycle: lifecycle,
               stepID: stepID,
               parentTaskID: parentTaskID,
               folderChanged: folderChanged
           ) {
            return .failed(failure)
        }
        if let failure = await persistDelegationMarkerAndVerify(
            parentTaskID: parentTaskID,
            childTaskID: childTaskID,
            stepID: stepID,
            delegate: delegate,
            lifecycle: lifecycle,
            folderChanged: folderChanged
        ) {
            return .failed(failure)
        }

        await delegate.startRunForTask(taskID: childTaskID)
        guard isDelegationLive(lifecycle: lifecycle, stepID: stepID, parentTaskID: parentTaskID, delegate: delegate) else {
            return .failed(folderChanged)
        }
        return .launched(childTaskID)
    }

    private func adoptGeneratedTeamAndVerify(
        childTaskID: Int,
        targetTeam: Team,
        delegate: any LLMStateDelegate,
        lifecycle: WorkFolderLifecycle,
        stepID: String,
        parentTaskID: Int,
        folderChanged: String
    ) async -> String? {
        await delegate.mutateTask(taskID: childTaskID) { task in
            task.adoptGeneratedTeam(targetTeam)
        }
        guard isDelegationLive(lifecycle: lifecycle, stepID: stepID, parentTaskID: parentTaskID, delegate: delegate) else {
            return folderChanged
        }
        if delegate.loadedTask(childTaskID)?.generatedTeam == nil {
            delegate.setLastErrorMessageForUI("adoptGeneratedTeam did not persist on child task #\(childTaskID); aborting delegation to avoid parent-team fallback recursion.")
            return makeErrorEnvelope(
                code: .commandFailed,
                message: "adoptGeneratedTeam did not persist on child task \(childTaskID); aborting to avoid parent-team fallback recursion."
            )
        }
        return nil
    }

    private func persistDelegationMarkerAndVerify(
        parentTaskID: Int,
        childTaskID: Int,
        stepID: String,
        delegate: any LLMStateDelegate,
        lifecycle: WorkFolderLifecycle,
        folderChanged: String
    ) async -> String? {
        await delegate.mutateTask(taskID: parentTaskID) { task in
            guard let runIndex = task.runs.indices.last,
                  let stepIndex = task.runs[runIndex].steps.firstIndex(where: { $0.id == stepID })
            else { return }
            task.runs[runIndex].steps[stepIndex].setActiveDelegation(childID: childTaskID)
        }
        guard isDelegationLive(lifecycle: lifecycle, stepID: stepID, parentTaskID: parentTaskID, delegate: delegate) else {
            return folderChanged
        }
        let postMarker = delegate.loadedTask(parentTaskID)?.runs.last?
            .steps.first(where: { $0.id == stepID })?.activeDelegationChildID
        if postMarker != childTaskID {
            delegate.setLastErrorMessageForUI("Could not persist delegation marker on parent step \(stepID); aborting delegation to avoid an orphaned child task and a hung awaiter.")
            delegate.stopEngineForTask(childTaskID)
            return makeErrorEnvelope(
                code: .commandFailed,
                message: "Could not persist delegation marker on parent step. The child task was created but the parent step does not record the child id — aborting to avoid a 30-minute hang."
            )
        }
        return nil
    }

    /// Awaiter loop shared by `delegate_to_team` (initial entry),
    /// `resume_delegation`, and `forward_to_team` (re-entry after a Supervisor
    /// interrupt). Blocks until the child reaches a terminal state, the
    /// Supervisor interrupts again, or the timeout fires. Returns the tool
    /// result envelope for the parent role's tool loop.
    func awaitDelegationCompletion(
        childTID: Int,
        parentTID: Int,
        stepID: String,
        parentRoleDef: TeamRoleDefinition,
        parentTeam: Team,
        targetTeam: Team,
        isGeneratedFlow: Bool,
        generationWarnings: [String],
        client: any LLMClient,
        config: LLMConfig,
        delegate: any LLMStateDelegate,
        networkLogger: NetworkLogger? = nil
    ) async -> String {
        let lifecycle = delegate.currentFolderLifecycle
        let context = DelegationAwaitContext(
            childTaskID: childTID,
            parentTaskID: parentTID,
            stepID: stepID,
            parentRoleDef: parentRoleDef,
            parentTeam: parentTeam,
            targetTeam: targetTeam,
            isGeneratedFlow: isGeneratedFlow,
            generationWarnings: generationWarnings,
            client: client,
            config: config,
            delegate: delegate,
            networkLogger: networkLogger,
            lifecycle: lifecycle,
            folderChanged: makeErrorEnvelope(code: .commandFailed, message: DeferredCallReplies.folderChanged),
            baselineErrorAtEntry: delegate.lastErrorMessageForTask(childTID)
        )
        let deadlineDate = Date().addingTimeInterval(delegationTimeoutSeconds)
        while true {
            guard delegate.isCurrentFolderLifecycle(context.lifecycle) else { return context.folderChanged }
            if Date() >= deadlineDate {
                return await handleDelegationTimeout(context: context)
            }
            let outcome = await delegate.awaitTaskTerminalState(taskID: childTID)
            guard delegate.isCurrentFolderLifecycle(context.lifecycle) else { return context.folderChanged }
            if let envelope = await handleDelegationOutcome(outcome, context: context) {
                return envelope
            }
        }
    }

    private struct DelegationAwaitContext {
        let childTaskID: Int
        let parentTaskID: Int
        let stepID: String
        let parentRoleDef: TeamRoleDefinition
        let parentTeam: Team
        let targetTeam: Team
        let isGeneratedFlow: Bool
        let generationWarnings: [String]
        let client: any LLMClient
        let config: LLMConfig
        let delegate: any LLMStateDelegate
        let networkLogger: NetworkLogger?
        let lifecycle: WorkFolderLifecycle
        let folderChanged: String
        let baselineErrorAtEntry: String?
    }

    private func handleDelegationTimeout(context: DelegationAwaitContext) async -> String {
        context.delegate.stopEngineForTask(context.childTaskID)
        await clearDelegationFields(
            parentTID: context.parentTaskID, stepID: context.stepID, delegate: context.delegate
        )
        context.delegate.setLastErrorMessageForUI(
            "Delegated task #\(context.childTaskID) timed out after \(Int(delegationTimeoutSeconds / 60)) minutes — the child team did not reach a terminal state."
        )
        return makeErrorEnvelope(
            code: .delegationTimedOut,
            message: "Delegated task #\(context.childTaskID) exceeded the \(Int(delegationTimeoutSeconds))-second timeout."
        )
    }

    private func handleDelegationOutcome(
        _ outcome: TaskCompletionAwaiter.WaitOutcome,
        context: DelegationAwaitContext
    ) async -> String? {
        switch outcome {
        case .needsSupervisorInput:
            return await handleChildQuestionOutcome(context: context)
        case .terminal(.needsAcceptance):
            return await handleNeedsAcceptanceOutcome(context: context)
        case .terminal(.failed):
            return await handleChildFailedOutcome(
                context: context,
                prefix: "Delegated task #\(context.childTaskID) failed",
                fallbackReason: "unknown failure (the engine reported a failure but no diagnostic was captured for this task)"
            )
        case .terminal(.done):
            await clearDelegationFields(
                parentTID: context.parentTaskID, stepID: context.stepID, delegate: context.delegate
            )
            return await buildSuccessEnvelope(
                childTID: context.childTaskID,
                targetTeam: context.targetTeam,
                isGeneratedFlow: context.isGeneratedFlow,
                generationWarnings: context.generationWarnings,
                delegate: context.delegate
            )
        case .parentMessageQueued(let text):
            return await handleParentMessageQueuedOutcome(text: text, context: context)
        case .paused(let reason):
            return Self.renderChildPausedEnvelope(
                childTID: context.childTaskID,
                targetTeamName: context.targetTeam.name,
                reason: reason
            )
        }
    }

    private func handleChildQuestionOutcome(context: DelegationAwaitContext) async -> String? {
        let answered = await DelegatedSupervisorAnswerService.handleChildQuestion(
            childTID: context.childTaskID,
            parentTaskID: context.parentTaskID,
            parentRoleID: context.parentRoleDef.id,
            parentTeam: context.parentTeam,
            targetTeamName: context.targetTeam.name,
            client: context.client,
            globalConfig: context.config,
            delegate: context.delegate,
            logger: context.networkLogger
        )
        guard context.delegate.isCurrentFolderLifecycle(context.lifecycle) else { return context.folderChanged }
        if !answered {
            context.delegate.stopEngineForTask(context.childTaskID)
            await clearDelegationFields(
                parentTID: context.parentTaskID, stepID: context.stepID, delegate: context.delegate
            )
            return makeErrorEnvelope(
                code: .commandFailed,
                message: "Failed to answer the delegated team's question — aborting delegation."
            )
        }
        return nil
    }

    private func handleNeedsAcceptanceOutcome(context: DelegationAwaitContext) async -> String? {
        let closed = await context.delegate.closeTask(taskID: context.childTaskID)
        guard context.delegate.isCurrentFolderLifecycle(context.lifecycle) else { return context.folderChanged }
        if !closed {
            context.delegate.stopEngineForTask(context.childTaskID)
            await clearDelegationFields(
                parentTID: context.parentTaskID, stepID: context.stepID, delegate: context.delegate
            )
            return makeErrorEnvelope(
                code: .commandFailed,
                message: "Could not close delegated task #\(context.childTaskID) after acceptance — the parent persistence layer rejected the close. Aborting delegation."
            )
        }
        return nil
    }

    private func handleChildFailedOutcome(
        context: DelegationAwaitContext,
        prefix: String,
        fallbackReason: String
    ) async -> String {
        let current = context.delegate.lastErrorMessageForTask(context.childTaskID)
        let attributable: String? = (current != context.baselineErrorAtEntry) ? current : nil
        let reason = attributable ?? fallbackReason
        await clearDelegationFields(
            parentTID: context.parentTaskID, stepID: context.stepID, delegate: context.delegate
        )
        return makeErrorEnvelope(code: .commandFailed, message: "\(prefix): \(reason)")
    }

    private func handleParentMessageQueuedOutcome(
        text: String,
        context: DelegationAwaitContext
    ) async -> String {
        let childPaused = await context.delegate.pauseRun(taskID: context.childTaskID)
        guard context.delegate.isCurrentFolderLifecycle(context.lifecycle) else { return context.folderChanged }
        if let childTask = context.delegate.loadedTask(context.childTaskID), childTask.closedAt != nil {
            await clearDelegationFields(
                parentTID: context.parentTaskID, stepID: context.stepID, delegate: context.delegate
            )
            return await buildSuccessEnvelope(
                childTID: context.childTaskID,
                targetTeam: context.targetTeam,
                isGeneratedFlow: context.isGeneratedFlow,
                generationWarnings: context.generationWarnings,
                delegate: context.delegate
            )
        }
        if let childTask = context.delegate.loadedTask(context.childTaskID),
           childTask.derivedStatusFromActiveRun() == .failed {
            return await handleChildFailedOutcome(
                context: context,
                prefix: "Delegated task #\(context.childTaskID) failed concurrently with a Supervisor interrupt",
                fallbackReason: "unknown failure"
            )
        }
        guard childPaused else {
            return makeErrorEnvelope(
                code: .commandFailed,
                message: "Could not pause delegated task #\(context.childTaskID) to deliver the "
                    + "Supervisor's message, and it is neither closed nor failed. The "
                    + "child may still be running — re-read it with task_status before "
                    + "sending further instructions."
            )
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return buildPausedEnvelope(
            childTID: context.childTaskID,
            targetTeamName: context.targetTeam.name,
            supervisorMessage: trimmed
        )
    }
}
