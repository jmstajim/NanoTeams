import Foundation

// MARK: - Native macOS integration approval decision

nonisolated enum MacOSApprovalDecision: Hashable, Sendable {
    case allow
    case deny
    case cancelled
}

// MARK: - The gate

extension LLMExecutionService {

    /// Pre-pass over a turn's resolved tool calls that gates `macos_calendar`, `macos_reminders`,
    /// and `macos_contacts` calls against the live `MacOSIntegrationPolicy` before execution.
    ///
    /// Disjoint indices from bash, computer-use, and MCP gates, so merging is collision-free.
    /// Every string literal here is third-person model-facing English (no second-person pronouns).
    func gateMacOSCalls(
        resolvedToolCalls: [StepToolCall],
        allowedToolNames: Set<String>,
        stepID: String,
        taskID: Int,
        supervisorMode: SupervisorMode,
        task: NTMSTask,
        step: StepExecution?,
        client: any LLMClient = LLMClientRouter(),
        config: LLMConfig = LLMConfig(),
        networkLogger: NetworkLogger? = nil
    ) async -> [Int: ToolExecutionResult] {
        guard resolvedToolCalls.contains(where: {
            ToolNames.macOSIntegrationTools.contains(ToolRegistry.resolveToolName($0.name))
        }) else { return [:] }

        let humanPresent = approvalHumanPresent(task: task, step: step, supervisorMode: supervisorMode)
        let isAutovisor = isAutovisorStep(stepID: stepID, taskID: taskID)
        var synthetic: [Int: ToolExecutionResult] = [:]
        for (index, call) in resolvedToolCalls.enumerated() {
            if let refusal = await evaluateMacOSCall(
                call, allowedToolNames: allowedToolNames, isAutovisor: isAutovisor,
                humanPresent: humanPresent, stepID: stepID, taskID: taskID,
                client: client, config: config, networkLogger: networkLogger)
            {
                synthetic[index] = refusal
            }
        }
        return synthetic
    }

    private func evaluateMacOSCall(
        _ call: StepToolCall,
        allowedToolNames: Set<String>,
        isAutovisor: Bool,
        humanPresent: Bool,
        stepID: String,
        taskID: Int,
        client: any LLMClient,
        config: LLMConfig,
        networkLogger: NetworkLogger?
    ) async -> ToolExecutionResult? {
        let name = ToolRegistry.resolveToolName(call.name)
        guard ToolNames.macOSIntegrationTools.contains(name), allowedToolNames.contains(name) else {
            return nil
        }
        guard isAutovisor else {
            return makeMacOSDeniedResult(call: call, reason: Self.macOSNonAutovisorMessage)
        }
        guard let dispatched = ToolCallArguments.prepare(
            rawJSON: call.argumentsJSON, emittedName: call.name).dispatched,
              let rawAction = dispatched.args["action"] as? String
        else { return nil }
        let action = rawAction.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let classified = MacOSPermissionService.classify(
            toolName: dispatched.toolName, action: action)
        else { return nil }

        let policy = delegate?.macOSIntegrationsPolicy ?? .default
        let adapters = delegate?.macOSAdapters ?? .inert
        let rule = policy.rule(for: classified.integration)
        let resolvedTargets = await resolveMacOSTargetContainers(
            integration: classified.integration, action: action,
            args: dispatched.args, rule: rule, adapters: adapters)
        let primaryContainer = resolvedTargets.hasUnresolvedSourceContainer
            ? nil
            : rule.firstUngrantedContainer(
                in: resolvedTargets.containers, actionKind: classified.actionKind)
        let decision = MacOSPermissionService.evaluate(
            integration: classified.integration, action: action,
            targetContainers: resolvedTargets.containers, policy: policy,
            allowStandingGrants: !resolvedTargets.hasUnresolvedSourceContainer)
        return await dispatchMacOSDecision(
            decision, call: call, name: name, action: action, classified: classified,
            primaryContainer: primaryContainer, policy: policy, rule: rule,
            humanPresent: humanPresent, stepID: stepID, taskID: taskID,
            client: client, config: config, networkLogger: networkLogger)
    }

