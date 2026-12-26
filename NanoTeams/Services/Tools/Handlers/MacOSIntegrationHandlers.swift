import Foundation

private typealias TN = ToolNames
private typealias JS = JSONSchema

// MARK: - Shared Helpers

/// Parses relative windows (`today`, `next_7_days`) and ISO-8601 date/time strings in local time,
/// plus clamps unified output limits (`default = 50, max = 200`).
nonisolated enum MacOSIntegrationArgumentParser {

    static func parseLimit(_ args: [String: Any]) throws -> (limit: Int, wasClamped: Bool) {
        guard let rawObject = args["limit"], !(rawObject is NSNull) else {
            return (MacOSIntegrationConstants.defaultLimit, false)
        }
        guard let raw = optionalInt(args, "limit"), raw > 0 else {
            throw ToolArgumentError.invalidValue(key: "limit", detail: "expected positive integer (1...\(MacOSIntegrationConstants.maxLimit))")
        }
        if raw > MacOSIntegrationConstants.maxLimit {
            return (MacOSIntegrationConstants.maxLimit, true)
        }
        return (raw, false)
    }

    static func parseOptionalPriority(_ args: [String: Any]) throws -> Int? {
        guard let rawObject = args["priority"], !(rawObject is NSNull) else { return nil }
        guard let priority = optionalInt(args, "priority"), (0...9).contains(priority) else {
            throw ToolArgumentError.invalidValue(key: "priority", detail: "expected integer between 0 and 9")
        }
        return priority
    }

    /// Reads `action` directly without falling back to `ToolRuntime.rawInputKey` (`__raw_input__`).
    /// Bare prose must never bypass `gateMacOSCalls` by recovering an action token via `requiredString`.
    static func requiredAction(_ args: [String: Any]) throws -> String {
        if let value = args["action"] as? String {
            return value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
        if let value = args["action"], !(value is NSNull) {
            throw ToolArgumentError.invalidValue(
                key: "action",
                detail: "must be a string; received \(ToolArgumentError.jsonTypeName(of: value))")
        }
        throw ToolArgumentError.missingRequired("action")
    }

    /// Defense-in-depth policy gate inside every macOS integration handler: refuses execution
    /// whenever `masterEnabled` is false, the integration is disabled, or the action's axis is `.off`.
    static func verifyActionEnabled(
        integration: MacOSIntegrationKind,
        action: String,
        policy: MacOSIntegrationPolicy
    ) throws {
        guard policy.masterEnabled else {
            throw MacOSIntegrationDenyError(message: "macOS integrations are turned off.")
        }
        let rule = policy.rule(for: integration)
        guard rule.enabled else {
            throw MacOSIntegrationDenyError(message: "\(integration.displayName) integration is turned off.")
        }
        if let kind = MacOSPermissionService.actionKind(for: integration, action: action),
           rule.mode(for: kind) == .off {
            throw MacOSIntegrationDenyError(
                message: "\(kind.displayName) actions are turned off for \(integration.displayName).")
        }
    }

    static func requiredNonBlankString(_ args: [String: Any], _ key: String) throws -> String {
        let value = try requiredString(args, key).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else {
            throw ToolArgumentError.invalidValue(key: key, detail: "must not be empty")
        }
        return value
    }

    static func parseOptionalNonBlankTitle(_ args: [String: Any]) throws -> String? {
        guard let raw = optionalString(args, "title") else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw ToolArgumentError.invalidValue(key: "title", detail: "must not be empty")
        }
        return trimmed
    }

    static func parseOptionalURLString(_ args: [String: Any], allowEmptyToClear: Bool) throws -> String? {
        guard let raw = optionalString(args, "url") else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return allowEmptyToClear ? "" : nil
        }
        guard let parsed = URL(string: trimmed), parsed.scheme?.isEmpty == false else {
            throw ToolArgumentError.invalidValue(key: "url", detail: "expected valid URL with scheme (e.g. https://example.com)")
        }
        return trimmed
    }

    static func parseOptionalBool(_ args: [String: Any], _ key: String) throws -> Bool? {
        guard let raw = args[key], !(raw is NSNull) else { return nil }
        guard let value = coerceBool(raw) else {
            throw ToolArgumentError.invalidValue(key: key, detail: "expected boolean (true or false)")
        }
        return value
    }

    static func parseDate(_ raw: String, key: String, timeZone: TimeZone = .current) throws -> Date {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw ToolArgumentError.invalidValue(key: key, detail: "expected ISO-8601 date or datetime")
        }

        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: trimmed) { return date }

        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        if let date = standard.date(from: trimmed) { return date }

        let localFormats = [
            "yyyy-MM-dd'T'HH:mm:ss",
            "yyyy-MM-dd'T'HH:mm",
            "yyyy-MM-dd HH:mm:ss",
            "yyyy-MM-dd HH:mm",
            "yyyy-MM-dd",
        ]
        for format in localFormats {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = timeZone
            formatter.dateFormat = format
            if let date = formatter.date(from: trimmed) { return date }
        }
        throw ToolArgumentError.invalidValue(key: key, detail: "expected ISO-8601 date or datetime (e.g. 2026-05-01 or 2026-05-01T22:30:00Z)")
    }

    static func isDateOnly(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count == 10 else { return false }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.date(from: trimmed) != nil
    }

    static func endOfLocalDay(for date: Date, timeZone: TimeZone) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let start = calendar.startOfDay(for: date)
        return calendar.date(byAdding: DateComponents(day: 1, second: -1), to: start)
            ?? start.addingTimeInterval(86_399)
    }

    static func parseEndDate(_ raw: String, key: String, timeZone: TimeZone = .current) throws -> Date {
        let parsed = try parseDate(raw, key: key, timeZone: timeZone)
        return isDateOnly(raw) ? endOfLocalDay(for: parsed, timeZone: timeZone) : parsed
    }

    static func resolveDateRange(
        window: String?,
        startRaw: String?,
        endRaw: String?,
        defaultWindow: String = MacOSIntegrationConstants.windowNext7Days,
        now: Date = Date(),
        timeZone: TimeZone = .current
    ) throws -> (start: Date, end: Date) {
        let trimmedWindow = window?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasWindow = trimmedWindow.map { !$0.isEmpty } ?? false
        let hasStart = startRaw?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        let hasEnd = endRaw?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        if hasWindow, hasStart || hasEnd {
            throw ToolArgumentError.invalidValue(
                key: "window",
                detail: "cannot be combined with start/end. Send either window or start/end, not both.")
        }
        if let trimmedWindow, hasWindow {
            return try relativeWindow(trimmedWindow, now: now, timeZone: timeZone)
        }
        if startRaw != nil || endRaw != nil {
            let base = try relativeWindow(defaultWindow, now: now, timeZone: timeZone)
            let start = try startRaw.map { try parseDate($0, key: "start", timeZone: timeZone) } ?? base.start
            let end = try endRaw.map { try parseEndDate($0, key: "end", timeZone: timeZone) } ?? endOfDayOrOffset(from: start, timeZone: timeZone)
            guard end >= start else {
                throw MacOSAdapterError.invalidDateRange
            }
            return (start, end)
        }
        return try relativeWindow(defaultWindow, now: now, timeZone: timeZone)
    }

    static func relativeWindow(
        _ token: String,
        now: Date = Date(),
        timeZone: TimeZone = .current
    ) throws -> (start: Date, end: Date) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let startOfToday = calendar.startOfDay(for: now)
        switch token.lowercased() {
        case MacOSIntegrationConstants.windowToday:
            guard let end = calendar.date(byAdding: DateComponents(day: 1, second: -1), to: startOfToday) else {
                throw MacOSAdapterError.invalidDateRange
            }
            return (startOfToday, end)
        case MacOSIntegrationConstants.windowNext7Days:
            guard let end = calendar.date(byAdding: DateComponents(day: 7, second: -1), to: startOfToday) else {
                throw MacOSAdapterError.invalidDateRange
            }
            return (startOfToday, end)
        default:
            throw ToolArgumentError.invalidValue(key: "window", detail: "expected today or next_7_days")
        }
    }

    private static func endOfDayOrOffset(from start: Date, timeZone: TimeZone) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar.date(byAdding: .day, value: 7, to: start) ?? start.addingTimeInterval(7 * 86_400)
    }

    static func formatISO8601(_ date: Date, timeZone: TimeZone = .current) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = timeZone
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }

    static func notAutovisorError(toolName: String, args: [String: Any]) -> ToolExecutionResult {
        makeErrorResult(
            toolName: toolName,
            args: args,
            code: .permissionDenied,
            message: "Native macOS integrations are available only to Autovisor. Continue with the tools in your tool list."
        )
    }

    static func buildScopedSchema(
        for integration: MacOSIntegrationKind,
        policy: MacOSIntegrationPolicy,
        humanPresent: Bool,
        make: ([String], String?) -> ToolSchema
    ) -> ToolSchema? {
        let actions = MacOSPermissionService.allowedActions(
            for: integration, policy: policy, humanPresent: humanPresent)
        guard !actions.isEmpty else { return nil }
        let allowlist = MacOSPermissionService.allowlistSummary(
            for: integration, rule: policy.rule(for: integration))
        return make(actions, "Allowed scope: \(allowlist).")
    }

    struct ItemSchemaTextSpec {
        let noun: String
        let createAction: String
        let updateAction: String
        let containerKey: String
        let containerLabel: String
        let containerTargetNoun: String

        static let calendar = ItemSchemaTextSpec(
            noun: "Event", createAction: "create_event", updateAction: "update_event",
            containerKey: "calendar_name", containerLabel: "Calendar", containerTargetNoun: "calendar"
        )
        static let reminders = ItemSchemaTextSpec(
            noun: "Reminder", createAction: "create_reminder", updateAction: "update_reminder",
            containerKey: "list_name", containerLabel: "Reminder list", containerTargetNoun: "list"
        )
    }

    static func appendItemAndContainerProperties(
        into properties: inout [String: JSONSchemaProperty],
        spec: ItemSchemaTextSpec,
        hasCreate: Bool,
        hasUpdate: Bool,
        hasListOrSearch: Bool,
        scopeNote: String?
    ) {
        let hasCreateOrUpdate = hasCreate || hasUpdate
        if hasCreateOrUpdate {
            properties["title"] = JS.string(itemTitleDescription(
                noun: spec.noun,
                createAction: spec.createAction,
                updateAction: spec.updateAction,
                hasCreate: hasCreate,
                hasUpdate: hasUpdate
            ))
        }
        if hasListOrSearch || hasCreateOrUpdate {
            properties[spec.containerKey] = JS.string(containerNameDescription(
                label: spec.containerLabel,
                targetNoun: spec.containerTargetNoun,
                hasListOrSearch: hasListOrSearch,
                hasCreateOrUpdate: hasCreateOrUpdate,
                scopeNote: scopeNote
            ))
        }
    }

    private static func itemTitleDescription(
        noun: String,
        createAction: String,
        updateAction: String,
        hasCreate: Bool,
        hasUpdate: Bool
    ) -> String {
        if hasCreate && hasUpdate {
            return "\(noun) title (required for \(createAction); optional for \(updateAction))."
        }
        return hasCreate
            ? "\(noun) title (required for \(createAction))."
            : "Updated \(noun.lowercased()) title for \(updateAction)."
    }

    private static func containerNameDescription(
        label: String,
        targetNoun: String,
        hasListOrSearch: Bool,
        hasCreateOrUpdate: Bool,
        scopeNote: String?
    ) -> String {
        let base: String
        if hasListOrSearch && hasCreateOrUpdate {
            base = "\(label) display name filter or target \(targetNoun)."
        } else {
            base = hasListOrSearch
                ? "\(label) display name filter."
                : "Target \(label.lowercased()) display name."
        }
        return [base, scopeNote].compactMap { $0 }.joined(separator: " ")
    }

    static func handleListContainers<Item: Sendable, Payload: Encodable>(
        toolName: String,
        args: [String: Any],
        rule: MacOSIntegrationRule,
        fetch: () async throws -> [Item],
        title: (Item) -> String,
        makePayload: ([Item], Int) -> Payload
    ) async throws -> ToolExecutionResult {
        let (limit, clamped) = try parseLimit(args)
        let all = try await fetch()
        let filtered = rule.allowlistScope == .selectedOnly ? all.filter { rule.allowsContainer(title($0)) } : all
        let (shown, total, meta) = slice(filtered, limit: limit, wasClamped: clamped)
        return makeSuccessResult(toolName: toolName, args: args, data: makePayload(shown, total), meta: meta)
    }

    static func verifyCreateContainerScope(
        requested: String?,
        rule: MacOSIntegrationRule,
        integration: MacOSIntegrationKind,
        parameterName: String,
        defaultName: () async -> String?
    ) async throws {
        guard rule.allowlistScope == .selectedOnly else { return }
        let resolved: String?
        if let requested {
            resolved = requested
        } else {
            resolved = await defaultName()
        }
        guard let resolved else {
            throw MacOSIntegrationDenyError(
                message: "Specify an allowed \(parameterName) when \(integration.displayName) allowlist is restricted.")
        }
        try verifyWriteContainer(resolved, rule: rule, integration: integration)
    }

    static func verifyExistingItemWriteScope<Item>(
        id: String,
        destination: String?,
        rule: MacOSIntegrationRule,
        integration: MacOSIntegrationKind,
        entity: String,
        fetch: (String) async throws -> Item?,
        containerName: (Item) -> String
    ) async throws {
        guard rule.allowlistScope == .selectedOnly else { return }
        guard let existing = try await fetch(id) else {
            throw MacOSAdapterError.notFound(entity: entity, id: id)
        }
        try verifyWriteContainer(containerName(existing), rule: rule, integration: integration)
        if let destination {
            try verifyWriteContainer(destination, rule: rule, integration: integration)
        }
    }

    static func handleDeleteItem(
        toolName: String,
        args: [String: Any],
        verifyScope: (String) async throws -> Void,
        delete: (String) async throws -> Void
    ) async throws -> ToolExecutionResult {
        let id = try requiredNonBlankString(args, "id")
        try await verifyScope(id)
        try await delete(id)
        return makeDeletedResult(toolName: toolName, args: args, id: id)
    }

    static func invalidActionError(
        for integration: MacOSIntegrationKind, policy: MacOSIntegrationPolicy
    ) -> ToolArgumentError {
        let validActions = fallbackValidActions(for: integration, policy: policy)
        return .invalidValue(
            key: "action",
            detail: "expected one of: \(validActions.joined(separator: ", "))"
        )
    }

    static func executeIntegration(
        toolName: String,
        args: [String: Any],
        context: ToolExecutionContext,
        integration: MacOSIntegrationKind,
        body: (_ action: String) async throws -> ToolExecutionResult
    ) async -> ToolExecutionResult {
        guard context.isAutovisorStep else {
            return notAutovisorError(toolName: toolName, args: args)
        }
        return await ToolErrorHandler.execute(toolName: toolName, args: args) {
            do {
                let action = try requiredAction(args)
                try verifyActionEnabled(
                    integration: integration, action: action, policy: context.macOSPolicy)
                return try await body(action)
            } catch let error as MacOSIntegrationDenyError {
                return makeErrorResult(toolName: toolName, args: args, code: .macOSDenied, message: error.message)
            } catch let error as MacOSAdapterError {
                return makeErrorResult(toolName: toolName, args: args, code: error.errorCode, message: error.message)
            }
        }
    }

    static func makeDeletedResult(toolName: String, args: [String: Any], id: String) -> ToolExecutionResult {
        struct Data: Codable {
            var deleted: Bool
            var id: String
        }
        return makeSuccessResult(toolName: toolName, args: args, data: Data(deleted: true, id: id))
    }

    static func fallbackValidActions(
        for integration: MacOSIntegrationKind,
        policy: MacOSIntegrationPolicy
    ) -> [String] {
        let allowed = MacOSPermissionService.allowedActions(
            for: integration, policy: policy, humanPresent: true)
        return allowed.isEmpty ? MacOSPermissionService.allActions(for: integration) : allowed
    }

    static func slice<T>(_ items: [T], limit: Int, wasClamped: Bool) -> (shown: [T], total: Int, meta: ToolResultMeta) {
        let total = items.count
        let truncated = total > limit
        var warnings: [String] = []
        if wasClamped {
            warnings.append("Requested limit exceeded maximum (\(MacOSIntegrationConstants.maxLimit)); clamped to \(MacOSIntegrationConstants.maxLimit).")
        }
        if truncated {
            warnings.append("Showing \(limit) of \(total) items. Narrow the date range, query, or container to see more.")
        }
        return (Array(items.prefix(limit)), total, ToolResultMeta(truncated: truncated, warnings: warnings))
    }

    static func trimmedOptional(_ args: [String: Any], _ key: String) -> String? {
        guard let raw = optionalString(args, key)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else { return nil }
        return raw
    }

    static func effectiveReadContainers(
        requestedName: String?,
        rule: MacOSIntegrationRule,
        integration: MacOSIntegrationKind
    ) throws -> [String]? {
        if let requestedName {
            if rule.allowlistScope == .selectedOnly, !rule.allowsContainer(requestedName) {
                throw MacOSIntegrationDenyError(
                    message: "Target \(integration.containerNoun) '\(requestedName)' is not in the allowed \(integration.allowlistLabel.lowercased()) list."
                )
            }
            return [requestedName]
        }
        if rule.allowlistScope == .selectedOnly {
            return rule.allowedNames
        }
        return nil
    }

    static func verifyWriteContainer(
        _ name: String,
        rule: MacOSIntegrationRule,
        integration: MacOSIntegrationKind
    ) throws {
        guard rule.allowlistScope == .selectedOnly else { return }
        guard rule.allowsContainer(name) else {
            throw MacOSIntegrationDenyError(
                message: "Target \(integration.containerNoun) '\(name)' is not in the allowed \(integration.allowlistLabel.lowercased()) list."
            )
        }
    }
}

