import Foundation

// The single-iteration tool-loop orchestrator. Extracted from the core; it
// delegates to the focused +Streaming / +StepFlowControl / +ToolExecution /
// +ToolResultProcessing / +ToolLoopState methods.
extension LLMExecutionService {

    // MARK: - LLM Tool Iteration

    /// Run exactly one assistant generation + optional tool execution pass.
    ///
    /// This method orchestrates a single LLM iteration by delegating to focused methods:
    /// - `applyPlanningPhase` — authorizes the iteration's toolset for the planning phase
    /// - `performStreamingCall` — executes the LLM streaming call and collects tokens
    /// - `processStreamingResult` — appends the assistant turn to the wire and the log
    /// - `handleNoToolCalls` — handles missing tool calls (learning + retry)
    /// - `executeToolCalls` — executes tools through `ToolRuntime`
    /// - `processToolResults` — processes results (teammate, meeting, scratchpad, errors)
    /// - `handleSupervisorAutoAnswer` — auto-answers Supervisor questions in autonomous mode
    /// - `checkAndInjectLoopWarning` — detects and warns about looping patterns
    func runOneLLMToolIteration(
        stepID: String,
        roleForMessage: Role,
        client: any LLMClient,
        config: LLMConfig,
        tools: [ToolSchema],
        runtime: ToolRuntime,
        /// The catalogue this STEP froze at entry — what `tools` and the registry were
        /// built from. Compared against the live one each iteration to detect drift.
        mcpTools: MCPResolvedTools = .empty,
        task: NTMSTask,
        runIndex: Int,
        stepIndex: Int,
        supervisorMode: SupervisorMode,
        conversationMessages: inout [ChatMessage],
        tracker: ToolCallTracker,
        memoryStore: MemoryTagStore,
        cumulativeUsage: inout TokenUsage,
        networkLogger: NetworkLogger? = nil,
        toolObserver: (([StepToolCall], [ToolExecutionResult]) -> Void)? = nil,
        onResolvedModel: ((String) -> Void)? = nil,
        mainModelSupportsVision: Bool? = nil,
        onToolsUpdated: (([ToolSchema]) -> Void)? = nil
    ) async throws -> LLMStepStop {
        guard let delegate else { return .toolFailure(message: "Delegate not available") }
        var config = config
        var tools = tools
        var task = Self.refreshedTaskSnapshot(task, delegate: delegate)
        let resolvedTeam = resolveTeam(task: task)
        var step = task.runs[runIndex].steps[stepIndex]
        let roleDefinition = resolvedTeam?.findRole(byIdentifier: step.effectiveRoleID)

        // 2. Apply planning phase authorization (wire catalog stays constant for prefix cache).
        let authorization = await applyPlanningPhase(
            stepID: stepID,
            taskID: task.id,
            tools: tools,
            step: step,
            team: resolvedTeam,
            conversationMessages: &conversationMessages,
            roleDefinition: roleDefinition
        )

        // 2-bis. Consume any pending compaction epoch after planning and before queued messages.
        await compactIfRequested(
            stepID: stepID,
            taskID: task.id,
            authorization: authorization,
            step: step,
            client: client,
            config: config,
            tools: tools,
            networkLogger: networkLogger,
            roleForMessage: roleForMessage,
            conversationMessages: &conversationMessages
        )

        // 2a. Deliver any queued Supervisor message and refresh snapshot so gates see it immediately.
        let refreshedSnapshot = await injectSupervisorMessageAndRefresh(
            stepID: stepID,
            task: task,
            runIndex: runIndex,
            stepIndex: stepIndex,
            roleID: step.effectiveRoleID,
            tracker: tracker,
            delegate: delegate,
            conversationMessages: &conversationMessages
        )
        task = refreshedSnapshot.task
        step = refreshedSnapshot.step

        // 2a-bis. Live Autovisor toolset refresh on mid-pass human presence or policy changes.
        if let refreshedTools = maybeRefreshAutovisorTools(
            stepID: stepID,
            task: task,
            runIndex: runIndex,
            step: step,
            roleDefinition: roleDefinition,
            roleForMessage: roleForMessage,
            team: resolvedTeam,
            supervisorMode: supervisorMode,
            mcpTools: mcpTools,
            mainModelSupportsVision: mainModelSupportsVision,
            toolCallingMode: config.toolCallingMode,
            currentTools: tools,
            conversationMessages: &conversationMessages
        ) {
            tools = refreshedTools
            onToolsUpdated?(refreshedTools)
        }

        // 2-ter / 2-quater. Narrow runtime authorization for superseded runners and MCP drift.
        let iterationAuth = computeIterationAuthorization(
            task: task,
            runIndex: runIndex,
            roleID: step.effectiveRoleID,
            tools: tools,
            authorization: authorization,
            mcpTools: mcpTools,
            delegate: delegate
        )

        // 2b. Stream response and update prefix-cache / truncation / compaction accounting.
        let streamResult = try await streamIterationAndRecordMetrics(
            stepID: stepID,
            task: task,
            roleForMessage: roleForMessage,
            client: client,
            config: &config,
            tools: tools,
            conversationMessages: &conversationMessages,
            cumulativeUsage: &cumulativeUsage,
            networkLogger: networkLogger,
            onResolvedModel: onResolvedModel
        )

        // 2c. Top-level thinking-loop break: recover before appending the turn.
        if let loopSignal = streamResult.thinkingLoopSignal {
            return await handleStreamLoopBreak(
                stepID: stepID, signal: loopSignal, task: task,
                roleForMessage: roleForMessage, supervisorMode: supervisorMode,
                allowedToolNames: iterationAuth.allowedToolNames,
                conversationMessages: &conversationMessages)
        }
        resetThinkingLoopBreakCount(stepID: stepID, taskID: task.id)

        // 3. Append the assistant turn (and any tool calls) to the wire and the log.
        await processStreamingResult(
            streamResult, stepID: stepID, taskID: task.id,
            conversationMessages: &conversationMessages)

        // 4. If no tool calls, handle accordingly.
        if streamResult.resolvedToolCalls.isEmpty {
            return await handleNoToolCalls(
                stepID: stepID,
                result: streamResult,
                roleForMessage: roleForMessage,
                task: task,
                runIndex: runIndex,
                stepIndex: stepIndex,
                tracker: tracker,
                roleDefinition: roleDefinition,
                allowedToolNames: iterationAuth.allowedToolNames,
                knownNames: iterationAuth.stepKnownNames,
                wireIsMidPlanning: authorization.wireIsMidPlanning,
                runtime: runtime,
                conversationMessages: &conversationMessages
            )
        }

        // 5. Execute tool calls (authorization + identical-write guard).
        resetCountersOnParseableToolCall(stepID: stepID, taskID: task.id)
        let isAskSupervisorOnly = Self.isAskSupervisorOnlyTurn(streamResult.resolvedToolCalls)
        if isAskSupervisorOnly,
           let stop = await handleNonProductiveAskSupervisorTurn(
               calls: streamResult.resolvedToolCalls,
               stepID: stepID,
               taskID: task.id,
               roleDefinition: roleDefinition,
               conversationMessages: &conversationMessages
           ) {
            return stop
        }

        let gateResults = await runToolPermissionGates(
            resolvedToolCalls: streamResult.resolvedToolCalls,
            allowedToolNames: iterationAuth.allowedToolNames,
            mcpTools: mcpTools,
            isPlanningPhase: authorization.isPlanningPhase,
            stepID: stepID,
            taskID: task.id,
            supervisorMode: supervisorMode,
            task: task,
            step: step,
            client: client,
            config: config,
            networkLogger: networkLogger
        )
        let toolResults = await executeAndMergeToolCalls(
            resolvedToolCalls: streamResult.resolvedToolCalls,
            gateResults: gateResults,
            iterationAuth: iterationAuth,
            mcpTools: mcpTools,
            authorization: authorization,
            runtime: runtime,
            tracker: tracker,
            task: task,
            runIndex: runIndex,
            roleID: step.effectiveRoleID,
            stepConfig: config,
            client: client
        )
        toolObserver?(streamResult.resolvedToolCalls, toolResults)

        // 6. Process tool results (teammate, meeting, scratchpad, errors, learning).
        let outcome = await processToolResults(
            resolvedToolCalls: streamResult.resolvedToolCalls,
            results: toolResults,
            stepID: stepID,
            roleForMessage: roleForMessage,
            task: task,
            runIndex: runIndex,
            stepIndex: stepIndex,
            assistantContent: streamResult.assistantContent,
            client: client,
            config: config,
            tracker: tracker,
            memoryStore: memoryStore,
            wireIsMidPlanning: authorization.wireIsMidPlanning,
            allowedToolNames: iterationAuth.allowedToolNames,
            dynamicSchemas: tools.filter { MCPToolNaming.isMCPName($0.name) },
            conversationMessages: &conversationMessages,
            networkLogger: networkLogger
        )

        return try await finalizeToolIterationStop(
            outcome: outcome,
            isAskSupervisorOnly: isAskSupervisorOnly,
            stepID: stepID,
            supervisorMode: supervisorMode,
            task: task,
            runIndex: runIndex,
            stepIndex: stepIndex,
            roleDefinition: roleDefinition,
            client: client,
            config: config,
            tracker: tracker,
            allowedToolNames: iterationAuth.allowedToolNames,
            networkLogger: networkLogger,
            conversationMessages: &conversationMessages
        )
    }

