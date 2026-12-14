import Foundation

/// Supervisor choice on a held native macOS integration approval card.
nonisolated enum MacOSApprovalChoice: Hashable, Sendable {
    case allowOnce
    case allowInContainer
    case deny
}

extension NTMSOrchestrator {

    // MARK: - Gate publication hooks

    // periphery:ignore - protocol conformance (LLMStateDelegate)
    func macOSApprovalDidBegin(_ request: MacOSApprovalRequest) {
        macOSApprovalRequests[TaskStepKey(taskID: request.taskID, stepID: request.stepID)] = request
        notifyQuickCaptureStateChanged()
    }

    // periphery:ignore - protocol conformance (LLMStateDelegate)
    func macOSApprovalDidEnd(taskID: Int, stepID: String, callKey: String, createdAt: Date) {
        let key = TaskStepKey(taskID: taskID, stepID: stepID)
        if let request = macOSApprovalRequests[key],
           request.callKey == callKey, request.createdAt == createdAt {
            macOSApprovalRequests[key] = nil
            notifyQuickCaptureStateChanged()
        }
    }

    // periphery:ignore - protocol conformance (LLMStateDelegate)
    func clearAllMacOSApprovalRequests() {
        guard !macOSApprovalRequests.isEmpty else { return }
        macOSApprovalRequests.removeAll()
        notifyQuickCaptureStateChanged()
    }

    // MARK: - Resolution actions

    func resolveMacOSApproval(
        taskID: Int,
        stepID: String,
        callKey: String,
        choice: MacOSApprovalChoice
    ) {
        let key = TaskStepKey(taskID: taskID, stepID: stepID)
        guard let request = macOSApprovalRequests[key], request.callKey == callKey else { return }

        let decision: MacOSApprovalDecision
        switch choice {
        case .allowOnce:
            decision = .allow
        case .deny:
            decision = .deny
        case .allowInContainer:
            recordMacOSStandingGrant(for: request)
            decision = .allow
        }
        llmExecutionService.resolveMacOSApproval(
            taskID: taskID, stepID: stepID, callKey: callKey, decision: decision)
    }

    private func recordMacOSStandingGrant(for request: MacOSApprovalRequest) {
        var policy = configuration.macOSIntegrationsPolicy
        var rule = policy.rule(for: request.integration)
        if let container = request.targetContainer?.trimmingCharacters(in: .whitespacesAndNewlines),
           !container.isEmpty,
           request.integration.supportsAllowlist {
            rule.recordStandingGrant(actionKind: request.actionKind, containerName: container)
        } else {
            // Unscoped integration (e.g. Contacts) or container-less read (`list_calendars`):
            // promote only the approved action axis to `.allow`.
            rule.setMode(.allow, for: request.actionKind)
        }
        policy.setRule(rule, for: request.integration)
        configuration.macOSIntegrationsPolicy = policy
    }

    /// Live judge-enablement read reflecting `macOSIntegrationsPolicy.judgeEnabled`.
    var isMacOSJudgeEnabled: Bool {
        configuration.macOSIntegrationsPolicy.judgeEnabled
    }

    /// Evaluates a held macOS integration call through `MacOSJudgeService` as a read-only
    /// advisor ("Ask AI") without resolving the held call. Remains available even when the
    /// automatic LLM judge is off (falling back to `.standard` strictness and the global LLM
    /// configuration whenever `policy.isJudgeActive` is `false`, so hidden strictness and the
    /// unreferenced `macOSJudgeLLMOverride` are never applied).
    func requestMacOSJudgeAdvice(
        taskID: Int,
        stepID: String,
        callKey: String? = nil,
        client: (any LLMClient)? = nil
    ) async -> MacOSJudgeService.Decision? {
        let key = TaskStepKey(taskID: taskID, stepID: stepID)
        guard let request = macOSApprovalRequests[key] else { return nil }
        if let callKey, request.callKey != callKey { return nil }
        let policy = configuration.macOSIntegrationsPolicy

        let rule = policy.rule(for: request.integration)
        let allowlistSummary = MacOSPermissionService.allowlistSummary(for: request.integration, rule: rule)
        let stepConfig = configuration.globalLLMConfig
        let useJudgeSettings = policy.isJudgeActive
        let restrictionLevel: MacOSJudgeRestrictionLevel = useJudgeSettings ? policy.judgeRestrictionLevel : .standard
        let override = useJudgeSettings ? configuration.macOSJudgeLLMOverride : nil
        await llmExecutionService.noteInterleavingCall(
            label: "macos advice",
            config: JudgeConfig.forVerdict(stepConfig, override: override)
        )
        let ruling = await MacOSJudgeService.judge(
            call: MacOSJudgeCall(request: request, allowlistSummary: allowlistSummary),
            restrictionLevel: restrictionLevel,
            config: stepConfig,
            override: override,
            client: client ?? llmExecutionService.clientFactory(),
            logger: nil
        )
        return ruling.decision
    }
}