nonisolated private struct MacOSIntegrationDenyError: Error {
    let message: String
}

/// Shared factory, metadata, and scoped-schema defaults for clock-injected macOS tools
/// (`MacOSCalendarTool`, `MacOSRemindersTool`).
nonisolated protocol MacOSClockedToolHandler: ToolHandler {
    associatedtype Adapter: Sendable
    static var integrationKind: MacOSIntegrationKind { get }
    static func adapter(from adapters: MacOSSystemAdapters) -> Adapter
    static func makeSchema(actions: [String], scopeNote: String?) -> ToolSchema
    init(adapter: Adapter, nowProvider: @escaping @Sendable () -> Date, timeZone: TimeZone)
}

nonisolated extension MacOSClockedToolHandler {
    static var category: ToolCategory { .macOS }
    static var excludedInMeetings: Bool { true }
    static var blockedInDefaultStorage: Bool { false }

    static func makeInstance(dependencies: ToolHandlerDependencies) -> Self {
        Self(
            adapter: adapter(from: dependencies.macOSAdapters),
            nowProvider: { Date() },
            timeZone: .current
        )
    }

    /// Dynamically narrows `action.enumValues` to actions permitted by `policy` and `humanPresent`.
    /// Returns `nil` when no action can execute in this pass.
    static func buildSchema(policy: MacOSIntegrationPolicy, humanPresent: Bool) -> ToolSchema? {
        MacOSIntegrationArgumentParser.buildScopedSchema(
            for: integrationKind, policy: policy, humanPresent: humanPresent,
            make: makeSchema(actions:scopeNote:)
        )
    }
}