    private struct IterationTaskSnapshot {
        let task: NTMSTask
        let step: StepExecution
    }

    private struct IterationToolAuthorization {
        let allowedToolNames: Set<String>
        let supersededToolNames: Set<String>
        let mcpDrift: MCPToolDrift
        let liveMCPToolNames: Set<String>
        let stepKnownNames: Set<String>
    }

    private func compactIfRequested(
        stepID: String,
        taskID: Int,
        authorization: PlanningPhasePolicy.Authorization,
        step: StepExecution,
        client: any LLMClient,
        config: LLMConfig,
        tools: [ToolSchema],
        networkLogger: NetworkLogger?,
        roleForMessage: Role,
        conversationMessages: inout [ChatMessage]
    ) async {
        guard let reason = executionStates[TaskStepKey(taskID: taskID, stepID: stepID)]?
            .compactRequested, !authorization.wireIsMidPlanning else { return }
        await compactConversationInLoop(
            stepID: stepID,
            taskID: taskID,
            reason: reason,
            step: step,
            client: client,
            config: config,
            tools: tools,
            networkLogger: networkLogger,
            roleForMessage: roleForMessage,
            conversationMessages: &conversationMessages
        )
    }

    private func injectSupervisorMessageAndRefresh(
        stepID: String,
        task: NTMSTask,
        runIndex: Int,
        stepIndex: Int,
        roleID: String,
        tracker: ToolCallTracker,
        delegate: LLMExecutionDelegate,
        conversationMessages: inout [ChatMessage]
    ) async -> IterationTaskSnapshot {
        let initialStep = task.runs[runIndex].steps[stepIndex]
        guard isExecutionLive(stepID: stepID, taskID: task.id) else {
            return IterationTaskSnapshot(task: task, step: initialStep)
        }
        let deliveredExternalInformation = await injectQueuedSupervisorMessage(
            stepID: stepID,
            taskID: task.id,
            roleID: roleID,
            conversationMessages: &conversationMessages
        )
        if deliveredExternalInformation {
            tracker.noteExternalInformationArrived()
            let refreshedTask = Self.refreshedTaskSnapshot(task, delegate: delegate)
            if refreshedTask.runs.indices.contains(runIndex),
               refreshedTask.runs[runIndex].steps.indices.contains(stepIndex) {
                return IterationTaskSnapshot(task: refreshedTask, step: refreshedTask.runs[runIndex].steps[stepIndex])
            }
        }
        return IterationTaskSnapshot(task: task, step: initialStep)
    }