    private func dispatchMacOSDecision(
        _ decision: MacOSPermissionDecision,
        call: StepToolCall,
        name: String,
        action: String,
        classified: (integration: MacOSIntegrationKind, actionKind: MacOSActionKind),
        primaryContainer: String?,
        policy: MacOSIntegrationPolicy,
        rule: MacOSIntegrationRule,
        humanPresent: Bool,
        stepID: String,
        taskID: Int,
        client: any LLMClient,
        config: LLMConfig,
        networkLogger: NetworkLogger?
    ) async -> ToolExecutionResult? {
        switch decision {
        case .allow:
            return nil
        case .deny(let reason):
            return makeMacOSDeniedResult(call: call, reason: reason)
        case .autoJudge:
            return await resolveMacOSAutoJudge(
                call: call, name: name, action: action, classified: classified,
                primaryContainer: primaryContainer, policy: policy, rule: rule,
                client: client, config: config, networkLogger: networkLogger)
        case .ask(let reason):
            return await resolveMacOSAsk(
                call: call, name: name, action: action, classified: classified,
                primaryContainer: primaryContainer, reason: reason,
                humanPresent: humanPresent, stepID: stepID, taskID: taskID)
        }
    }

    private func resolveMacOSAutoJudge(
        call: StepToolCall,
        name: String,
        action: String,
        classified: (integration: MacOSIntegrationKind, actionKind: MacOSActionKind),
        primaryContainer: String?,
        policy: MacOSIntegrationPolicy,
        rule: MacOSIntegrationRule,
        client: any LLMClient,
        config: LLMConfig,
        networkLogger: NetworkLogger?
    ) async -> ToolExecutionResult? {
        let judgeCall = MacOSJudgeCall(
            integration: classified.integration, toolName: name, action: action,
            actionKind: classified.actionKind, targetContainer: primaryContainer,
            allowlistSummary: MacOSPermissionService.allowlistSummary(
                for: classified.integration, rule: rule),
            argumentsJSON: call.argumentsJSON)
        let override = policy.judgeOverride
        return await runFencedAutoJudge(
            call: call,
            label: "macos judge",
            config: config,
            override: override,
            makeDeniedResult: makeMacOSDeniedResult,
            makeUnavailableResult: makeMacOSJudgeUnavailableResult,
            deniedEnvelopeMessage: MacOSJudgeService.deniedEnvelopeMessage
        ) {
            await MacOSJudgeService.judge(
                call: judgeCall, restrictionLevel: policy.judgeRestrictionLevel,
                config: config, override: override, client: client, logger: networkLogger)
        }
    }

    private func resolveMacOSAsk(
        call: StepToolCall,
        name: String,
        action: String,
        classified: (integration: MacOSIntegrationKind, actionKind: MacOSActionKind),
        primaryContainer: String?,
        reason: String,
        humanPresent: Bool,
        stepID: String,
        taskID: Int
    ) async -> ToolExecutionResult? {
        guard humanPresent else {
            return makeApprovalUnavailableResult(
                call: call, reason: Self.macOSNoApproverMessage(reason: reason))
        }
        let held = await awaitMacOSApproval(
            taskID: taskID, stepID: stepID, call: call,
            integration: classified.integration, toolName: name, action: action,
            actionKind: classified.actionKind, targetContainer: primaryContainer, reason: reason)
        switch held {
        case .allow:
            return nil
        case .deny:
            return makeMacOSDeniedResult(call: call, reason: "The Supervisor declined this call.")
        case .cancelled:
            return makeCancelledResult(for: call)
        }
    }

    private struct ResolvedMacOSTargets {
        let containers: [String]
        let hasUnresolvedSourceContainer: Bool
    }

    private func resolveMacOSTargetContainers(
        integration: MacOSIntegrationKind,
        action: String,
        args: [String: Any],
        rule: MacOSIntegrationRule,
        adapters: MacOSSystemAdapters
    ) async -> ResolvedMacOSTargets {
        switch integration {
        case .calendar:
            return await resolveCalendarTargets(action: action, args: args, rule: rule, adapters: adapters)
        case .reminders:
            return await resolveReminderTargets(action: action, args: args, rule: rule, adapters: adapters)
        case .contacts:
            return ResolvedMacOSTargets(containers: [], hasUnresolvedSourceContainer: false)
        }
    }

