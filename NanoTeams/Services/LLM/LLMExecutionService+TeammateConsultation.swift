import Foundation

/// Teammate consultation: ask_teammate tool handling, validation, and record-keeping.
extension LLMExecutionService {

    // MARK: - Teammate Consultation

    func handleTeammateConsultation(
        stepID: String,
        consultedRoleID: String,
        question: String,
        context: String?,
        requestingRole: Role,
        task: NTMSTask,
        runIndex: Int,
        stepIndex: Int,
        client: any LLMClient,
        config: LLMConfig,
        networkLogger: NetworkLogger? = nil
    ) async -> CollaborationReply {
        guard let delegate else { return .failed("Unable to consult teammate — delegate not available.") }
        let taskID = task.id
        guard isExecutionLive(stepID: stepID, taskID: taskID) else {
            return .failed("Unable to consult teammate — no task context.")
        }

        let team: Team?
        let consultedRole: Role
        switch prepareConsultationTarget(
            task: task,
            taskID: taskID,
            runIndex: runIndex,
            stepIndex: stepIndex,
            consultedRoleID: consultedRoleID,
            question: question,
            requestingRole: requestingRole,
            delegate: delegate
        ) {
        case .ready(let preparedTeam, let preparedRole):
            team = preparedTeam
            consultedRole = preparedRole
        case .reply(let earlyReply):
            return earlyReply
        }

        var consultation = TeammateConsultationService.createConsultation(
            requestingRole: requestingRole,
            consultedRole: consultedRole,
            question: question,
            context: context
        )
        let consultedConfig = resolveConsultedConfig(
            consultedRoleID: consultedRoleID, team: team, globalConfig: config
        )

        // Re-read the fresh task so accumulated consultation history is preserved across iterations.
        let chatTask = delegate.loadedTask(taskID) ?? task
        let chatRunIndex = runIndex < chatTask.runs.count ? runIndex : chatTask.runs.count - 1
        var chat = getOrCreateConsultationChat(
            roleID: consultedRoleID, task: chatTask, runIndex: chatRunIndex, team: team
        )
        let questionMessage = makeConsultationQuestionMessage(
            requestingRole: requestingRole, team: team, question: question, context: context
        )
        chat.messages.append(LLMMessage(role: .user, content: questionMessage))

        let startTime = Date()
        let chainID = "consultation:\(taskID):\(task.runs[runIndex].id):\(consultedRoleID)"
        do {
            let output = try await streamConsultationWithRetry(
                consultedConfig: consultedConfig,
                chatMessages: chat.messagesToSend(),
                chainID: chainID,
                client: client,
                networkLogger: networkLogger
            )
            return await finishConsultationCall(
                output: output,
                startTime: startTime,
                stepID: stepID,
                taskID: taskID,
                runIndex: runIndex,
                consultedRoleID: consultedRoleID,
                consultedRole: consultedRole,
                chat: &chat,
                consultation: &consultation
            )
        } catch {
            return await handleConsultationFailure(
                error: error,
                consultedRole: consultedRole,
                stepID: stepID,
                taskID: taskID,
                consultation: &consultation
            )
        }
    }

    private enum ConsultationPreparation {
        case ready(team: Team?, consultedRole: Role)
        case reply(CollaborationReply)
    }

    private enum ConsultedRoleResolution {
        case resolved(Role)
        case failed(String)
    }

    private struct ConsultationStreamOutput {
        let content: String
        let thinking: String
        let ending: ModelReplyEnding
    }