    private func maybeRefreshAutovisorTools(
        stepID: String,
        task: NTMSTask,
        runIndex: Int,
        step: StepExecution,
        roleDefinition: TeamRoleDefinition?,
        roleForMessage: Role,
        team: Team?,
        supervisorMode: SupervisorMode,
        mcpTools: MCPResolvedTools,
        mainModelSupportsVision: Bool?,
        toolCallingMode: ToolCallingMode,
        currentTools: [ToolSchema],
        conversationMessages: inout [ChatMessage]
    ) -> [ToolSchema]? {
        guard team?.templateID == AutovisorConstants.teamTemplateID else { return nil }
        return refreshAutovisorToolsIfNeeded(
            stepID: stepID,
            task: task,
            runIndex: runIndex,
            step: step,
            roleDefinition: roleDefinition,
            roleForMessage: roleForMessage,
            team: team,
            supervisorMode: supervisorMode,
            mcpTools: mcpTools,
            mainModelSupportsVision: mainModelSupportsVision,
            toolCallingMode: toolCallingMode,
            currentTools: currentTools,
            conversationMessages: &conversationMessages
        )
    }

    private func computeIterationAuthorization(
        task: NTMSTask,
        runIndex: Int,
        roleID: String,
        tools: [ToolSchema],
        authorization: PlanningPhasePolicy.Authorization,
        mcpTools: MCPResolvedTools,
        delegate: any LLMStateDelegate
    ) -> IterationToolAuthorization {
        let supersededToolNames: Set<String> =
            Self.isWorkSuperseded(run: task.runs[runIndex], roleID: roleID)
                ? Set(tools.map(\.name)).intersection(Self.supersededRunners)
                : []
        let liveMCPTools = delegate.mcpTools ?? .empty
        let mcpDrift = mcpTools.drift(against: liveMCPTools)
        let authorizedToolNames: Set<String> = authorization.isPlanningPhase
            ? authorization.allowed
            : Set(tools.map(\.name))
        let allowedToolNames = authorizedToolNames
            .subtracting(supersededToolNames)
            .subtracting(mcpDrift.names)
        return IterationToolAuthorization(
            allowedToolNames: allowedToolNames,
            supersededToolNames: supersededToolNames,
            mcpDrift: mcpDrift,
            liveMCPToolNames: liveMCPTools.modelFacingNames,
            stepKnownNames: HarmonyToolCallParser.knownNames(advertising: tools)
        )
    }

    private func streamIterationAndRecordMetrics(
        stepID: String,
        task: NTMSTask,
        roleForMessage: Role,
        client: any LLMClient,
        config: inout LLMConfig,
        tools: [ToolSchema],
        conversationMessages: inout [ChatMessage],
        cumulativeUsage: inout TokenUsage,
        networkLogger: NetworkLogger?,
        onResolvedModel: ((String) -> Void)?
    ) async throws -> StreamingResult {
        let messagesToSend = conversationMessages
        let toolSchemaText = NativeLMStudioClient.toolSchemaTextForMeasurement(
            tools: tools, messages: messagesToSend, mode: config.toolCallingMode)
        var prefixObservation = await prefixLedger.record(
            baseURL: config.baseURLString,
            model: config.modelName,
            owner: .step(taskID: task.id, stepID: stepID),
            messages: messagesToSend,
            toolSchemaText: toolSchemaText)
        if config.toolCallingMode == .native {
            lastNativeToolsHashByStep[TaskStepKey(taskID: task.id, stepID: stepID)] =
                PromptPrefixFingerprint.fold(PromptPrefixFingerprint.fnvOffsetBasis, toolSchemaText)
        }
        await warnIfContextBudgetExceeded(
            stepID: stepID, taskID: task.id, client: client, config: config,
            promptTokens: prefixObservation.totalPromptTokens, messages: messagesToSend)

        let streamResult = try await executeStreamingAttempt(
            stepID: stepID,
            taskID: task.id,
            roleForMessage: roleForMessage,
            client: client,
            config: config,
            tools: tools,
            messagesToSend: messagesToSend,
            networkLogger: networkLogger,
            onResolvedModel: onResolvedModel
        )
        prefixObservation = await syncStreamResolvedModelIfChanged(
            streamResult: streamResult,
            stepID: stepID,
            taskID: task.id,
            config: &config,
            client: client,
            messagesToSend: messagesToSend,
            toolSchemaText: toolSchemaText,
            currentObservation: prefixObservation,
            onResolvedModel: onResolvedModel
        )
        if let usage = streamResult.tokenUsage { cumulativeUsage.accumulate(usage) }

        let serverPromptTokens = streamResult.serverPrefill?.promptTokens
            ?? streamResult.tokenUsage?.inputTokens
        await confirmContextTruncation(
            stepID: stepID, taskID: task.id, config: config,
            appendedTokens: prefixObservation.appendedTokens,
            serverPromptTokens: serverPromptTokens)
        await evaluateCompactionTrigger(
            stepID: stepID, taskID: task.id, client: client, config: config,
            serverPromptTokens: serverPromptTokens)
        await reportPrefixCacheMissIfAny(
            stepID: stepID, taskID: task.id, runID: task.runs.last?.id,
            config: config, observation: prefixObservation,
            serverPrefill: streamResult.serverPrefill,
            clientResidency: streamResult.clientResidency)
        stripSingleUseImages(
            stepID: stepID,
            taskID: task.id,
            messagesToSend: messagesToSend,
            conversationMessages: &conversationMessages
        )
        return streamResult
    }

