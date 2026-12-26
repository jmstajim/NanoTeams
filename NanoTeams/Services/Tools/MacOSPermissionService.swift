import Foundation

/// Outcome of evaluating a single native macOS integration tool call against `MacOSIntegrationPolicy`.
/// Precedence: `deny > ask / autoJudge > allow`.
/// Every string here is third-person model-facing English (no second-person pronouns).
nonisolated enum MacOSPermissionDecision: Hashable, Sendable {
    case allow
    case deny(reason: String)
    case ask(reason: String)
    case autoJudge(reason: String)
}

/// Pure permission evaluator and action classifier for the three native macOS integrations
/// (`macos_calendar`, `macos_reminders`, `macos_contacts`).
nonisolated enum MacOSPermissionService {

    /// Ordered action lists per integration — single source of truth for static schemas,
    /// dynamic `buildSchema(policy:humanPresent:)` narrowing, and gate classification.
    static let calendarActions: [String] = [
        "list_calendars",
        "list_events",
        "search_events",
        "create_event",
        "update_event",
        "delete_event",
    ]

    static let remindersActions: [String] = [
        "list_lists",
        "list_reminders",
        "search_reminders",
        "create_reminder",
        "complete_reminder",
        "update_reminder",
        "delete_reminder",
    ]

    static let contactsActions: [String] = [
        "search_contacts",
        "get_contact",
        "list_groups",
    ]

    static func allActions(for integration: MacOSIntegrationKind) -> [String] {
        switch integration {
        case .calendar: calendarActions
        case .reminders: remindersActions
        case .contacts: contactsActions
        }
    }

    /// Maps `(integration, action)` to its `MacOSActionKind` axis, or `nil` for unknown actions.
    private static let actionKindsByIntegration: [MacOSIntegrationKind: [String: MacOSActionKind]] = [
        .calendar: [
            "list_calendars": .read,
            "list_events": .read,
            "search_events": .read,
            "create_event": .create,
            "update_event": .modify,
            "delete_event": .delete,
        ],
        .reminders: [
            "list_lists": .read,
            "list_reminders": .read,
            "search_reminders": .read,
            "create_reminder": .create,
            "complete_reminder": .modify,
            "update_reminder": .modify,
            "delete_reminder": .delete,
        ],
        .contacts: [
            "search_contacts": .read,
            "get_contact": .read,
            "list_groups": .read,
        ],
    ]

    static func actionKind(for integration: MacOSIntegrationKind, action: String) -> MacOSActionKind? {
        let normalized = action.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return actionKindsByIntegration[integration]?[normalized]
    }

    static func classify(toolName: String, action: String) -> (integration: MacOSIntegrationKind, actionKind: MacOSActionKind)? {
        guard let integration = MacOSIntegrationKind.from(toolName: toolName),
              let kind = actionKind(for: integration, action: action)
        else { return nil }
        return (integration, kind)
    }

    /// Actions executable in this pass under `policy` and `humanPresent`.
    /// Used by `buildSchema(policy:humanPresent:)` to narrow `action.enumValues` so the
    /// model is never advertised an action whose every call would fail policy or lack an approver.
    static func allowedActions(
        for integration: MacOSIntegrationKind,
        policy: MacOSIntegrationPolicy,
        humanPresent: Bool
    ) -> [String] {
        guard policy.masterEnabled else { return [] }
        let rule = policy.rule(for: integration)
        guard rule.enabled else { return [] }
        return allActions(for: integration).filter { action in
            isActionAllowed(
                action, integration: integration, rule: rule,
                judgeEnabled: policy.judgeEnabled, humanPresent: humanPresent)
        }
    }

    private static func isActionAllowed(
        _ action: String,
        integration: MacOSIntegrationKind,
        rule: MacOSIntegrationRule,
        judgeEnabled: Bool,
        humanPresent: Bool
    ) -> Bool {
        guard let kind = actionKind(for: integration, action: action) else { return false }
        if isActionBlockedByEmptyAllowlist(integration: integration, rule: rule, kind: kind) {
            return false
        }
        let hasGrant = rule.hasAnyUsableStandingGrant(
            for: kind, supportsAllowlist: integration.supportsAllowlist)
        return isModeAllowed(
            rule.mode(for: kind),
            judgeEnabled: judgeEnabled,
            humanPresent: humanPresent,
            hasGrant: hasGrant)
    }

    private static func isActionBlockedByEmptyAllowlist(
        integration: MacOSIntegrationKind,
        rule: MacOSIntegrationRule,
        kind: MacOSActionKind
    ) -> Bool {
        integration.supportsAllowlist
            && rule.allowlistScope == .selectedOnly
            && rule.allowedNames.isEmpty
            && kind != .read
    }

    private static func isModeAllowed(
        _ mode: MacOSApprovalMode,
        judgeEnabled: Bool,
        humanPresent: Bool,
        hasGrant: Bool
    ) -> Bool {
        switch mode {
        case .off: return false
        case .allow: return true
        case .autoJudge: return judgeEnabled || humanPresent || hasGrant
        case .ask: return humanPresent || hasGrant
        }
    }

    /// runtime-prompt
    static func evaluate(
        integration: MacOSIntegrationKind,
        action: String,
        targetContainers: [String],
        policy: MacOSIntegrationPolicy,
        allowStandingGrants: Bool = true
    ) -> MacOSPermissionDecision {
        guard policy.masterEnabled else {
            return .deny(reason: "macOS integrations are turned off.")
        }
        let rule = policy.rule(for: integration)
        guard rule.enabled else {
            return .deny(reason: "\(integration.displayName) integration is turned off.")
        }
        guard let kind = actionKind(for: integration, action: action) else {
            return .deny(reason: "Unknown action '\(action)' for \(integration.displayName).")
        }
        let normalizedTargets = targetContainers
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if let denial = allowlistDenial(
            integration: integration, kind: kind, rule: rule, normalizedTargets: normalizedTargets
        ) {
            return denial
        }
        return modeDecision(
            integration: integration, kind: kind, rule: rule,
            normalizedTargets: normalizedTargets, judgeEnabled: policy.judgeEnabled,
            allowStandingGrants: allowStandingGrants)
    }

    private static func allowlistDenial(
        integration: MacOSIntegrationKind,
        kind: MacOSActionKind,
        rule: MacOSIntegrationRule,
        normalizedTargets: [String]
    ) -> MacOSPermissionDecision? {
        guard integration.supportsAllowlist, rule.allowlistScope == .selectedOnly else { return nil }
        if let disallowed = normalizedTargets.first(where: { !rule.allowsContainer($0) }) {
            return .deny(reason: "Target \(integration.containerNoun) '\(disallowed)' is not in the allowed \(integration.allowlistLabel.lowercased()) list.")
        }
        if kind != .read, rule.allowedNames.isEmpty {
            return .deny(reason: "No \(integration.allowlistLabel.lowercased()) are selected in the allowlist.")
        }
        return nil
    }

    private static func hasStandingGrantsForAllTargets(
        _ normalizedTargets: [String],
        kind: MacOSActionKind,
        rule: MacOSIntegrationRule,
        allowStandingGrants: Bool
    ) -> Bool {
        allowStandingGrants && !normalizedTargets.isEmpty
            && normalizedTargets.allSatisfy { rule.hasStandingGrant(actionKind: kind, containerName: $0) }
    }

    private static func modeDecision(
        integration: MacOSIntegrationKind,
        kind: MacOSActionKind,
        rule: MacOSIntegrationRule,
        normalizedTargets: [String],
        judgeEnabled: Bool,
        allowStandingGrants: Bool
    ) -> MacOSPermissionDecision {
        let granted = hasStandingGrantsForAllTargets(
            normalizedTargets, kind: kind, rule: rule, allowStandingGrants: allowStandingGrants)
        switch rule.mode(for: kind) {
        case .off:
            return .deny(reason: "\(kind.displayName) actions are turned off for \(integration.displayName).")
        case .allow:
            return .allow
        case .ask:
            return granted ? .allow : .ask(reason: "\(integration.displayName) \(kind.rawValue) requires Supervisor approval.")
        case .autoJudge:
            if judgeEnabled {
                return .autoJudge(reason: "\(integration.displayName) \(kind.rawValue) requires Auto Judge verification.")
            }
            return granted ? .allow : .ask(reason: "LLM judge is turned off; \(integration.displayName) \(kind.rawValue) requires Supervisor approval.")
        }
    }

    /// Formats a terse summary of the integration's active allowlist for prompts, schemas, and judge calls.
    /// runtime-prompt
    static func allowlistSummary(for integration: MacOSIntegrationKind, rule: MacOSIntegrationRule) -> String {
        guard integration.supportsAllowlist else { return "All contacts (read-only)" }
        switch rule.allowlistScope {
        case .all:
            return "All \(integration.allowlistLabel.lowercased())"
        case .selectedOnly:
            if rule.allowedNames.isEmpty {
                return "Selected only (none configured)"
            }
            return "Selected only: \(rule.allowedNames.joined(separator: ", "))"
        }
    }
}