    private func prepareConsultationTarget(
        task: NTMSTask,
        taskID: Int,
        runIndex: Int,
        stepIndex: Int,
        consultedRoleID: String,
        question: String,
        requestingRole: Role,
        delegate: any LLMStateDelegate
    ) -> ConsultationPreparation {
        let team = resolveTeam(task: task)
        let teamSettings = team?.settings ?? .default
        if let team, !team.hasTeammatePartner {
            return .reply(.failed("This team has no teammate to consult. Continue on your own."))
        }

        let consultedRole: Role
        switch resolveConsultedRole(
            consultedRoleID: consultedRoleID,
            requestingRole: requestingRole,
            team: team,
            teamSettings: teamSettings
        ) {
        case .resolved(let role):
            consultedRole = role
        case .failed(let message):
            return .reply(.failed(message))
        }

        if let validationError = consultationValidationError(
            consultedRole: consultedRole,
            consultedRoleID: consultedRoleID,
            requestingRoleID: requestingRole.baseID,
            team: team,
            teamSettings: teamSettings
        ) {
            return .reply(.failed(validationError))
        }

        let step = freshConsultationStep(
            task: task, taskID: taskID, runIndex: runIndex, stepIndex: stepIndex, delegate: delegate
        )
        if let earlyReply = consultationLimitOrDuplicateReply(
            step: step, consultedRole: consultedRole, question: question, teamSettings: teamSettings
        ) {
            return .reply(earlyReply)
        }

        return .ready(team: team, consultedRole: consultedRole)
    }

    private func resolveConsultedRole(
        consultedRoleID: String,
        requestingRole: Role,
        team: Team?,
        teamSettings: TeamSettings
    ) -> ConsultedRoleResolution {
        if let builtIn = Role.builtInRole(for: consultedRoleID) {
            return .resolved(builtIn)
        }
        if let teamRole = team?.findRole(byIdentifier: consultedRoleID) {
            return .resolved(Role.fromDefinition(teamRole))
        }
        let available = MeetingParticipantResolver.availableTeammatesList(
            team: team, teamSettings: teamSettings, excludeRoleID: requestingRole.baseID
        )
        return .failed("Unknown teammate role: \(consultedRoleID). Available teammates: \(available)")
    }

    private func freshConsultationStep(
        task: NTMSTask,
        taskID: Int,
        runIndex: Int,
        stepIndex: Int,
        delegate: any LLMStateDelegate
    ) -> StepExecution {
        if let freshTask = delegate.loadedTask(taskID),
           runIndex < freshTask.runs.count,
           stepIndex < freshTask.runs[runIndex].steps.count {
            return freshTask.runs[runIndex].steps[stepIndex]
        }
        return task.runs[runIndex].steps[stepIndex]
    }

    private func consultationLimitOrDuplicateReply(
        step: StepExecution,
        consultedRole: Role,
        question: String,
        teamSettings: TeamSettings
    ) -> CollaborationReply? {
        if TeammateConsultationService.hasReachedLimit(
            consultations: step.consultations,
            limits: teamSettings.limits
        ) {
            return .failed("Consultation limit reached. Cannot ask more questions in this step.")
        }
        if TeammateConsultationService.wouldExceedSameTeammateLimit(
            consultations: step.consultations,
            targetTeammate: consultedRole,
            limits: teamSettings.limits
        ) {
            return .failed("You've already asked \(consultedRole.displayName) multiple times. Consider asking a different teammate or making a decision based on available information.")
        }
        if TeammateConsultationService.isDuplicateQuestion(
            consultations: step.consultations,
            targetTeammate: consultedRole,
            question: question
        ), let previousAnswer = previousConsultationAnswer(
            consultations: step.consultations, consultedRole: consultedRole, question: question
        ) {
            return .ok("(Previously answered) \(previousAnswer)")
        }
        return nil
    }