    private func executeStreamingAttempt(
        stepID: String,
        taskID: Int,
        roleForMessage: Role,
        client: any LLMClient,
        config: LLMConfig,
        tools: [ToolSchema],
        messagesToSend: [ChatMessage],
        networkLogger: NetworkLogger?,
        onResolvedModel: ((String) -> Void)?
    ) async throws -> StreamingResult {
        var midStepResolvedModel: String?
        do {
            return try await performStreamingCall(
                stepID: stepID,
                taskID: taskID,
                roleForMessage: roleForMessage,
                client: client,
                config: config,
                tools: tools,
                conversationMessages: messagesToSend,
                networkLogger: networkLogger,
                roleName: roleForMessage.displayName.isEmpty ? nil : roleForMessage.displayName,
                onResolvedModel: { [baseConfig = config] resolvedModel in
                    midStepResolvedModel = resolvedModel
                    onResolvedModel?(resolvedModel)
                    var updated = baseConfig
                    updated.modelName = resolvedModel
                    self.recordActiveModel(stepID: stepID, taskID: taskID, config: updated)
                }
            )
        } catch {
            if !Task.isCancelled,
               !CancellationClassifier.isCancellation(error),
               let resolvedModel = midStepResolvedModel
            {
                var updated = config
                updated.modelName = resolvedModel
                await syncMidStepResolvedModel(resolvedModel, config: updated, client: client)
            }
            throw error
        }
    }

    private func syncStreamResolvedModelIfChanged(
        streamResult: StreamingResult,
        stepID: String,
        taskID: Int,
        config: inout LLMConfig,
        client: any LLMClient,
        messagesToSend: [ChatMessage],
        toolSchemaText: String,
        currentObservation: PromptPrefixLedger.Observation,
        onResolvedModel: ((String) -> Void)?
    ) async -> PromptPrefixLedger.Observation {
        guard let resolvedModel = streamResult.resolvedModelName,
              !resolvedModel.isEmpty,
              resolvedModel != config.modelName else {
            return currentObservation
        }
        config.modelName = resolvedModel
        onResolvedModel?(resolvedModel)
        recordActiveModel(stepID: stepID, taskID: taskID, config: config)
        let updatedObservation = await prefixLedger.record(
            baseURL: config.baseURLString,
            model: resolvedModel,
            owner: .step(taskID: taskID, stepID: stepID),
            messages: messagesToSend,
            toolSchemaText: toolSchemaText)
        executionStates[TaskStepKey(taskID: taskID, stepID: stepID)]?
            .expectedPrefixResetPending = true
        await syncMidStepResolvedModel(resolvedModel, config: config, client: client)
        return updatedObservation
    }

    private func stripSingleUseImages(
        stepID: String,
        taskID: Int,
        messagesToSend: [ChatMessage],
        conversationMessages: inout [ChatMessage]
    ) {
        // Images are single-use so subsequent iterations keep their byte-identical prefix.
        let sentImages = messagesToSend.contains { !($0.imageContent?.isEmpty ?? true) }
        if sentImages {
            for index in conversationMessages.indices
            where !(conversationMessages[index].imageContent?.isEmpty ?? true) {
                conversationMessages[index].imageContent = nil
            }
        }
        executionStates[TaskStepKey(taskID: taskID, stepID: stepID)]?
            .lastRequestCarriedImages = sentImages
    }

    private nonisolated static func isAskSupervisorOnlyTurn(_ calls: [StepToolCall]) -> Bool {
        let toolNamesThisTurn = Set(calls.map(\.name))
        return !toolNamesThisTurn.isEmpty
            && toolNamesThisTurn.isSubset(of: ToolNames.supervisorAskTools)
    }

    private func handleNonProductiveAskSupervisorTurn(
        calls: [StepToolCall],
        stepID: String,
        taskID: Int,
        roleDefinition: TeamRoleDefinition?,
        conversationMessages: inout [ChatMessage]
    ) async -> LLMStepStop? {
        guard let stop = await noteNonProductiveTurn(
            stepID: stepID, taskID: taskID, roleDefinition: roleDefinition
        ) else {
            return nil
        }
        await recordCallsNotRun(
            calls, stepID: stepID, taskID: taskID, conversationMessages: &conversationMessages
        )
        return stop
    }