// MARK: - macos_calendar

nonisolated struct MacOSCalendarTool: MacOSClockedToolHandler {
    static let name = TN.macOSCalendar
    static let integrationKind: MacOSIntegrationKind = .calendar
    static func adapter(from adapters: MacOSSystemAdapters) -> any MacOSCalendarAdapter {
        adapters.calendar
    }

    static let schema: ToolSchema = makeSchema(
        actions: MacOSPermissionService.calendarActions,
        scopeNote: nil
    )

    let adapter: any MacOSCalendarAdapter
    let nowProvider: @Sendable () -> Date
    let timeZone: TimeZone

    init(
        adapter: any MacOSCalendarAdapter = InertMacOSCalendarAdapter(),
        nowProvider: @escaping @Sendable () -> Date = { Date() },
        timeZone: TimeZone = .current
    ) {
        self.adapter = adapter
        self.nowProvider = nowProvider
        self.timeZone = timeZone
    }

    private struct CalendarActionFlags {
        let hasRead: Bool
        let hasListOrSearch: Bool
        let hasSearch: Bool
        let hasCreate: Bool
        let hasUpdate: Bool
        let hasCreateOrUpdate: Bool
        let hasAnyWrite: Bool

        init(actions: Set<String>) {
            hasRead = actions.contains("list_calendars") || actions.contains("list_events") || actions.contains("search_events")
            hasListOrSearch = actions.contains("list_events") || actions.contains("search_events")
            hasSearch = actions.contains("search_events")
            hasCreate = actions.contains("create_event")
            hasUpdate = actions.contains("update_event")
            hasCreateOrUpdate = hasCreate || hasUpdate
            hasAnyWrite = hasCreateOrUpdate || actions.contains("delete_event")
        }
    }

    private static func appendCalendarDateAndDetailProperties(
        into properties: inout [String: JSONSchemaProperty],
        actionSet: Set<String>,
        flags: CalendarActionFlags
    ) {
        if flags.hasListOrSearch || flags.hasCreateOrUpdate {
            properties["start"] = JS.string("Start ISO-8601 date or datetime (local timezone when offset omitted).")
            properties["end"] = JS.string("End ISO-8601 date or datetime (local timezone when offset omitted).")
        }
        if flags.hasListOrSearch {
            let windowActions = ["list_events", "search_events"].filter { actionSet.contains($0) }
            properties["window"] = JS.string(
                "Relative date window for \(windowActions.joined(separator: " / ")).",
                enumValues: [MacOSIntegrationConstants.windowToday, MacOSIntegrationConstants.windowNext7Days])
        }
        if flags.hasCreateOrUpdate {
            properties["all_day"] = JS.boolean("Whether the event spans whole local calendar days.")
            properties["location"] = JS.string("Optional location text stored on the event.")
            properties["notes"] = JS.string("Optional body text stored on the event.")
            properties["url"] = JS.string("Optional URL string attached to the event.")
        }
    }

    static func makeSchema(actions: [String], scopeNote: String?) -> ToolSchema {
        let actionSet = Set(actions)
        let flags = CalendarActionFlags(actions: actionSet)
        let description = flags.hasAnyWrite ? "Manage macOS Calendar events." : "Read macOS Calendar events."
        var properties: [String: JSONSchemaProperty] = [
            "action": JS.string("Calendar action to perform.", enumValues: actions),
        ]
        let idActions = ["update_event", "delete_event"].filter { actionSet.contains($0) }
        if !idActions.isEmpty {
            properties["id"] = JS.string("Event identifier (required for \(idActions.joined(separator: ", "))).")
        }
        MacOSIntegrationArgumentParser.appendItemAndContainerProperties(
            into: &properties, spec: .calendar,
            hasCreate: flags.hasCreate, hasUpdate: flags.hasUpdate,
            hasListOrSearch: flags.hasListOrSearch, scopeNote: scopeNote
        )
        appendCalendarDateAndDetailProperties(into: &properties, actionSet: actionSet, flags: flags)
        if flags.hasSearch {
            properties["query"] = JS.string("Case-insensitive text filter for search_events.")
        }
        if flags.hasRead {
            properties["limit"] = JS.integer("Maximum items returned.", minimum: 1, maximum: MacOSIntegrationConstants.maxLimit)
        }
        return ToolSchema(
            name: TN.macOSCalendar, description: description,
            parameters: JS.object(properties: properties, required: ["action"]))
    }

    private func handleListCalendars(args: [String: Any], rule: MacOSIntegrationRule) async throws -> ToolExecutionResult {
        struct Data: Codable {
            var calendars: [MacOSCalendarInfo]
            var total: Int
        }
        return try await MacOSIntegrationArgumentParser.handleListContainers(
            toolName: Self.name,
            args: args,
            rule: rule,
            fetch: { try await adapter.listCalendars() },
            title: \.title,
            makePayload: { Data(calendars: $0, total: $1) }
        )
    }

    private func handleReadEvents(
        args: [String: Any], rule: MacOSIntegrationRule, searchQuery: String?
    ) async throws -> ToolExecutionResult {
        let (limit, clamped) = try MacOSIntegrationArgumentParser.parseLimit(args)
        let requested = MacOSIntegrationArgumentParser.trimmedOptional(args, "calendar_name")
        let containers = try MacOSIntegrationArgumentParser.effectiveReadContainers(
            requestedName: requested, rule: rule, integration: .calendar)
        struct EventsData: Codable {
            var events: [EventDTO]
            var total: Int
        }
        if let containers, containers.isEmpty {
            return makeSuccessResult(toolName: Self.name, args: args, data: EventsData(events: [], total: 0))
        }
        let range = try MacOSIntegrationArgumentParser.resolveDateRange(
            window: optionalString(args, "window"),
            startRaw: optionalString(args, "start"),
            endRaw: optionalString(args, "end"),
            now: nowProvider(), timeZone: timeZone)
        let events: [MacOSEventRecord]
        if let searchQuery {
            events = try await adapter.searchEvents(query: searchQuery, start: range.start, end: range.end, calendarNames: containers)
        } else {
            events = try await adapter.listEvents(start: range.start, end: range.end, calendarNames: containers)
        }
        let (shown, total, meta) = MacOSIntegrationArgumentParser.slice(events, limit: limit, wasClamped: clamped)
        return makeSuccessResult(
            toolName: Self.name, args: args,
            data: EventsData(events: shown.map { EventDTO($0, timeZone: timeZone) }, total: total), meta: meta)
    }

    private func parseEventEndDate(args: [String: Any], startDate: Date, isAllDay: Bool) throws -> Date {
        let endDate: Date
        if let endRaw = MacOSIntegrationArgumentParser.trimmedOptional(args, "end") {
            endDate = isAllDay
                ? try MacOSIntegrationArgumentParser.parseEndDate(endRaw, key: "end", timeZone: timeZone)
                : try MacOSIntegrationArgumentParser.parseDate(endRaw, key: "end", timeZone: timeZone)
        } else {
            endDate = isAllDay
                ? MacOSIntegrationArgumentParser.endOfLocalDay(for: startDate, timeZone: timeZone)
                : startDate.addingTimeInterval(3600)
        }
        guard endDate >= startDate else { throw MacOSAdapterError.invalidDateRange }
        return endDate
    }

    private func verifyCalendarCreateScope(requestedCalendar: String?, rule: MacOSIntegrationRule) async throws {
        try await MacOSIntegrationArgumentParser.verifyCreateContainerScope(
            requested: requestedCalendar,
            rule: rule,
            integration: .calendar,
            parameterName: "calendar_name",
            defaultName: { await adapter.defaultCalendarName() }
        )
    }

    private func makeEventResult(_ record: MacOSEventRecord, args: [String: Any]) -> ToolExecutionResult {
        struct Data: Codable { var event: EventDTO }
        return makeSuccessResult(toolName: Self.name, args: args, data: Data(event: EventDTO(record, timeZone: timeZone)))
    }

    private func handleCreateEvent(args: [String: Any], rule: MacOSIntegrationRule) async throws -> ToolExecutionResult {
        let title = try MacOSIntegrationArgumentParser.requiredNonBlankString(args, "title")
        let startRaw = try requiredString(args, "start")
        let startDate = try MacOSIntegrationArgumentParser.parseDate(startRaw, key: "start", timeZone: timeZone)
        let isAllDay = try MacOSIntegrationArgumentParser.parseOptionalBool(args, "all_day") ?? false
        let endDate = try parseEventEndDate(args: args, startDate: startDate, isAllDay: isAllDay)
        let validURL = try MacOSIntegrationArgumentParser.parseOptionalURLString(args, allowEmptyToClear: false)
        let requestedCalendar = MacOSIntegrationArgumentParser.trimmedOptional(args, "calendar_name")
        try await verifyCalendarCreateScope(requestedCalendar: requestedCalendar, rule: rule)
        let created = try await adapter.createEvent(MacOSEventDraft(
            title: title, calendarName: requestedCalendar, startDate: startDate, endDate: endDate,
            isAllDay: isAllDay, location: optionalString(args, "location"),
            notes: optionalString(args, "notes"), url: validURL))
        return makeEventResult(created, args: args)
    }

    private func verifyExistingEventWriteScope(
        id: String, destinationCalendar: String?, rule: MacOSIntegrationRule
    ) async throws {
        try await MacOSIntegrationArgumentParser.verifyExistingItemWriteScope(
            id: id,
            destination: destinationCalendar,
            rule: rule,
            integration: .calendar,
            entity: "Calendar event",
            fetch: { try await adapter.event(id: $0) },
            containerName: \.calendarName
        )
    }

    private func handleUpdateEvent(args: [String: Any], rule: MacOSIntegrationRule) async throws -> ToolExecutionResult {
        let id = try MacOSIntegrationArgumentParser.requiredNonBlankString(args, "id")
        let destinationCalendar = MacOSIntegrationArgumentParser.trimmedOptional(args, "calendar_name")
        try await verifyExistingEventWriteScope(id: id, destinationCalendar: destinationCalendar, rule: rule)
        let title = try MacOSIntegrationArgumentParser.parseOptionalNonBlankTitle(args)
        let validURL = try MacOSIntegrationArgumentParser.parseOptionalURLString(args, allowEmptyToClear: true)
        let isAllDay = try MacOSIntegrationArgumentParser.parseOptionalBool(args, "all_day")
        let startDate = try MacOSIntegrationArgumentParser.trimmedOptional(args, "start")
            .map { try MacOSIntegrationArgumentParser.parseDate($0, key: "start", timeZone: timeZone) }
        let endDate = try MacOSIntegrationArgumentParser.trimmedOptional(args, "end").map { raw in
            isAllDay == true
                ? try MacOSIntegrationArgumentParser.parseEndDate(raw, key: "end", timeZone: timeZone)
                : try MacOSIntegrationArgumentParser.parseDate(raw, key: "end", timeZone: timeZone)
        }
        if let startDate, let endDate, endDate < startDate { throw MacOSAdapterError.invalidDateRange }
        let updated = try await adapter.updateEvent(id: id, patch: MacOSEventPatch(
            title: title, calendarName: destinationCalendar, startDate: startDate, endDate: endDate,
            isAllDay: isAllDay, location: optionalString(args, "location"),
            notes: optionalString(args, "notes"), url: validURL))
        return makeEventResult(updated, args: args)
    }

    private func handleDeleteEvent(args: [String: Any], rule: MacOSIntegrationRule) async throws -> ToolExecutionResult {
        try await MacOSIntegrationArgumentParser.handleDeleteItem(
            toolName: Self.name,
            args: args,
            verifyScope: { try await verifyExistingEventWriteScope(id: $0, destinationCalendar: nil, rule: rule) },
            delete: { try await adapter.deleteEvent(id: $0) }
        )
    }

    func handle(context: ToolExecutionContext, args: [String: Any]) async -> ToolExecutionResult {
        await MacOSIntegrationArgumentParser.executeIntegration(
            toolName: Self.name, args: args, context: context, integration: .calendar
        ) { action in
            let rule = context.macOSPolicy.calendar
            switch action {
            case "list_calendars":
                return try await handleListCalendars(args: args, rule: rule)
            case "list_events":
                return try await handleReadEvents(args: args, rule: rule, searchQuery: nil)
            case "search_events":
                let query = try MacOSIntegrationArgumentParser.requiredNonBlankString(args, "query")
                return try await handleReadEvents(args: args, rule: rule, searchQuery: query)
            case "create_event":
                return try await handleCreateEvent(args: args, rule: rule)
            case "update_event":
                return try await handleUpdateEvent(args: args, rule: rule)
            case "delete_event":
                return try await handleDeleteEvent(args: args, rule: rule)
            default:
                throw MacOSIntegrationArgumentParser.invalidActionError(
                    for: .calendar, policy: context.macOSPolicy)
            }
        }
    }

    private struct EventDTO: Codable {
        var id: String
        var title: String
        var calendar_name: String
        var start: String
        var end: String
        var all_day: Bool
        var location: String?
        var notes: String?
        var url: String?

        init(_ record: MacOSEventRecord, timeZone: TimeZone) {
            self.id = record.id
            self.title = record.title
            self.calendar_name = record.calendarName
            self.start = MacOSIntegrationArgumentParser.formatISO8601(record.startDate, timeZone: timeZone)
            self.end = MacOSIntegrationArgumentParser.formatISO8601(record.endDate, timeZone: timeZone)
            self.all_day = record.isAllDay
            self.location = record.location
            self.notes = record.notes
            self.url = record.url
        }
    }
}

