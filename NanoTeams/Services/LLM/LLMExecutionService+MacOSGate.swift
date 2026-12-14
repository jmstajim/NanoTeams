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

        for (idx, call) in resolvedToolCalls.enumerated() {
            let name = ToolRegistry.resolveToolName(call.name)
            guard ToolNames.macOSIntegrationTools.contains(name) else { continue }
            guard allowedToolNames.contains(name) else { continue }

            guard isAutovisor else {
                synthetic[idx] = makeMacOSDeniedResult(
                    call: call,
                    reason: Self.macOSNonAutovisorMessage
                )
                continue
            }

            // Preflight: parse through the SAME `ToolCallArguments.prepare` pipeline that
            // `ToolRuntime.executeOne` dispatches through (mirroring `gateComputerUseCalls`),
            // so whitespace-padded keys, raw control characters, reentrant envelopes, and case
            // variants are judged on the exact arguments the handler will receive. Malformed
            // JSON or unknown/missing actions reach `ToolRuntime`'s `INVALID_ARGS` refusal
            // instead of raising an approval card for a broken call.
            guard let dispatched = ToolCallArguments.prepare(
                rawJSON: call.argumentsJSON, emittedName: call.name).dispatched
            else { continue }
            guard let rawAction = dispatched.args["action"] as? String else { continue }
            let action = rawAction.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard let classified = MacOSPermissionService.classify(
                toolName: dispatched.toolName, action: action)
            else { continue }

            // Re-read live policy per call so a standing grant or settings flip applied during
            // an earlier held card governs the next call immediately.
            let policy = delegate?.macOSIntegrationsPolicy ?? .default
            let adapters = delegate?.macOSAdapters ?? .inert
            let rule = policy.rule(for: classified.integration)
            let resolvedTargets = await resolveMacOSTargetContainers(
                integration: classified.integration,
                action: action,
                args: dispatched.args,
                rule: rule,
                adapters: adapters
            )
            // On cross-container moves (e.g. already-granted source -> ungranted destination),
            // aim the card's "Allow in <Name>" button at the first ungranted container instead
            // of issuing a no-op duplicate grant for the source. When an existing item's source
            // container could not be resolved (e.g. TCC `.notDetermined`), omit the container
            // grant target and disable standing-grant bypass so an ungranted source cannot slip
            // through on an explicit destination grant.
            let primaryContainer = resolvedTargets.hasUnresolvedSourceContainer
                ? nil
                : rule.firstUngrantedContainer(
                    in: resolvedTargets.containers, actionKind: classified.actionKind)

            switch MacOSPermissionService.evaluate(
                integration: classified.integration,
                action: action,
                targetContainers: resolvedTargets.containers,
                policy: policy,
                allowStandingGrants: !resolvedTargets.hasUnresolvedSourceContainer
            ) {
            case .allow:
                continue

            case .deny(let reason):
                synthetic[idx] = makeMacOSDeniedResult(call: call, reason: reason)

            case .autoJudge:
                let judgeCall = MacOSJudgeCall(
                    integration: classified.integration,
                    toolName: name,
                    action: action,
                    actionKind: classified.actionKind,
                    targetContainer: primaryContainer,
                    allowlistSummary: MacOSPermissionService.allowlistSummary(
                        for: classified.integration, rule: rule),
                    argumentsJSON: call.argumentsJSON
                )
                let override = policy.judgeOverride
                let ruling = await askApprovalJudge(
                    label: "macos judge",
                    config: JudgeConfig.forVerdict(config, override: override)
                ) {
                    await MacOSJudgeService.judge(
                        call: judgeCall,
                        restrictionLevel: policy.judgeRestrictionLevel,
                        config: config,
                        override: override,
                        client: client,
                        logger: networkLogger
                    )
                }
                switch ruling {
                case .cancelled:
                    synthetic[idx] = makeCancelledResult(for: call)
                case .decided(let verdict) where verdict.allowed:
                    continue
                case .decided(let verdict) where JudgeFailClosedReason.isFailClosed(verdict.reason):
                    synthetic[idx] = makeMacOSJudgeUnavailableResult(call: call, reason: verdict.reason)
                case .decided(let verdict):
                    synthetic[idx] = makeMacOSDeniedResult(
                        call: call,
                        reason: MacOSJudgeService.deniedEnvelopeMessage(reason: verdict.reason)
                    )
                }

            case .ask(let reason):
                guard humanPresent else {
                    synthetic[idx] = makeApprovalUnavailableResult(
                        call: call,
                        reason: Self.macOSNoApproverMessage(reason: reason)
                    )
                    continue
                }
                let held = await awaitMacOSApproval(
                    taskID: taskID,
                    stepID: stepID,
                    call: call,
                    integration: classified.integration,
                    toolName: name,
                    action: action,
                    actionKind: classified.actionKind,
                    targetContainer: primaryContainer,
                    reason: reason
                )
                switch held {
                case .allow:
                    continue
                case .deny:
                    synthetic[idx] = makeMacOSDeniedResult(
                        call: call,
                        reason: "The Supervisor declined this call."
                    )
                case .cancelled:
                    synthetic[idx] = makeCancelledResult(for: call)
                }
            }
        }

        return synthetic
    }

    private struct ResolvedMacOSTargets {
        let containers: [String]
        let hasUnresolvedSourceContainer: Bool
    }

    /// Resolves container names touched by a call WITHOUT triggering an OS TCC prompt
    /// before the Supervisor sees the approval card.
    private func resolveMacOSTargetContainers(
        integration: MacOSIntegrationKind,
        action: String,
        args: [String: Any],
        rule: MacOSIntegrationRule,
        adapters: MacOSSystemAdapters
    ) async -> ResolvedMacOSTargets {
        var names: [String] = []
        var seenLowercased: Set<String> = []
        var hasUnresolvedSourceContainer = false
        func appendIfPresent(_ value: String?) {
            guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !trimmed.isEmpty else { return }
            if seenLowercased.insert(trimmed.lowercased()).inserted {
                names.append(trimmed)
            }
        }

        switch integration {
        case .calendar:
            let explicit = optionalString(args, "calendar_name")
            if action == "update_event" || action == "delete_event" {
                var resolvedSource = false
                if let id = optionalString(args, "id")?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !id.isEmpty,
                   adapters.calendar.authorizationStatus().isUsableForRead,
                   let existing = try? await adapters.calendar.event(id: id) {
                    let before = names.count
                    appendIfPresent(existing.calendarName)
                    resolvedSource = names.count > before
                }
                hasUnresolvedSourceContainer = !resolvedSource
            }
            appendIfPresent(explicit)
            if names.isEmpty, action == "create_event",
               adapters.calendar.authorizationStatus().isUsableForWrite {
                appendIfPresent(await adapters.calendar.defaultCalendarName())
            }
            if names.isEmpty,
               action == "list_events" || action == "search_events",
               rule.allowlistScope == .selectedOnly {
                for allowed in rule.allowedNames { appendIfPresent(allowed) }
            }

        case .reminders:
            let explicit = optionalString(args, "list_name")
            if action == "complete_reminder" || action == "update_reminder" || action == "delete_reminder" {
                var resolvedSource = false
                if let id = optionalString(args, "id")?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !id.isEmpty,
                   adapters.reminders.authorizationStatus().isUsableForRead,
                   let existing = try? await adapters.reminders.reminder(id: id) {
                    let before = names.count
                    appendIfPresent(existing.listName)
                    resolvedSource = names.count > before
                }
                hasUnresolvedSourceContainer = !resolvedSource
            }
            appendIfPresent(explicit)
            if names.isEmpty, action == "create_reminder",
               adapters.reminders.authorizationStatus().isUsableForRead {
                appendIfPresent(await adapters.reminders.defaultListName())
            }
            if names.isEmpty,
               action == "list_reminders" || action == "search_reminders",
               rule.allowlistScope == .selectedOnly {
                for allowed in rule.allowedNames { appendIfPresent(allowed) }
            }

        case .contacts:
            break
        }
        return ResolvedMacOSTargets(
            containers: names,
            hasUnresolvedSourceContainer: hasUnresolvedSourceContainer
        )
    }

    // MARK: - Synthetic result builders

    nonisolated static let macOSNonAutovisorMessage =
        "Native macOS integrations are available only to Autovisor."

    nonisolated static func macOSNoApproverMessage(reason: String) -> String {
        "This call needs Supervisor approval (\(reason)), and no Supervisor is present in this background pass. "
            + "Nothing inside this pass can approve it — take a different step."
    }

    func makeMacOSDeniedResult(call: StepToolCall, reason: String) -> ToolExecutionResult {
        ToolExecutionResult.synthetic(
            for: call,
            outputJSON: makeErrorEnvelope(code: .macOSDenied, message: reason),
            isError: true
        )
    }

    func makeMacOSJudgeUnavailableResult(call: StepToolCall, reason: String) -> ToolExecutionResult {
        ToolExecutionResult.synthetic(
            for: call,
            outputJSON: makeErrorEnvelope(code: .macOSJudgeUnavailable, message: reason),
            isError: true
        )
    }
}