    private func runToolPermissionGates(
        resolvedToolCalls: [StepToolCall],
        allowedToolNames: Set<String>,
        mcpTools: MCPResolvedTools,
        isPlanningPhase: Bool,
        stepID: String,
        taskID: Int,
        supervisorMode: SupervisorMode,
        task: NTMSTask,
        step: StepExecution,
        client: any LLMClient,
        config: LLMConfig,
        networkLogger: NetworkLogger?
    ) async -> [Int: ToolExecutionResult] {
        var gateResults = await gateBashCalls(
            resolvedToolCalls: resolvedToolCalls,
            allowedToolNames: allowedToolNames,
            isPlanningPhase: isPlanningPhase,
            stepID: stepID,
            taskID: taskID,
            supervisorMode: supervisorMode,
            task: task,
            client: client,
            config: config,
            networkLogger: networkLogger
        )
        let computerUseGateResults = await gateComputerUseCalls(
            resolvedToolCalls: resolvedToolCalls,
            allowedToolNames: allowedToolNames,
            stepID: stepID,
            taskID: taskID,
            supervisorMode: supervisorMode,
            task: task,
            client: client,
            config: config,
            networkLogger: networkLogger
        )
        gateResults.merge(computerUseGateResults) { _, computerUseResult in computerUseResult }
        let mcpGateResults = await gateMCPCalls(
            resolvedToolCalls: resolvedToolCalls,
            allowedToolNames: allowedToolNames,
            mcpTools: mcpTools,
            isPlanningPhase: isPlanningPhase,
            stepID: stepID,
            taskID: taskID,
            supervisorMode: supervisorMode,
            task: task,
            client: client,
            config: config,
            networkLogger: networkLogger
        )
        gateResults.merge(mcpGateResults) { _, mcpResult in mcpResult }
        let macOSGateResults = await gateMacOSCalls(
            resolvedToolCalls: resolvedToolCalls,
            allowedToolNames: allowedToolNames,
            stepID: stepID,
            taskID: taskID,
            supervisorMode: supervisorMode,
            task: task,
            step: step,
            client: client,
            config: config,
            networkLogger: networkLogger
        )
        gateResults.merge(macOSGateResults) { _, macOSResult in macOSResult }
        return gateResults
    }

    private func executeAndMergeToolCalls(
        resolvedToolCalls: [StepToolCall],
        gateResults: [Int: ToolExecutionResult],
        iterationAuth: IterationToolAuthorization,
        mcpTools: MCPResolvedTools,
        authorization: PlanningPhasePolicy.Authorization,
        runtime: ToolRuntime,
        tracker: ToolCallTracker,
        task: NTMSTask,
        runIndex: Int,
        roleID: String,
        stepConfig: LLMConfig,
        client: any LLMClient
    ) async -> [ToolExecutionResult] {
        let callsToExecute = resolvedToolCalls.enumerated()
            .filter { gateResults[$0.offset] == nil }
            .map(\.element)
        let gateRefusals = Self.gateRefusalsToLog(
            resolvedToolCalls: resolvedToolCalls, gateResults: gateResults)
        let executedResults = await executeToolCalls(
            resolvedToolCalls: callsToExecute,
            gateRefusals: gateRefusals,
            allowedToolNames: iterationAuth.allowedToolNames,
            phaseWithheldToolNames: authorization.withheldByPhase,
            supersededToolNames: iterationAuth.supersededToolNames,
            mcpDrift: iterationAuth.mcpDrift,
            mcpWithheldToolNames: mcpTools.withheldNames,
            mcpKnownToolNames: iterationAuth.liveMCPToolNames,
            isPlanningPhase: authorization.isPlanningPhase,
            runtime: runtime,
            tracker: tracker,
            task: task,
            runIndex: runIndex,
            roleID: roleID,
            stepConfig: stepConfig,
            client: client
        )
        var toolResults: [ToolExecutionResult] = []
        toolResults.reserveCapacity(resolvedToolCalls.count)
        var executedIndex = 0
        for index in resolvedToolCalls.indices {
            if let synthetic = gateResults[index] {
                toolResults.append(synthetic)
            } else if executedIndex < executedResults.count {
                toolResults.append(executedResults[executedIndex])
                executedIndex += 1
            }
        }
        return toolResults
    }

    private func finalizeToolIterationStop(
        outcome: ToolResultsOutcome,
        isAskSupervisorOnly: Bool,
        stepID: String,
        supervisorMode: SupervisorMode,
        task: NTMSTask,
        runIndex: Int,
        stepIndex: Int,
        roleDefinition: TeamRoleDefinition?,
        client: any LLMClient,
        config: LLMConfig,
        tracker: ToolCallTracker,
        allowedToolNames: Set<String>,
        networkLogger: NetworkLogger?,
        conversationMessages: inout [ChatMessage]
    ) async throws -> LLMStepStop {
        // 6a. Productivity accounting — the sole writer of the no-tool ceiling's reset.
        switch ToolTurnProductivity.classify(
            isAskSupervisorOnly: isAskSupervisorOnly, toolResults: outcome.effectiveResults)
        {
        case .productive:
            executionStates[TaskStepKey(taskID: task.id, stepID: stepID)]?
                .consecutiveNonProductiveTurns = 0
        case .nonProductive:
            if let stop = await noteNonProductiveTurn(
                stepID: stepID, taskID: task.id, roleDefinition: roleDefinition)
            {
                return stop
            }
        case .alreadyCounted:
            break
        }
        // 6b. Handle Supervisor question before artifact completeness so questions never drop.
        if let autoAnswerStop = try await handleSupervisorAutoAnswer(
            outcome: outcome,
            stepID: stepID,
            supervisorMode: supervisorMode,
            task: task,
            runIndex: runIndex,
            stepIndex: stepIndex,
            client: client,
            config: config,
            networkLogger: networkLogger,
            conversationMessages: &conversationMessages
        ) {
            return autoAnswerStop
        }
        if outcome.shouldStopForSupervisor, let question = outcome.supervisorQuestion {
            return .needsSupervisorInput(question: question, inquiry: outcome.supervisorInquiry)
        }
        // 7. Check if all expected artifacts have been created → auto-complete.
        if let artifactStop = checkArtifactCompleteness(stepID: stepID, taskID: task.id) {
            return artifactStop
        }
        // 8. Check for looping patterns.
        await checkAndInjectLoopWarning(
            stepID: stepID,
            taskID: task.id,
            tracker: tracker,
            allowedToolNames: allowedToolNames,
            conversationMessages: &conversationMessages
        )
        return .continueLoop
    }

