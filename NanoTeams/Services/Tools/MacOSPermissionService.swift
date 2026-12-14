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
    static func actionKind(for integration: MacOSIntegrationKind, action: String) -> MacOSActionKind? {
        let normalized = action.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return switch (integration, normalized) {
        case (.calendar, "list_calendars"),
             (.calendar, "list_events"),
             (.calendar, "search_events"):
            .read
        case (.calendar, "create_event"):
            .create
        case (.calendar, "update_event"):
            .modify
        case (.calendar, "delete_event"):
            .delete
        case (.reminders, "list_lists"),
             (.reminders, "list_reminders"),
             (.reminders, "search_reminders"):
            .read
        case (.reminders, "create_reminder"):
            .create
        case (.reminders, "complete_reminder"),
             (.reminders, "update_reminder"):
            .modify
        case (.reminders, "delete_reminder"):
            .delete
        case (.contacts, "search_contacts"),
             (.contacts, "get_contact"),
             (.contacts, "list_groups"):
            .read
        default:
            nil
        }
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
            guard let kind = actionKind(for: integration, action: action) else { return false }
            if integration.supportsAllowlist, rule.allowlistScope == .selectedOnly,
               rule.allowedNames.isEmpty, kind != .read {
                return false
            }
            let hasGrant = rule.hasAnyUsableStandingGrant(
                for: kind, supportsAllowlist: integration.supportsAllowlist)
            switch rule.mode(for: kind) {
            case .off:
                return false
            case .allow:
                return true
            case .autoJudge:
                return policy.judgeEnabled || humanPresent || hasGrant
            case .ask:
                return humanPresent || hasGrant
            }
        }
    }

    /// Evaluates one call against `policy`.
    /// - Parameters:
    ///   - integration: target macOS integration.
    ///   - action: action token (must be valid for `integration`).
    ///   - targetContainers: explicit or resolved container names touched by this call
    ///     (e.g., an event's existing calendar and optional destination calendar on move).
    ///   - policy: live `MacOSIntegrationPolicy`.
    ///   - allowStandingGrants: whether container-scoped standing grants may satisfy `.ask`
    ///     (or `.autoJudge` with judge off). Pass `false` when an existing item's source
    ///     container could not be resolved (e.g. EventKit TCC `.notDetermined`) so an
    ///     explicit destination grant cannot bypass approval for an ungranted source.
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

        // Allowlist applies on top of EVERY approval mode (`.allow`, `.ask`, `.autoJudge`).
        if integration.supportsAllowlist, rule.allowlistScope == .selectedOnly {
            if let disallowed = normalizedTargets.first(where: { !rule.allowsContainer($0) }) {
                return .deny(reason: "Target \(integration.containerNoun) '\(disallowed)' is not in the allowed \(integration.allowlistLabel.lowercased()) list.")
            }
            if kind != .read, rule.allowedNames.isEmpty {
                return .deny(reason: "No \(integration.allowlistLabel.lowercased()) are selected in the allowlist.")
            }
        }

        let mode = rule.mode(for: kind)
        switch mode {
        case .off:
            return .deny(reason: "\(kind.displayName) actions are turned off for \(integration.displayName).")
        case .allow:
            return .allow
        case .ask:
            if allowStandingGrants,
               !normalizedTargets.isEmpty,
               normalizedTargets.allSatisfy({ rule.hasStandingGrant(actionKind: kind, containerName: $0) }) {
                return .allow
            }
            return .ask(reason: "\(integration.displayName) \(kind.rawValue) requires Supervisor approval.")
        case .autoJudge:
            if policy.judgeEnabled {
                return .autoJudge(reason: "\(integration.displayName) \(kind.rawValue) requires Auto Judge verification.")
            }
            if allowStandingGrants,
               !normalizedTargets.isEmpty,
               normalizedTargets.allSatisfy({ rule.hasStandingGrant(actionKind: kind, containerName: $0) }) {
                return .allow
            }
            return .ask(reason: "LLM judge is turned off; \(integration.displayName) \(kind.rawValue) requires Supervisor approval.")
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
