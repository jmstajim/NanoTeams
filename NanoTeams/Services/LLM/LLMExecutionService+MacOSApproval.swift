import Foundation

// MARK: - In-loop Supervisor approval for one native macOS integration call

nonisolated struct MacOSApprovalRequest: Identifiable, Hashable, Sendable {
    let taskID: Int
    let stepID: String
    /// Identifies this call among the step's holds: canonical tool name + raw arguments JSON.
    let callKey: String
    let integration: MacOSIntegrationKind
    let toolName: String
    let action: String
    let actionKind: MacOSActionKind
    /// Explicit or resolved calendar / reminder list name when known; nil for Contacts or unscoped calls.
    let targetContainer: String?
    /// Formatted display arguments (hidden Unicode escaped by `argumentsDisplay`).
    let argumentsJSON: String
    /// Third-person reason why approval is needed.
    let reason: String
    let createdAt: Date

    var id: String { "\(taskID):\(stepID):\(callKey)" }

    /// Label target for the "Allow in <Name>" button (container name when known, else integration name).
    var grantTargetName: String {
        if let targetContainer {
            let trimmed = targetContainer.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return integration.displayName
    }

    var argumentsDisplay: MCPTextSanitizer.EscapedText {
        let trimmed = argumentsJSON.trimmingCharacters(in: .whitespacesAndNewlines)
        let pretty: String
        if let data = trimmed.data(using: .utf8),
           let jsonObject = try? JSONSerialization.jsonObject(with: data),
           let formatted = try? JSONSerialization.data(
               withJSONObject: jsonObject, options: [.prettyPrinted, .sortedKeys]),
           let text = String(data: formatted, encoding: .utf8) {
            pretty = text
        } else {
            pretty = trimmed
        }
        return MCPTextSanitizer.escapeHidden(pretty, layout: .appLaidOut)
    }

    var hasNoArguments: Bool {
        let trimmed = argumentsJSON.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty || trimmed == "{}"
    }
}

extension LLMExecutionService {

    nonisolated static func macOSCallKey(toolName: String, argumentsJSON: String) -> String {
        toolName + "\u{1}" + argumentsJSON
    }

    func awaitMacOSApproval(
        taskID: Int,
        stepID: String,
        call: StepToolCall,
        integration: MacOSIntegrationKind,
        toolName: String,
        action: String,
        actionKind: MacOSActionKind,
        targetContainer: String?,
        reason: String
    ) async -> MacOSApprovalDecision {
        let key = TaskStepKey(taskID: taskID, stepID: stepID)
        let callKey = Self.macOSCallKey(toolName: toolName, argumentsJSON: call.argumentsJSON)
        let waiter = macOSApprovalWaiters.register(key, holdKey: callKey)
        let createdAt = MonotonicClock.shared.now()

        delegate?.macOSApprovalDidBegin(
            MacOSApprovalRequest(
                taskID: taskID,
                stepID: stepID,
                callKey: callKey,
                integration: integration,
                toolName: toolName,
                action: action,
                actionKind: actionKind,
                targetContainer: targetContainer,
                argumentsJSON: call.argumentsJSON,
                reason: reason,
                createdAt: createdAt
            )
        )

        let decision = await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<MacOSApprovalDecision, Never>) in
                waiter.attach(cont)
            }
        } onCancel: {
            waiter.resolve(.cancelled)
        }

        macOSApprovalWaiters.release(key, holdKey: callKey)
        delegate?.macOSApprovalDidEnd(
            taskID: taskID, stepID: stepID, callKey: callKey, createdAt: createdAt)
        return decision
    }

    func resolveMacOSApproval(
        taskID: Int, stepID: String, callKey: String, decision: MacOSApprovalDecision
    ) {
        macOSApprovalWaiters.resolve(
            TaskStepKey(taskID: taskID, stepID: stepID), holdKey: callKey, with: decision)
    }

    func failPendingMacOSApprovals(stepID: String, taskID: Int) {
        macOSApprovalWaiters.failAll(TaskStepKey(taskID: taskID, stepID: stepID), with: .cancelled)
    }
}