    // MARK: - Live Autovisor Toolset Refresh

    /// Re-resolves an Autovisor step's toolset mid-pass when live approval presence
    /// (`humanPresent` flipping `false → true` after a mid-pass human message) or
    /// `delegate.macOSIntegrationsPolicy` changed since the active `tools` array was built.
    ///
    /// Returns the replacement `[ToolSchema]` iff the resolved toolset actually changed;
    /// otherwise returns `nil` without mutating `conversationMessages` or arming a prefix reset.
    private func refreshAutovisorToolsIfNeeded(
        stepID: String,
        task: NTMSTask,
        runIndex: Int,
        step: StepExecution,
        roleDefinition: TeamRoleDefinition?,
        roleForMessage: Role,
        team: Team?,
        supervisorMode: SupervisorMode,
        mcpTools: MCPResolvedTools,
        mainModelSupportsVision: Bool?,
        toolCallingMode: ToolCallingMode,
        currentTools: [ToolSchema],
        conversationMessages: inout [ChatMessage]
    ) -> [ToolSchema]? {
        guard let delegate else { return nil }
        let stepKey = TaskStepKey(taskID: task.id, stepID: stepID)
        let liveHumanPresent = approvalHumanPresent(
            task: task, step: step, supervisorMode: supervisorMode)
        let liveMacOSPolicy = delegate.macOSIntegrationsPolicy
        let liveSnapshot = StepExecutionState.AutovisorToolsSnapshot(
            humanPresent: liveHumanPresent, macOSPolicy: liveMacOSPolicy)

        // Fast path: neither approval presence nor macOS policy moved since the last
        // resolution — keep `tools` and `conversationMessages[0]` byte-identical.
        if executionStates[stepKey]?.autovisorToolsSnapshot == liveSnapshot {
            return nil
        }

        let storage = EffectiveToolset.Storage.from(orchestratorURL: delegate.workFolderURL)
        let workSuperseded = Self.isWorkSuperseded(
            run: task.runs[runIndex], roleID: step.effectiveRoleID)
        let refreshedTools = resolveStepTools(
            roleDefinition: roleDefinition,
            roleForMessage: roleForMessage,
            team: team,
            humanPresent: liveHumanPresent,
            workSuperseded: workSuperseded,
            mcpTools: mcpTools,
            storage: storage,
            mainModelSupportsVision: mainModelSupportsVision
        )
        executionStates[stepKey]?.autovisorToolsSnapshot = liveSnapshot

        guard refreshedTools != currentTools else { return nil }

        let promptChanged = Self.refreshAutovisorSystemPromptTools(
            in: &conversationMessages, tools: refreshedTools, mode: toolCallingMode)
        // Arm the one-shot prefix-reset exemption only when the outgoing wire prefix
        // actually moves: `conversationMessages[0]` changed, `.native` top-level `tools`
        // changed, or `.promptTaught` auto-appends `buildToolSchemaSection` (no inline
        // `toolBlockMarker` in `conversationMessages[0]`). A custom `.promptTaught`
        // template carrying `toolBlockMarker` without a Harmony body sends unchanged
        // bytes and must not swallow a genuine server-side cache drop.
        let wireToolsPayloadChanged = toolCallingMode == .native
            || !ChatWireProjection.joinedSystemPrompt(conversationMessages)
            .contains(NativeLMStudioClient.toolBlockMarker)
        if promptChanged || wireToolsPayloadChanged {
            executionStates[stepKey]?.expectedPrefixResetPending = true
        }
        return refreshedTools
    }

    // MARK: - Context Budget