// MARK: - macos_reminders

nonisolated struct MacOSRemindersTool: MacOSClockedToolHandler {
    static let name = TN.macOSReminders
    static let integrationKind: MacOSIntegrationKind = .reminders
    static func adapter(from adapters: MacOSSystemAdapters) -> any MacOSRemindersAdapter {
        adapters.reminders
    }

    static let schema: ToolSchema = makeSchema(
        actions: MacOSPermissionService.remindersActions,
        scopeNote: nil
    )

    let adapter: any MacOSRemindersAdapter
    let nowProvider: @Sendable () -> Date
    let timeZone: TimeZone

    init(
        adapter: any MacOSRemindersAdapter = InertMacOSRemindersAdapter(),
        nowProvider: @escaping @Sendable () -> Date = { Date() },
        timeZone: TimeZone = .current
    ) {
        self.adapter = adapter
        self.nowProvider = nowProvider
        self.timeZone = timeZone
    }

    private struct ReminderActionFlags {
        let hasRead: Bool
        let hasListReminders: Bool
        let hasSearchReminders: Bool
        let hasListOrSearch: Bool
        let hasCreate: Bool
        let hasUpdate: Bool
        let hasCreateOrUpdate: Bool
        let hasAnyWrite: Bool

        init(actions: Set<String>) {
            hasRead = actions.contains("list_lists") || actions.contains("list_reminders") || actions.contains("search_reminders")
            hasListReminders = actions.contains("list_reminders")
            hasSearchReminders = actions.contains("search_reminders")
            hasListOrSearch = hasListReminders || hasSearchReminders
            hasCreate = actions.contains("create_reminder")
            hasUpdate = actions.contains("update_reminder")
            hasCreateOrUpdate = hasCreate || hasUpdate
            hasAnyWrite = hasCreateOrUpdate || actions.contains("complete_reminder") || actions.contains("delete_reminder")
        }
    }

    private static func appendReminderProperties(
        into properties: inout [String: JSONSchemaProperty],
        actionSet: Set<String>,
        flags: ReminderActionFlags
    ) {
        if flags.hasListOrSearch {
            let readItemActions = ["list_reminders", "search_reminders"].filter { actionSet.contains($0) }
            properties["include_completed"] = JS.boolean(
                "Include completed reminders in \(readItemActions.joined(separator: " / ")).")
        }
        let completedActions = ["complete_reminder", "update_reminder"].filter { actionSet.contains($0) }
        if !completedActions.isEmpty {
            properties["completed"] = JS.boolean("Completion state for \(completedActions.joined(separator: " / ")).")
        }
        if flags.hasListReminders {
            properties["window"] = JS.string(
                "Optional relative due-date window for list_reminders.",
                enumValues: [MacOSIntegrationConstants.windowToday, MacOSIntegrationConstants.windowNext7Days])
        }
    }

    private static func appendReminderDetailProperties(
        into properties: inout [String: JSONSchemaProperty], flags: ReminderActionFlags
    ) {
        if flags.hasCreateOrUpdate {
            let dueDescription = flags.hasUpdate
                ? "Due date/time in ISO-8601 format (empty string clears due date on update_reminder)."
                : "Due date/time in ISO-8601 format."
            properties["due_date"] = JS.string(dueDescription)
            properties["priority"] = JS.integer("Priority 0 (none) to 9 (1 = high, 5 = medium, 9 = low).", minimum: 0, maximum: 9)
            properties["notes"] = JS.string("Optional body text stored on the reminder.")
        }
        if flags.hasSearchReminders {
            properties["query"] = JS.string("Case-insensitive text filter for search_reminders.")
        }
        if flags.hasRead {
            properties["limit"] = JS.integer("Maximum items returned.", minimum: 1, maximum: MacOSIntegrationConstants.maxLimit)
        }
    }

    static func makeSchema(actions: [String], scopeNote: String?) -> ToolSchema {
        let actionSet = Set(actions)
        let flags = ReminderActionFlags(actions: actionSet)
        let description = flags.hasAnyWrite ? "Manage macOS Reminders." : "Read macOS Reminders."
        var properties: [String: JSONSchemaProperty] = [
            "action": JS.string("Reminders action to perform.", enumValues: actions),
        ]
        let idActions = ["complete_reminder", "update_reminder", "delete_reminder"].filter { actionSet.contains($0) }
        if !idActions.isEmpty {
            properties["id"] = JS.string("Reminder identifier (required for \(idActions.joined(separator: ", "))).")
        }
        MacOSIntegrationArgumentParser.appendItemAndContainerProperties(
            into: &properties, spec: .reminders,
            hasCreate: flags.hasCreate, hasUpdate: flags.hasUpdate,
            hasListOrSearch: flags.hasListOrSearch, scopeNote: scopeNote
        )
        appendReminderProperties(into: &properties, actionSet: actionSet, flags: flags)
        appendReminderDetailProperties(into: &properties, flags: flags)
        return ToolSchema(
            name: TN.macOSReminders, description: description,
            parameters: JS.object(properties: properties, required: ["action"]))
    }

    private func handleListLists(args: [String: Any], rule: MacOSIntegrationRule) async throws -> ToolExecutionResult {
        struct Data: Codable {
            var lists: [MacOSReminderListInfo]
            var total: Int
        }
        return try await MacOSIntegrationArgumentParser.handleListContainers(
            toolName: Self.name,
            args: args,
            rule: rule,
            fetch: { try await adapter.listLists() },
            title: \.title,
            makePayload: { Data(lists: $0, total: $1) }
        )
    }

    private func handleReadReminders(
        args: [String: Any], rule: MacOSIntegrationRule, searchQuery: String?
    ) async throws -> ToolExecutionResult {
        let (limit, clamped) = try MacOSIntegrationArgumentParser.parseLimit(args)
        let includeCompleted = try MacOSIntegrationArgumentParser.parseOptionalBool(args, "include_completed") ?? false
        let requested = MacOSIntegrationArgumentParser.trimmedOptional(args, "list_name")
        let containers = try MacOSIntegrationArgumentParser.effectiveReadContainers(
            requestedName: requested, rule: rule, integration: .reminders)
        struct RemindersData: Codable {
            var reminders: [ReminderDTO]
            var total: Int
        }
        if let containers, containers.isEmpty {
            return makeSuccessResult(toolName: Self.name, args: args, data: RemindersData(reminders: [], total: 0))
        }
        let items: [MacOSReminderRecord]
        if let searchQuery {
            items = try await adapter.searchReminders(query: searchQuery, listNames: containers, includeCompleted: includeCompleted)
        } else {
            let dueRange = try MacOSIntegrationArgumentParser.trimmedOptional(args, "window").map {
                try MacOSIntegrationArgumentParser.relativeWindow($0, now: nowProvider(), timeZone: timeZone)
            }
            items = try await adapter.listReminders(
                listNames: containers, includeCompleted: includeCompleted,
                dueStart: dueRange?.start, dueEnd: dueRange?.end)
        }
        let (shown, total, meta) = MacOSIntegrationArgumentParser.slice(items, limit: limit, wasClamped: clamped)
        return makeSuccessResult(
            toolName: Self.name, args: args,
            data: RemindersData(reminders: shown.map { ReminderDTO($0, timeZone: timeZone) }, total: total), meta: meta)
    }

    private func verifyReminderCreateScope(requestedList: String?, rule: MacOSIntegrationRule) async throws {
        try await MacOSIntegrationArgumentParser.verifyCreateContainerScope(
            requested: requestedList,
            rule: rule,
            integration: .reminders,
            parameterName: "list_name",
            defaultName: { await adapter.defaultListName() }
        )
    }

    private func verifyExistingReminderWriteScope(
        id: String, destinationList: String?, rule: MacOSIntegrationRule
    ) async throws {
        try await MacOSIntegrationArgumentParser.verifyExistingItemWriteScope(
            id: id,
            destination: destinationList,
            rule: rule,
            integration: .reminders,
            entity: "Reminder",
            fetch: { try await adapter.reminder(id: $0) },
            containerName: \.listName
        )
    }

    private func makeReminderResult(_ record: MacOSReminderRecord, args: [String: Any]) -> ToolExecutionResult {
        struct Data: Codable { var reminder: ReminderDTO }
        return makeSuccessResult(toolName: Self.name, args: args, data: Data(reminder: ReminderDTO(record, timeZone: timeZone)))
    }

    private func handleCreateReminder(args: [String: Any], rule: MacOSIntegrationRule) async throws -> ToolExecutionResult {
        let title = try MacOSIntegrationArgumentParser.requiredNonBlankString(args, "title")
        let dueDate = try MacOSIntegrationArgumentParser.trimmedOptional(args, "due_date")
            .map { try MacOSIntegrationArgumentParser.parseDate($0, key: "due_date", timeZone: timeZone) }
        let requestedList = MacOSIntegrationArgumentParser.trimmedOptional(args, "list_name")
        try await verifyReminderCreateScope(requestedList: requestedList, rule: rule)
        let priority = try MacOSIntegrationArgumentParser.parseOptionalPriority(args)
        let created = try await adapter.createReminder(MacOSReminderDraft(
            title: title, listName: requestedList, dueDate: dueDate,
            priority: priority, notes: optionalString(args, "notes")))
        return makeReminderResult(created, args: args)
    }

    private func handleCompleteReminder(args: [String: Any], rule: MacOSIntegrationRule) async throws -> ToolExecutionResult {
        let id = try MacOSIntegrationArgumentParser.requiredNonBlankString(args, "id")
        let completed = try MacOSIntegrationArgumentParser.parseOptionalBool(args, "completed") ?? true
        try await verifyExistingReminderWriteScope(id: id, destinationList: nil, rule: rule)
        let updated = try await adapter.completeReminder(id: id, completed: completed)
        return makeReminderResult(updated, args: args)
    }

    private func handleUpdateReminder(args: [String: Any], rule: MacOSIntegrationRule) async throws -> ToolExecutionResult {
        let id = try MacOSIntegrationArgumentParser.requiredNonBlankString(args, "id")
        let destinationList = MacOSIntegrationArgumentParser.trimmedOptional(args, "list_name")
        try await verifyExistingReminderWriteScope(id: id, destinationList: destinationList, rule: rule)
        let title = try MacOSIntegrationArgumentParser.parseOptionalNonBlankTitle(args)
        let rawDue = optionalString(args, "due_date")
        let clearDueDate = rawDue != nil && rawDue!.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let dueDate = clearDueDate
            ? nil
            : try rawDue.map { try MacOSIntegrationArgumentParser.parseDate($0, key: "due_date", timeZone: timeZone) }
        let priority = try MacOSIntegrationArgumentParser.parseOptionalPriority(args)
        let updated = try await adapter.updateReminder(id: id, patch: MacOSReminderPatch(
            title: title, listName: destinationList, dueDate: dueDate, clearDueDate: clearDueDate,
            priority: priority, notes: optionalString(args, "notes"),
            isCompleted: try MacOSIntegrationArgumentParser.parseOptionalBool(args, "completed")))
        return makeReminderResult(updated, args: args)
    }

    private func handleDeleteReminder(args: [String: Any], rule: MacOSIntegrationRule) async throws -> ToolExecutionResult {
        try await MacOSIntegrationArgumentParser.handleDeleteItem(
            toolName: Self.name,
            args: args,
            verifyScope: { try await verifyExistingReminderWriteScope(id: $0, destinationList: nil, rule: rule) },
            delete: { try await adapter.deleteReminder(id: $0) }
        )
    }

    func handle(context: ToolExecutionContext, args: [String: Any]) async -> ToolExecutionResult {
        await MacOSIntegrationArgumentParser.executeIntegration(
            toolName: Self.name, args: args, context: context, integration: .reminders
        ) { action in
            let rule = context.macOSPolicy.reminders
            switch action {
            case "list_lists":
                return try await handleListLists(args: args, rule: rule)
            case "list_reminders":
                return try await handleReadReminders(args: args, rule: rule, searchQuery: nil)
            case "search_reminders":
                let query = try MacOSIntegrationArgumentParser.requiredNonBlankString(args, "query")
                return try await handleReadReminders(args: args, rule: rule, searchQuery: query)
            case "create_reminder":
                return try await handleCreateReminder(args: args, rule: rule)
            case "complete_reminder":
                return try await handleCompleteReminder(args: args, rule: rule)
            case "update_reminder":
                return try await handleUpdateReminder(args: args, rule: rule)
            case "delete_reminder":
                return try await handleDeleteReminder(args: args, rule: rule)
            default:
                throw MacOSIntegrationArgumentParser.invalidActionError(
                    for: .reminders, policy: context.macOSPolicy)
            }
        }
    }

    private struct ReminderDTO: Codable {
        var id: String
        var title: String
        var list_name: String
        var completed: Bool
        var due_date: String?
        var completion_date: String?
        var priority: Int
        var notes: String?

        init(_ record: MacOSReminderRecord, timeZone: TimeZone) {
            self.id = record.id
            self.title = record.title
            self.list_name = record.listName
            self.completed = record.isCompleted
            self.due_date = record.dueDate.map { MacOSIntegrationArgumentParser.formatISO8601($0, timeZone: timeZone) }
            self.completion_date = record.completionDate.map { MacOSIntegrationArgumentParser.formatISO8601($0, timeZone: timeZone) }
            self.priority = record.priority
            self.notes = record.notes
        }
    }
}