    private func resolveCalendarTargets(
        action: String,
        args: [String: Any],
        rule: MacOSIntegrationRule,
        adapters: MacOSSystemAdapters
    ) async -> ResolvedMacOSTargets {
        var names: [String] = []
        var seen: Set<String> = []
        let lookupActions: Set<String> = ["update_event", "delete_event"]
        let hasUnresolved = await appendExistingContainerIfNeeded(
            action: action, lookupActions: lookupActions, args: args,
            isUsable: adapters.calendar.authorizationStatus().isUsableForRead,
            names: &names, seen: &seen
        ) { id in
            (try? await adapters.calendar.event(id: id))?.calendarName
        }
        appendUniqueTrimmed(optionalString(args, "calendar_name"), into: &names, seen: &seen)
        if names.isEmpty, action == "create_event",
           adapters.calendar.authorizationStatus().isUsableForWrite {
            appendUniqueTrimmed(await adapters.calendar.defaultCalendarName(), into: &names, seen: &seen)
        }
        appendSelectedAllowlistIfEmpty(
            action: action, readActions: ["list_events", "search_events"],
            rule: rule, into: &names, seen: &seen)
        return ResolvedMacOSTargets(containers: names, hasUnresolvedSourceContainer: hasUnresolved)
    }

    private func resolveReminderTargets(
        action: String,
        args: [String: Any],
        rule: MacOSIntegrationRule,
        adapters: MacOSSystemAdapters
    ) async -> ResolvedMacOSTargets {
        var names: [String] = []
        var seen: Set<String> = []
        let lookupActions: Set<String> = ["complete_reminder", "update_reminder", "delete_reminder"]
        let hasUnresolved = await appendExistingContainerIfNeeded(
            action: action, lookupActions: lookupActions, args: args,
            isUsable: adapters.reminders.authorizationStatus().isUsableForRead,
            names: &names, seen: &seen
        ) { id in
            (try? await adapters.reminders.reminder(id: id))?.listName
        }
        appendUniqueTrimmed(optionalString(args, "list_name"), into: &names, seen: &seen)
        if names.isEmpty, action == "create_reminder",
           adapters.reminders.authorizationStatus().isUsableForRead {
            appendUniqueTrimmed(await adapters.reminders.defaultListName(), into: &names, seen: &seen)
        }
        appendSelectedAllowlistIfEmpty(
            action: action, readActions: ["list_reminders", "search_reminders"],
            rule: rule, into: &names, seen: &seen)
        return ResolvedMacOSTargets(containers: names, hasUnresolvedSourceContainer: hasUnresolved)
    }

    private func appendExistingContainerIfNeeded(
        action: String,
        lookupActions: Set<String>,
        args: [String: Any],
        isUsable: Bool,
        names: inout [String],
        seen: inout Set<String>,
        fetchName: (String) async -> String?
    ) async -> Bool {
        guard lookupActions.contains(action) else { return false }
        guard let id = optionalString(args, "id")?.trimmingCharacters(in: .whitespacesAndNewlines),
              !id.isEmpty, isUsable, let containerName = await fetchName(id)
        else { return true }
        let before = names.count
        appendUniqueTrimmed(containerName, into: &names, seen: &seen)
        return names.count == before
    }

    private func appendSelectedAllowlistIfEmpty(
        action: String,
        readActions: Set<String>,
        rule: MacOSIntegrationRule,
        into names: inout [String],
        seen: inout Set<String>
    ) {
        guard names.isEmpty, readActions.contains(action), rule.allowlistScope == .selectedOnly else { return }
        for allowed in rule.allowedNames {
            appendUniqueTrimmed(allowed, into: &names, seen: &seen)
        }
    }

    private func appendUniqueTrimmed(_ value: String?, into names: inout [String], seen: inout Set<String>) {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return }
        if seen.insert(trimmed.lowercased()).inserted {
            names.append(trimmed)
        }
    }

    // MARK: - Synthetic result builders

    nonisolated static let macOSNonAutovisorMessage =
        "Native macOS integrations are available only to Autovisor."

    nonisolated static func macOSNoApproverMessage(reason: String) -> String {
        noApproverMessage(
            approval: "Supervisor approval",
            unavailability: "no Supervisor is present in this background pass",
            scope: "this pass",
            reason: reason)
    }

    func makeMacOSDeniedResult(call: StepToolCall, reason: String) -> ToolExecutionResult {
        makeErrorResult(call: call, code: .macOSDenied, message: reason)
    }

    func makeMacOSJudgeUnavailableResult(call: StepToolCall, reason: String) -> ToolExecutionResult {
        makeErrorResult(call: call, code: .macOSJudgeUnavailable, message: reason)
    }
}