    /// Fires the context-overflow banner at most once per step.
    ///
    /// Once per step, not once per iteration: the banner is a single coalescing slot, and a
    /// prompt that overflows on iteration N overflows on every later one too (the
    /// conversation only grows), so re-posting would clobber every other message the user
    /// needs to see for the rest of the step.
    ///
    /// Takes the ALREADY-RENDERED `toolSchemaText` rather than `[ToolSchema]`: the caller shares
    /// one render with `prefixLedger.record`, and the append rule (empty tools, and a system
    /// prompt that already carries the catalog) has a single owner in
    /// `NativeLMStudioClient.toolSchemaTextForMeasurement`. Re-deriving it here is how the two
    /// measurement surfaces came to carry independent copies of the same wire-mirroring gate.
    func warnIfContextBudgetExceeded(
        stepID: String,
        taskID: Int,
        client: any LLMClient,
        config: LLMConfig,
        promptTokens estimate: Int,
        messages: [ChatMessage]
    ) async {
        let stepKey = TaskStepKey(taskID: taskID, stepID: stepID)
        // A missing entry means the step is not executing — `?.` yields nil, which fails
        // this comparison, so a torn-down step never probes or warns.
        guard executionStates[stepKey]?.didWarnContextOverflow == false else { return }

        let cacheKey = "\(config.baseURLString.normalizedBaseURL)|\(config.modelName)"
        // Memoize only a REAL answer. The old code cached `nil` for the service's
        // lifetime on the rationale that "a server which doesn't report a window won't
        // start mid-run" — true of `/api/show`, false of `/api/ps`, which reports
        // nothing precisely while the model is cold. That is the state of the first
        // probe of every session, so caching it is what left the net permanently
        // unarmed. Re-probe at most once per step instead: the latch below fires on the
        // first warning anyway, so a step pays at most one extra round-trip.
        let contextLength: Int?
        if let cached = probedContextLengths[cacheKey], let value = cached {
            contextLength = value
        } else if executionStates[stepKey]?.probedContextKeys.contains(cacheKey) == true {
            contextLength = nil
        } else {
            executionStates[stepKey]?.probedContextKeys.insert(cacheKey)
            contextLength = await client.modelContextLength(config: config)
            if contextLength != nil { probedContextLengths[cacheKey] = contextLength }
        }

        // No window → the verdict below can only ever be `.unknown`.
        // The estimate arrives precomputed: it is `PromptPrefixLedger.record`'s
        // `totalPromptTokens`, priced in the same walk that fingerprints the
        // request — this function no longer re-walks the conversation.
        guard let contextLength else { return }

        guard case .exceeded(let promptTokens, let window) =
            ContextBudgetPolicy.verdict(promptTokens: estimate, contextLength: contextLength)
        else { return }

        executionStates[stepKey]?.didWarnContextOverflow = true
        delegate?.setLastErrorMessageForUI(
            ContextBudgetPolicy.warningMessage(
                modelName: config.modelName,
                promptTokens: promptTokens,
                contextLength: window,
                provider: config.provider,
                shortening: .of(
                    messages: messages,
                    workFolderContext: delegate?.snapshot?.workFolder.settings.context ?? "")))
    }

    /// Post-send counterpart to `warnIfContextBudgetExceeded`, for the case that surface is
    /// structurally blind to: the window probe FAILED, so nothing warned before sending, and the
    /// server quietly truncated the prompt.
    ///
    /// This is the single most common real misconfiguration on a stock Ollama install — its
    /// runtime window is `OLLAMA_CONTEXT_LENGTH` (~4096) regardless of what the architecture
    /// supports, `modelContextLength` deliberately returns nil rather than overstating it, and an
    /// oversized prompt comes back HTTP 200 with the head silently dropped. The head is segment 0:
    /// the system prompt and tool catalog the prefix cache keys on. So the cache misses on every
    /// single turn while the ledger — which fingerprints what we SENT — reports `.reused` and the
    /// user sees only "the model ignores its instructions, and it's slow".
    ///
    /// Measured, never manufactured: the evidence is the server's own token count. The nil-probe
    /// rule in `ContextBudgetPolicy.verdict` is untouched.
    ///
    /// Runs BEFORE `reportPrefixCacheMissIfAny` so the latch it sets suppresses the strictly less
    /// severe cache banner for this same request (exemption 3) — a prompt whose head is being
    /// dropped has no cache to reason about.
    func confirmContextTruncation(
        stepID: String,
        taskID: Int,
        config: LLMConfig,
        appendedTokens: Int,
        serverPromptTokens: Int?
    ) async {
        let stepKey = TaskStepKey(taskID: taskID, stepID: stepID)
        guard executionStates[stepKey]?.didWarnContextOverflow == false else { return }

        // Remember this request's count for the next comparison regardless of the verdict — the
        // signal is a DELTA, so a request that says nothing still has to leave its baseline.
        let previous = executionStates[stepKey]?.lastServerPromptTokens
        if let serverPromptTokens, serverPromptTokens > 0 {
            executionStates[stepKey]?.lastServerPromptTokens = serverPromptTokens
        }

        // Never on a server that refuses rather than truncates: there a count that did not grow
        // has another cause, and this banner would name a failure the server cannot have.
        guard !config.provider.refusesOversizedPrompt else { return }

        // Only when the pre-send probe had no answer. A successful probe already owns this case
        // and warns before the tokens are spent, which is strictly better.
        let cacheKey = "\(config.baseURLString.normalizedBaseURL)|\(config.modelName)"
        if let cached = probedContextLengths[cacheKey], cached != nil { return }

        guard let processed = ContextBudgetPolicy.truncationDeltaToReport(
            appendedTokens: appendedTokens,
            serverPromptTokens: serverPromptTokens,
            previousServerPromptTokens: previous)
        else { return }

        // Deliberately NOT memoized into `probedContextLengths`: the reported count is not the
        // window (measured at about half of it), and writing a wrong window there would make the
        // pre-send `verdict` produce confidently wrong `.exceeded` claims for every later step on
        // this model. One honest banner per step beats a fabricated window.
        executionStates[stepKey]?.didWarnContextOverflow = true
        // The one automatic trigger that does not need a window: the server has SAID it
        // stopped keeping up, which is the fact a budget is a proxy for.
        noteServerTruncationForCompaction(stepID: stepID, taskID: taskID)
        delegate?.setLastErrorMessageForUI(
            ContextBudgetPolicy.truncationMessage(
                modelName: config.modelName,
                serverPromptTokens: processed,
                provider: config.provider))
    }

    // MARK: - Prompt-prefix (KV) cache