// MARK: - macos_contacts (Read-Only)

nonisolated struct MacOSContactsTool: ToolHandler {
    static let name = TN.macOSContacts
    static let category: ToolCategory = .macOS
    static let excludedInMeetings = true
    static let blockedInDefaultStorage = false

    static let schema: ToolSchema = makeSchema(actions: MacOSPermissionService.contactsActions)

    let adapter: any MacOSContactsAdapter

    init(adapter: any MacOSContactsAdapter = InertMacOSContactsAdapter()) {
        self.adapter = adapter
    }

    static func makeInstance(dependencies: ToolHandlerDependencies) -> Self {
        Self(adapter: dependencies.macOSAdapters.contacts)
    }

    static func buildSchema(policy: MacOSIntegrationPolicy, humanPresent: Bool) -> ToolSchema? {
        let actions = MacOSPermissionService.allowedActions(
            for: .contacts, policy: policy, humanPresent: humanPresent)
        guard !actions.isEmpty else { return nil }
        return makeSchema(actions: actions)
    }

    private static func makeSchema(actions: [String]) -> ToolSchema {
        let actionSet = Set(actions)
        var properties: [String: JSONSchemaProperty] = [
            "action": JS.string("Contacts read action to perform.", enumValues: actions),
        ]
        if actionSet.contains("search_contacts") {
            properties["query"] = JS.string(
                "Case-insensitive text filter for search_contacts (name, email, phone, organization, or birthday).")
        }
        if actionSet.contains("get_contact") {
            properties["id"] = JS.string("Contact identifier (required for get_contact).")
        }
        if actionSet.contains("search_contacts") || actionSet.contains("list_groups") {
            properties["limit"] = JS.integer(
                "Maximum items returned.",
                minimum: 1, maximum: MacOSIntegrationConstants.maxLimit)
        }
        return ToolSchema(
            name: TN.macOSContacts,
            description: "Read macOS Contacts records and groups.",
            parameters: JS.object(properties: properties, required: ["action"])
        )
    }

    func handle(context: ToolExecutionContext, args: [String: Any]) async -> ToolExecutionResult {
        await MacOSIntegrationArgumentParser.executeIntegration(
            toolName: Self.name, args: args, context: context, integration: .contacts
        ) { action in
            switch action {
                case "search_contacts":
                    let (limit, clamped) = try MacOSIntegrationArgumentParser.parseLimit(args)
                    let query = try MacOSIntegrationArgumentParser.requiredNonBlankString(args, "query")
                    let all = try await adapter.searchContacts(query: query)
                    let (shown, total, meta) = MacOSIntegrationArgumentParser.slice(all, limit: limit, wasClamped: clamped)
                    struct Data: Codable {
                        var contacts: [ContactSummaryDTO]
                        var total: Int
                    }
                    return makeSuccessResult(
                        toolName: Self.name, args: args,
                        data: Data(contacts: shown.map(ContactSummaryDTO.init), total: total),
                        meta: meta
                    )

                case "get_contact":
                    let id = try MacOSIntegrationArgumentParser.requiredNonBlankString(args, "id")
                    guard let contact = try await adapter.getContact(id: id) else {
                        throw MacOSAdapterError.notFound(entity: "Contact", id: id)
                    }
                    struct Data: Codable { var contact: ContactDetailDTO }
                    return makeSuccessResult(toolName: Self.name, args: args, data: Data(contact: ContactDetailDTO(contact)))

                case "list_groups":
                    let (limit, clamped) = try MacOSIntegrationArgumentParser.parseLimit(args)
                    let all = try await adapter.listGroups()
                    let (shown, total, meta) = MacOSIntegrationArgumentParser.slice(all, limit: limit, wasClamped: clamped)
                    struct Data: Codable {
                        var groups: [MacOSContactGroupInfo]
                        var total: Int
                    }
                    return makeSuccessResult(toolName: Self.name, args: args, data: Data(groups: shown, total: total), meta: meta)

                default:
                    throw MacOSIntegrationArgumentParser.invalidActionError(
                        for: .contacts, policy: context.macOSPolicy)
                }
        }
    }

    private struct ContactSummaryDTO: Codable {
        var id: String
        var full_name: String
        var emails: [String]
        var phones: [String]
        var organization: String?
        var birthday: String?

        init(_ record: MacOSContactSummary) {
            self.id = record.id
            self.full_name = record.fullName
            self.emails = record.emails
            self.phones = record.phones
            self.organization = record.organization
            self.birthday = record.birthday
        }
    }

    private struct ContactDetailDTO: Codable {
        var id: String
        var given_name: String
        var family_name: String
        var full_name: String
        var nickname: String?
        var organization: String?
        var job_title: String?
        var emails: [String]
        var phones: [String]
        var birthday: String?
        var postal_addresses: [String]
        var urls: [String]

        init(_ record: MacOSContactDetail) {
            self.id = record.id
            self.given_name = record.givenName
            self.family_name = record.familyName
            self.full_name = record.fullName
            self.nickname = record.nickname
            self.organization = record.organization
            self.job_title = record.jobTitle
            self.emails = record.emails
            self.phones = record.phones
            self.birthday = record.birthday
            self.postal_addresses = record.postalAddresses
            self.urls = record.urls
        }
    }
}