    private func previousConsultationAnswer(
        consultations: [TeammateConsultation],
        consultedRole: Role,
        question: String
    ) -> String? {
        let normalizedQuestion = question.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        return consultations.first(where: {
            $0.consultedRole == consultedRole
                && $0.question.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) == normalizedQuestion
        })?.response
    }

    private func resolveConsultedConfig(
        consultedRoleID: String,
        team: Team?,
        globalConfig: LLMConfig
    ) -> LLMConfig {
        let resolvedConsultedID = team?.findRole(byIdentifier: consultedRoleID)?.id ?? consultedRoleID
        let consultedOverride = team?.roles.first(where: { $0.id == resolvedConsultedID })?.llmOverride
        return Self.buildEffectiveConfig(globalConfig: globalConfig, roleOverride: consultedOverride)
    }

    private func makeConsultationQuestionMessage(
        requestingRole: Role,
        team: Team?,
        question: String,
        context: String?
    ) -> String {
        let requestingRoleName = team?.findRole(byIdentifier: requestingRole.baseID)?.name
            ?? requestingRole.displayName
        var questionMessage = "\(requestingRoleName) asks: \(question)"
        if let extraContext = context, !extraContext.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            questionMessage += "\nContext: \(extraContext)"
        }
        return questionMessage
    }

    private func streamConsultationWithRetry(
        consultedConfig: LLMConfig,
        chatMessages: [ChatMessage],
        chainID: String,
        client: any LLMClient,
        networkLogger: NetworkLogger?
    ) async throws -> ConsultationStreamOutput {
        let maxConsultationRetries = 2
        let consultationRetryDelay = min(retryDelaySeconds, 2)
        var recordedPrefix = false
        var attempt = 0
        while true {
            do {
                let output = try await runSingleConsultationStream(
                    consultedConfig: consultedConfig,
                    chatMessages: chatMessages,
                    chainID: chainID,
                    recordedPrefix: &recordedPrefix,
                    client: client,
                    networkLogger: networkLogger
                )
                return output
            } catch {
                guard shouldRetryConsultation(
                    error: error, attempt: attempt, maxRetries: maxConsultationRetries
                ) else {
                    throw error
                }
                attempt += 1
                let delay = LLMRetryPolicy.delaySeconds(
                    after: error, attempt: attempt, default: consultationRetryDelay
                )
                if delay > 0 {
                    try await Task.sleep(for: .seconds(delay))
                }
            }
        }
    }

    private func runSingleConsultationStream(
        consultedConfig: LLMConfig,
        chatMessages: [ChatMessage],
        chainID: String,
        recordedPrefix: inout Bool,
        client: any LLMClient,
        networkLogger: NetworkLogger?
    ) async throws -> ConsultationStreamOutput {
        let resolvedConfig = try await resolvingServedModel(consultedConfig, client: client)
        if !recordedPrefix {
            _ = await prefixLedger.record(
                baseURL: resolvedConfig.baseURLString,
                model: resolvedConfig.modelName,
                owner: .chain(id: chainID),
                messages: chatMessages,
                toolSchemaText: "")
            recordedPrefix = true
        }
        var fullResponse = ""
        var fullThinking = ""
        var ending = ModelReplyEnding()
        let stream = client.streamChat(
            config: resolvedConfig,
            messages: chatMessages,
            tools: [],
            logger: networkLogger,
            stepID: nil
        )
        for try await event in stream {
            fullResponse += event.contentDelta
            fullThinking += event.thinkingDelta
            guard ending.note(event) else { break }
        }
        return ConsultationStreamOutput(content: fullResponse, thinking: fullThinking, ending: ending)
    }

    private func shouldRetryConsultation(error: Error, attempt: Int, maxRetries: Int) -> Bool {
        attempt < maxRetries
            && !Task.isCancelled
            && !CancellationClassifier.isCancellation(error)
            && LLMRetryPolicy.isRetryable(error)
    }

    private func finishConsultationCall(
        output: ConsultationStreamOutput,
        startTime: Date,
        stepID: String,
        taskID: Int,
        runIndex: Int,
        consultedRoleID: String,
        consultedRole: Role,
        chat: inout RoleConsultationChat,
        consultation: inout TeammateConsultation
    ) async -> CollaborationReply {
        // Prefer visible content; fall back to reasoning when a reasoning model leaves content empty.
        let answer = ModelReplyChannels.answer(
            content: output.content,
            reasoning: output.thinking,
            ending: output.ending,
            prepare: {
                ModelTokenCleaner.clean(
                    $0.trimmingCharacters(in: .whitespacesAndNewlines))
            })
        let responseTimeMs = Int(Date().timeIntervalSince(startTime) * 1000)
        guard !answer.isEmpty else {
            let message = "(\(consultedRole.displayName) returned an empty response.)"
            consultation.fail(with: message)
            await recordConsultation(stepID: stepID, taskID: taskID, consultation: consultation)
            return .failed(message)
        }
        chat.messages.append(LLMMessage(role: .assistant, content: answer))
        chat.updatedAt = MonotonicClock.shared.now()
        await saveConsultationChat(
            stepID: stepID, taskID: taskID, runIndex: runIndex, roleID: consultedRoleID, chat: chat
        )
        consultation.complete(with: answer, responseTimeMs: responseTimeMs)
        await recordConsultation(stepID: stepID, taskID: taskID, consultation: consultation)
        return .ok(answer)
    }

    private func handleConsultationFailure(
        error: Error,
        consultedRole: Role,
        stepID: String,
        taskID: Int,
        consultation: inout TeammateConsultation
    ) async -> CollaborationReply {
        // Pause/cancellation leaves the durable consultation record untouched.
        if CancellationClassifier.isCancellation(error) {
            return .failed("Consultation cancelled.")
        }
        // `.failed` feeds the wire as the teammate's answer — classified, never localized (R1.8.2).
        let message = "Unable to get response from \(consultedRole.displayName): \(ToolErrorHandler.classify(error).message)"
        consultation.fail(with: message)
        await recordConsultation(stepID: stepID, taskID: taskID, consultation: consultation)
        return .failed(message)
    }

    // MARK: - Consultation Record

    func recordConsultation(stepID: String, taskID: Int, consultation: TeammateConsultation) async {
        guard let delegate, isExecutionLive(stepID: stepID, taskID: taskID) else { return }

        await delegate.mutateTask(taskID: taskID) { task in
            guard let runIndex = task.runs.indices.last else { return }
            guard let stepIndex = task.runs[runIndex].steps.firstIndex(where: { $0.id == stepID })
            else { return }

            task.runs[runIndex].steps[stepIndex].consultations.append(consultation)
            task.runs[runIndex].steps[stepIndex].updatedAt = MonotonicClock.shared.now()
        }
    }

    // MARK: - Validation Helpers

    func consultationValidationError(
        consultedRole: Role,
        consultedRoleID: String,
        requestingRoleID: String,
        team: Team?,
        teamSettings: TeamSettings
    ) -> String? {
        if consultedRoleID == requestingRoleID {
            return "You cannot ask yourself. Available teammates: \(MeetingParticipantResolver.availableTeammatesList(team: team, teamSettings: teamSettings, excludeRoleID: requestingRoleID))"
        }

        // Use findRole to resolve by id, systemRoleID, or name
        if let team, team.findRole(byIdentifier: consultedRoleID) == nil {
            return "\(consultedRole.displayName) is not a member of this team. Available teammates: \(MeetingParticipantResolver.availableTeammatesList(team: team, teamSettings: teamSettings, excludeRoleID: requestingRoleID))"
        }

        // The Supervisor is the human, never a teammate (`MeetingParticipantResolver`).
        // `ask_supervisor` is named only when the team's mode still offers it.
        if consultedRole == .supervisor || team?.findRole(byIdentifier: consultedRoleID)?.isSupervisor == true {
            let route = teamSettings.supervisorMode != .off
                ? "; questions for the Supervisor go through \(ToolNames.askSupervisor)" : ""
            return "The Supervisor is not a teammate\(route). Available teammates: \(MeetingParticipantResolver.availableTeammatesList(team: team, teamSettings: teamSettings, excludeRoleID: requestingRoleID))"
        }

        let resolvedID = team?.findRole(byIdentifier: consultedRoleID)?.id ?? consultedRoleID
        if !teamSettings.invitableRoles.isEmpty && !teamSettings.invitableRoles.contains(resolvedID) {
            return "\(consultedRole.displayName) is not available for consultation. Available teammates: \(MeetingParticipantResolver.availableTeammatesList(team: team, teamSettings: teamSettings, excludeRoleID: requestingRoleID))"
        }

        return nil
    }

}

// MARK: - Test Helpers

#if DEBUG
extension LLMExecutionService {
    func _testConsultationValidationError(
        consultedRoleID: String,
        requestingRoleID: String,
        team: Team?,
        teamSettings: TeamSettings
    ) -> String? {
        guard let consultedRole = Role.builtInRole(for: consultedRoleID) else {
            return "Unknown teammate role: \(consultedRoleID)"
        }
        return consultationValidationError(
            consultedRole: consultedRole,
            consultedRoleID: consultedRoleID,
            requestingRoleID: requestingRoleID,
            team: team,
            teamSettings: teamSettings
        )
    }

}
#endif