    /// Record that a self-contained call ran against `config`'s (server, model) — a judge
    /// verdict, the Supervisor auto-answer, a work-folder context generation.
    ///
    /// These have no prefix of their own to lose, so they are never victims. They are recorded
    /// because they are the only way `serverDroppedCache` can name WHO else was using the model
    /// when a step's cached prefix went missing, which is the difference between an actionable
    /// report and "something happened".
    func noteInterleavingCall(label: String, config: LLMConfig) async {
        _ = await prefixLedger.record(
            baseURL: config.baseURLString,
            model: config.modelName,
            owner: .oneShot(label: label),
            messages: [],
            toolSchemaText: "")
    }

    /// Combines what we know we sent with what the server said it did, applies the exemptions,
    /// and reports a genuine miss.
    ///
    /// Every exemption here is a DELIBERATE reset. They have to be named positively: a missed one
    /// becomes a permanent false positive on a surface that is always on, and a warning nobody
    /// believes is worse than no warning.
    func reportPrefixCacheMissIfAny(
        stepID: String,
        taskID: Int,
        runID: Int?,
        config: LLMConfig,
        observation: PromptPrefixLedger.Observation,
        serverPrefill: ServerPrefillReport?,
        clientResidency: ClientResidencyFacts? = nil
    ) async {
        let stepKey = TaskStepKey(taskID: taskID, stepID: stepID)
        // A missing entry means the step is torn down — never report for it.
        guard let state = executionStates[stepKey] else { return }

        if let nsPerToken = serverPrefill?.nsPerToken {
            await prefixLedger.noteServerPrefill(
                baseURL: config.baseURLString, model: config.modelName,
                nsPerToken: nsPerToken, promptTokens: serverPrefill?.promptTokens ?? 0)
        }
        if let promptTokens = serverPrefill?.promptTokens {
            await prefixLedger.noteServerPromptTokens(
                baseURL: config.baseURLString, model: config.modelName,
                owner: .step(taskID: taskID, stepID: stepID), promptTokens: promptTokens)
        }
        guard shouldReportPrefixCacheMiss(for: state, stepKey: stepKey) else { return }
        guard let diagnosis = Self.prefixCacheMissDiagnosis(
            config: config,
            observation: observation,
            state: state,
            serverPrefill: serverPrefill,
            clientResidency: clientResidency
        ) else { return }
        delegate?.reportPrefixCacheMiss(PrefixCacheMiss(
            owner: .step(taskID: taskID, stepID: stepID),
            runID: runID,
            modelName: config.modelName,
            diagnosis: diagnosis))
    }

    private func shouldReportPrefixCacheMiss(
        for state: StepExecutionState, stepKey: TaskStepKey
    ) -> Bool {
        if state.expectedPrefixResetPending {
            executionStates[stepKey]?.expectedPrefixResetPending = false
            return false
        }
        if state.lastRequestCarriedImages { return false }
        if executionStates[stepKey]?.didWarnContextOverflow ?? true { return false }
        return true
    }

    private static func prefixCacheMissDiagnosis(
        config: LLMConfig,
        observation: PromptPrefixLedger.Observation,
        state: StepExecutionState,
        serverPrefill: ServerPrefillReport?,
        clientResidency: ClientResidencyFacts?
    ) -> PrefixCachePolicy.Diagnosis? {
        var server = PrefixCachePolicy.ServerSignals(report: serverPrefill)
        if config.keepAliveSeconds == 0, !config.provider.managesModelResidency {
            server.modelLoadMs = nil
        }
        var verdict = PrefixCachePolicy.resolve(
            structural: observation.structural,
            server: server,
            previousServerPromptTokens: observation.previousServerPromptTokens,
            locallyReloaded: clientResidency?.appLoadedModelForThisRequest ?? false,
            warmFloorNsPerToken: observation.warmFloorNsPerToken,
            warmFloorPromptTokens: observation.warmFloorPromptTokens,
            floorSampleCount: observation.floorSampleCount,
            suspect: observation.suspect,
            totalPromptTokens: observation.totalPromptTokens,
            appendedTokens: observation.appendedTokens)
        if case .firstRequestForOwner = observation.structural {
            guard state.replaySource == .legacyConversation else { return nil }
            verdict = .missed(PrefixCachePolicy.Diagnosis(
                cause: .degradedReplay,
                commonSegments: 0,
                previousSegments: 0,
                discardedTokens: observation.totalPromptTokens))
        }
        guard var diagnosis = verdict.diagnosis,
              diagnosis.discardedTokens >= PrefixCachePolicy.materialTokenThreshold else {
            return nil
        }
        diagnosis.measuredExtraSeconds = PrefixCachePolicy.measuredExtraSeconds(
            prefillNsPerToken: server.prefillNsPerToken,
            warmFloorNsPerToken: observation.warmFloorNsPerToken,
            promptTokens: server.promptTokens)
        return diagnosis
    }

    /// Refreshes per-server memos and notifies `onServedModelObserved` when a stream resolved or
    /// replaced `config.modelName` mid-step (blank Splash lookup or one-shot `404` retry), whether
    /// that stream succeeded or subsequently threw a non-cancellation error (e.g. `400` overflow
    /// or retryable `503`).
    private func syncMidStepResolvedModel(
        _ resolvedModel: String,
        config: LLMConfig,
        client: any LLMClient
    ) async {
        let reading = await client.servedModel(config: config)
        let observed: ServedModel?
        if case .served(let served) = reading, served.answers(to: resolvedModel) {
            observed = served
        } else {
            observed = ServedModel(names: [resolvedModel], contextLength: nil)
        }
        if let observed {
            noteServedModel(observed, baseURLString: config.baseURLString)
            onServedModelObserved?(observed, config.baseURLString, config.provider)
        }
    }
}
