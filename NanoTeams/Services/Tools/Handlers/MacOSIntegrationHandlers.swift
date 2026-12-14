import Foundation

private typealias TN = ToolNames
private typealias JS = JSONSchema

// MARK: - Shared Helpers

/// Parses relative windows (`today`, `next_7_days`) and ISO-8601 date/time strings in local time,
/// plus clamps unified output limits (`default = 50, max = 200`).
nonisolated enum MacOSIntegrationArgumentParser {

    static func parseLimit(_ args: [String: Any]) throws -> (limit: Int, wasClamped: Bool) {
        guard let rawObj = args["limit"], !(rawObj is NSNull) else {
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
        guard let rawObj = args["priority"], !(rawObj is NSNull) else { return nil }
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

// MARK: - macos_calendar

nonisolated struct MacOSCalendarTool: ToolHandler {
    static let name = TN.macOSCalendar
    static let category: ToolCategory = .macOS
    static let excludedInMeetings = true
    static let blockedInDefaultStorage = false

    static let schema: ToolSchema = makeSchema(
        actions: MacOSPermissionService.calendarActions,
        calendarScopeNote: nil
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

    static func makeInstance(dependencies: ToolHandlerDependencies) -> Self {
        Self(adapter: dependencies.macOSAdapters.calendar)
    }

    /// Dynamically narrows `action.enumValues` to actions permitted by `policy` and `humanPresent`.
    /// Returns `nil` when no action can execute in this pass.
    static func buildSchema(policy: MacOSIntegrationPolicy, humanPresent: Bool) -> ToolSchema? {
        let actions = MacOSPermissionService.allowedActions(
            for: .calendar, policy: policy, humanPresent: humanPresent)
        guard !actions.isEmpty else { return nil }
        let allowlist = MacOSPermissionService.allowlistSummary(for: .calendar, rule: policy.calendar)
        return makeSchema(actions: actions, calendarScopeNote: "Allowed scope: \(allowlist).")
    }

    private static func makeSchema(actions: [String], calendarScopeNote: String?) -> ToolSchema {
        let actionSet = Set(actions)
        let hasRead = actionSet.contains("list_calendars")
            || actionSet.contains("list_events")
            || actionSet.contains("search_events")
        let hasListOrSearch = actionSet.contains("list_events") || actionSet.contains("search_events")
        let hasSearch = actionSet.contains("search_events")
        let hasCreate = actionSet.contains("create_event")
        let hasUpdate = actionSet.contains("update_event")
        let hasDelete = actionSet.contains("delete_event")
        let hasCreateOrUpdate = hasCreate || hasUpdate
        let hasAnyWrite = hasCreateOrUpdate || hasDelete

        let description = hasAnyWrite
            ? "Manage macOS Calendar events."
            : "Read macOS Calendar events."

        var properties: [String: JSONSchemaProperty] = [
            "action": JS.string("Calendar action to perform.", enumValues: actions),
        ]

        let idActions = ["update_event", "delete_event"].filter { actionSet.contains($0) }
        if !idActions.isEmpty {
            properties["id"] = JS.string("Event identifier (required for \(idActions.joined(separator: ", "))).")
        }

        if hasCreateOrUpdate {
            let titleDesc: String
            if hasCreate && hasUpdate {
                titleDesc = "Event title (required for create_event; optional for update_event)."
            } else if hasCreate {
                titleDesc = "Event title (required for create_event)."
            } else {
                titleDesc = "Updated event title for update_event."
            }
            properties["title"] = JS.string(titleDesc)
        }

        if hasListOrSearch || hasCreateOrUpdate {
            let baseCalendarDesc: String
            if hasListOrSearch && hasCreateOrUpdate {
                baseCalendarDesc = "Calendar display name filter or target calendar."
            } else if hasListOrSearch {
                baseCalendarDesc = "Calendar display name filter."
            } else {
                baseCalendarDesc = "Target calendar display name."
            }
            let calendarNameDescription = [baseCalendarDesc, calendarScopeNote]
                .compactMap { $0 }
                .joined(separator: " ")
            properties["calendar_name"] = JS.string(calendarNameDescription)
            properties["start"] = JS.string("Start ISO-8601 date or datetime (local timezone when offset omitted).")
            properties["end"] = JS.string("End ISO-8601 date or datetime (local timezone when offset omitted).")
        }

        if hasListOrSearch {
            let windowActions = ["list_events", "search_events"].filter { actionSet.contains($0) }
            properties["window"] = JS.string(
                "Relative date window for \(windowActions.joined(separator: " / ")).",
                enumValues: [
                    MacOSIntegrationConstants.windowToday,
                    MacOSIntegrationConstants.windowNext7Days,
                ]
            )
        }

        if hasCreateOrUpdate {
            properties["all_day"] = JS.boolean("Whether the event spans whole local calendar days.")
            properties["location"] = JS.string("Optional location text stored on the event.")
            properties["notes"] = JS.string("Optional body text stored on the event.")
            properties["url"] = JS.string("Optional URL string attached to the event.")
        }

        if hasSearch {
            properties["query"] = JS.string("Case-insensitive text filter for search_events.")
        }

        if hasRead {
            properties["limit"] = JS.integer(
                "Maximum items returned.",
                minimum: 1, maximum: MacOSIntegrationConstants.maxLimit)
        }

        return ToolSchema(
            name: TN.macOSCalendar,
            description: description,
            parameters: JS.object(properties: properties, required: ["action"])
        )
    }

    func handle(context: ToolExecutionContext, args: [String: Any]) async -> ToolExecutionResult {
        guard context.isAutovisorStep else {
            return MacOSIntegrationArgumentParser.notAutovisorError(toolName: Self.name, args: args)
        }
        return await ToolErrorHandler.execute(toolName: Self.name, args: args) {
            do {
                let action = try MacOSIntegrationArgumentParser.requiredAction(args)
                try MacOSIntegrationArgumentParser.verifyActionEnabled(
                    integration: .calendar, action: action, policy: context.macOSPolicy)
                let rule = context.macOSPolicy.calendar
                switch action {
                case "list_calendars":
                    let (limit, clamped) = try MacOSIntegrationArgumentParser.parseLimit(args)
                    let all = try await adapter.listCalendars()
                    let filtered = rule.allowlistScope == .selectedOnly
                        ? all.filter { rule.allowsContainer($0.title) }
                        : all
                    let (shown, total, meta) = MacOSIntegrationArgumentParser.slice(filtered, limit: limit, wasClamped: clamped)
                    struct Data: Codable { var calendars: [MacOSCalendarInfo]; var total: Int }
                    return makeSuccessResult(toolName: Self.name, args: args, data: Data(calendars: shown, total: total), meta: meta)

                case "list_events":
                    let (limit, clamped) = try MacOSIntegrationArgumentParser.parseLimit(args)
                    let requested = MacOSIntegrationArgumentParser.trimmedOptional(args, "calendar_name")
                    let containers = try MacOSIntegrationArgumentParser.effectiveReadContainers(
                        requestedName: requested, rule: rule, integration: .calendar)
                    if let containers, containers.isEmpty {
                        struct EmptyData: Codable { var events: [EventDTO]; var total: Int }
                        return makeSuccessResult(toolName: Self.name, args: args, data: EmptyData(events: [], total: 0))
                    }
                    let range = try MacOSIntegrationArgumentParser.resolveDateRange(
                        window: optionalString(args, "window"),
                        startRaw: optionalString(args, "start"),
                        endRaw: optionalString(args, "end"),
                        now: nowProvider(),
                        timeZone: timeZone
                    )
                    let events = try await adapter.listEvents(start: range.start, end: range.end, calendarNames: containers)
                    let (shown, total, meta) = MacOSIntegrationArgumentParser.slice(events, limit: limit, wasClamped: clamped)
                    struct Data: Codable { var events: [EventDTO]; var total: Int }
                    return makeSuccessResult(
                        toolName: Self.name, args: args,
                        data: Data(events: shown.map { EventDTO($0, timeZone: timeZone) }, total: total),
                        meta: meta
                    )

                case "search_events":
                    let (limit, clamped) = try MacOSIntegrationArgumentParser.parseLimit(args)
                    let query = try MacOSIntegrationArgumentParser.requiredNonBlankString(args, "query")
                    let requested = MacOSIntegrationArgumentParser.trimmedOptional(args, "calendar_name")
                    let containers = try MacOSIntegrationArgumentParser.effectiveReadContainers(
                        requestedName: requested, rule: rule, integration: .calendar)
                    if let containers, containers.isEmpty {
                        struct EmptyData: Codable { var events: [EventDTO]; var total: Int }
                        return makeSuccessResult(toolName: Self.name, args: args, data: EmptyData(events: [], total: 0))
                    }
                    let range = try MacOSIntegrationArgumentParser.resolveDateRange(
                        window: optionalString(args, "window"),
                        startRaw: optionalString(args, "start"),
                        endRaw: optionalString(args, "end"),
                        now: nowProvider(),
                        timeZone: timeZone
                    )
                    let events = try await adapter.searchEvents(query: query, start: range.start, end: range.end, calendarNames: containers)
                    let (shown, total, meta) = MacOSIntegrationArgumentParser.slice(events, limit: limit, wasClamped: clamped)
                    struct Data: Codable { var events: [EventDTO]; var total: Int }
                    return makeSuccessResult(
                        toolName: Self.name, args: args,
                        data: Data(events: shown.map { EventDTO($0, timeZone: timeZone) }, total: total),
                        meta: meta
                    )

                case "create_event":
                    let title = try MacOSIntegrationArgumentParser.requiredNonBlankString(args, "title")
                    let startRaw = try requiredString(args, "start")
                    let startDate = try MacOSIntegrationArgumentParser.parseDate(startRaw, key: "start", timeZone: timeZone)
                    let isAllDay = try MacOSIntegrationArgumentParser.parseOptionalBool(args, "all_day") ?? false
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
                    let validURL = try MacOSIntegrationArgumentParser.parseOptionalURLString(args, allowEmptyToClear: false)
                    let requestedCal = MacOSIntegrationArgumentParser.trimmedOptional(args, "calendar_name")
                    if rule.allowlistScope == .selectedOnly {
                        let resolvedCal: String?
                        if let requestedCal {
                            resolvedCal = requestedCal
                        } else {
                            resolvedCal = await adapter.defaultCalendarName()
                        }
                        guard let resolvedCal else {
                            throw MacOSIntegrationDenyError(message: "Specify an allowed calendar_name when Calendar allowlist is restricted.")
                        }
                        try MacOSIntegrationArgumentParser.verifyWriteContainer(resolvedCal, rule: rule, integration: .calendar)
                    }
                    let draft = MacOSEventDraft(
                        title: title,
                        calendarName: requestedCal,
                        startDate: startDate,
                        endDate: endDate,
                        isAllDay: isAllDay,
                        location: optionalString(args, "location"),
                        notes: optionalString(args, "notes"),
                        url: validURL
                    )
                    let created = try await adapter.createEvent(draft)
                    struct Data: Codable { var event: EventDTO }
                    return makeSuccessResult(toolName: Self.name, args: args, data: Data(event: EventDTO(created, timeZone: timeZone)))

                case "update_event":
                    let id = try MacOSIntegrationArgumentParser.requiredNonBlankString(args, "id")
                    if rule.allowlistScope == .selectedOnly {
                        guard let existing = try await adapter.event(id: id) else {
                            throw MacOSAdapterError.notFound(entity: "Calendar event", id: id)
                        }
                        try MacOSIntegrationArgumentParser.verifyWriteContainer(existing.calendarName, rule: rule, integration: .calendar)
                        if let destCal = MacOSIntegrationArgumentParser.trimmedOptional(args, "calendar_name") {
                            try MacOSIntegrationArgumentParser.verifyWriteContainer(destCal, rule: rule, integration: .calendar)
                        }
                    }
                    let title = try MacOSIntegrationArgumentParser.parseOptionalNonBlankTitle(args)
                    let validURL = try MacOSIntegrationArgumentParser.parseOptionalURLString(args, allowEmptyToClear: true)
                    let isAllDay = try MacOSIntegrationArgumentParser.parseOptionalBool(args, "all_day")
                    let startDate = try MacOSIntegrationArgumentParser.trimmedOptional(args, "start")
                        .map { try MacOSIntegrationArgumentParser.parseDate($0, key: "start", timeZone: timeZone) }
                    let endDate = try MacOSIntegrationArgumentParser.trimmedOptional(args, "end")
                        .map { raw in
                            isAllDay == true
                                ? try MacOSIntegrationArgumentParser.parseEndDate(raw, key: "end", timeZone: timeZone)
                                : try MacOSIntegrationArgumentParser.parseDate(raw, key: "end", timeZone: timeZone)
                        }
                    if let startDate, let endDate, endDate < startDate {
                        throw MacOSAdapterError.invalidDateRange
                    }
                    let patch = MacOSEventPatch(
                        title: title,
                        calendarName: MacOSIntegrationArgumentParser.trimmedOptional(args, "calendar_name"),
                        startDate: startDate,
                        endDate: endDate,
                        isAllDay: isAllDay,
                        location: optionalString(args, "location"),
                        notes: optionalString(args, "notes"),
                        url: validURL
                    )
                    let updated = try await adapter.updateEvent(id: id, patch: patch)
                    struct Data: Codable { var event: EventDTO }
                    return makeSuccessResult(toolName: Self.name, args: args, data: Data(event: EventDTO(updated, timeZone: timeZone)))

                case "delete_event":
                    let id = try MacOSIntegrationArgumentParser.requiredNonBlankString(args, "id")
                    if rule.allowlistScope == .selectedOnly {
                        guard let existing = try await adapter.event(id: id) else {
                            throw MacOSAdapterError.notFound(entity: "Calendar event", id: id)
                        }
                        try MacOSIntegrationArgumentParser.verifyWriteContainer(existing.calendarName, rule: rule, integration: .calendar)
                    }
                    try await adapter.deleteEvent(id: id)
                    struct Data: Codable { var deleted: Bool; var id: String }
                    return makeSuccessResult(toolName: Self.name, args: args, data: Data(deleted: true, id: id))

                default:
                    let validActions = MacOSIntegrationArgumentParser.fallbackValidActions(
                        for: .calendar, policy: context.macOSPolicy)
                    throw ToolArgumentError.invalidValue(
                        key: "action",
                        detail: "expected one of: \(validActions.joined(separator: ", "))"
                    )
                }
            } catch let error as MacOSIntegrationDenyError {
                return makeErrorResult(toolName: Self.name, args: args, code: .macOSDenied, message: error.message)
            } catch let error as MacOSAdapterError {
                return makeErrorResult(toolName: Self.name, args: args, code: error.errorCode, message: error.message)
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

nonisolated struct MacOSRemindersTool: ToolHandler {
    static let name = TN.macOSReminders
    static let category: ToolCategory = .macOS
    static let excludedInMeetings = true
    static let blockedInDefaultStorage = false

    static let schema: ToolSchema = makeSchema(
        actions: MacOSPermissionService.remindersActions,
        listScopeNote: nil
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

    static func makeInstance(dependencies: ToolHandlerDependencies) -> Self {
        Self(adapter: dependencies.macOSAdapters.reminders)
    }

    static func buildSchema(policy: MacOSIntegrationPolicy, humanPresent: Bool) -> ToolSchema? {
        let actions = MacOSPermissionService.allowedActions(
            for: .reminders, policy: policy, humanPresent: humanPresent)
        guard !actions.isEmpty else { return nil }
        let allowlist = MacOSPermissionService.allowlistSummary(for: .reminders, rule: policy.reminders)
        return makeSchema(actions: actions, listScopeNote: "Allowed scope: \(allowlist).")
    }

    private static func makeSchema(actions: [String], listScopeNote: String?) -> ToolSchema {
        let actionSet = Set(actions)
        let hasRead = actionSet.contains("list_lists")
            || actionSet.contains("list_reminders")
            || actionSet.contains("search_reminders")
        let hasListReminders = actionSet.contains("list_reminders")
        let hasSearchReminders = actionSet.contains("search_reminders")
        let hasListOrSearch = hasListReminders || hasSearchReminders
        let hasCreate = actionSet.contains("create_reminder")
        let hasComplete = actionSet.contains("complete_reminder")
        let hasUpdate = actionSet.contains("update_reminder")
        let hasDelete = actionSet.contains("delete_reminder")
        let hasCreateOrUpdate = hasCreate || hasUpdate
        let hasAnyWrite = hasCreateOrUpdate || hasComplete || hasDelete

        let description = hasAnyWrite
            ? "Manage macOS Reminders."
            : "Read macOS Reminders."

        var properties: [String: JSONSchemaProperty] = [
            "action": JS.string("Reminders action to perform.", enumValues: actions),
        ]

        let idActions = ["complete_reminder", "update_reminder", "delete_reminder"]
            .filter { actionSet.contains($0) }
        if !idActions.isEmpty {
            properties["id"] = JS.string("Reminder identifier (required for \(idActions.joined(separator: ", "))).")
        }

        if hasCreateOrUpdate {
            let titleDesc: String
            if hasCreate && hasUpdate {
                titleDesc = "Reminder title (required for create_reminder; optional for update_reminder)."
            } else if hasCreate {
                titleDesc = "Reminder title (required for create_reminder)."
            } else {
                titleDesc = "Updated reminder title for update_reminder."
            }
            properties["title"] = JS.string(titleDesc)
        }

        if hasListOrSearch || hasCreateOrUpdate {
            let baseListDesc: String
            if hasListOrSearch && hasCreateOrUpdate {
                baseListDesc = "Reminder list display name filter or target list."
            } else if hasListOrSearch {
                baseListDesc = "Reminder list display name filter."
            } else {
                baseListDesc = "Target reminder list display name."
            }
            let listNameDescription = [baseListDesc, listScopeNote]
                .compactMap { $0 }
                .joined(separator: " ")
            properties["list_name"] = JS.string(listNameDescription)
        }

        if hasListOrSearch {
            let readItemActions = ["list_reminders", "search_reminders"].filter { actionSet.contains($0) }
            properties["include_completed"] = JS.boolean(
                "Include completed reminders in \(readItemActions.joined(separator: " / ")).")
        }

        let completedActions = ["complete_reminder", "update_reminder"].filter { actionSet.contains($0) }
        if !completedActions.isEmpty {
            properties["completed"] = JS.boolean(
                "Completion state for \(completedActions.joined(separator: " / ")).")
        }

        if hasListReminders {
            properties["window"] = JS.string(
                "Optional relative due-date window for list_reminders.",
                enumValues: [
                    MacOSIntegrationConstants.windowToday,
                    MacOSIntegrationConstants.windowNext7Days,
                ]
            )
        }

        if hasCreateOrUpdate {
            let dueDesc = hasUpdate
                ? "Due date/time in ISO-8601 format (empty string clears due date on update_reminder)."
                : "Due date/time in ISO-8601 format."
            properties["due_date"] = JS.string(dueDesc)
            properties["priority"] = JS.integer(
                "Priority 0 (none) to 9 (1 = high, 5 = medium, 9 = low).",
                minimum: 0, maximum: 9)
            properties["notes"] = JS.string("Optional body text stored on the reminder.")
        }

        if hasSearchReminders {
            properties["query"] = JS.string("Case-insensitive text filter for search_reminders.")
        }

        if hasRead {
            properties["limit"] = JS.integer(
                "Maximum items returned.",
                minimum: 1, maximum: MacOSIntegrationConstants.maxLimit)
        }

        return ToolSchema(
            name: TN.macOSReminders,
            description: description,
            parameters: JS.object(properties: properties, required: ["action"])
        )
    }

    func handle(context: ToolExecutionContext, args: [String: Any]) async -> ToolExecutionResult {
        guard context.isAutovisorStep else {
            return MacOSIntegrationArgumentParser.notAutovisorError(toolName: Self.name, args: args)
        }
        return await ToolErrorHandler.execute(toolName: Self.name, args: args) {
            do {
                let action = try MacOSIntegrationArgumentParser.requiredAction(args)
                try MacOSIntegrationArgumentParser.verifyActionEnabled(
                    integration: .reminders, action: action, policy: context.macOSPolicy)
                let rule = context.macOSPolicy.reminders
                switch action {
                case "list_lists":
                    let (limit, clamped) = try MacOSIntegrationArgumentParser.parseLimit(args)
                    let all = try await adapter.listLists()
                    let filtered = rule.allowlistScope == .selectedOnly
                        ? all.filter { rule.allowsContainer($0.title) }
                        : all
                    let (shown, total, meta) = MacOSIntegrationArgumentParser.slice(filtered, limit: limit, wasClamped: clamped)
                    struct Data: Codable { var lists: [MacOSReminderListInfo]; var total: Int }
                    return makeSuccessResult(toolName: Self.name, args: args, data: Data(lists: shown, total: total), meta: meta)

                case "list_reminders":
                    let (limit, clamped) = try MacOSIntegrationArgumentParser.parseLimit(args)
                    let includeCompleted = try MacOSIntegrationArgumentParser.parseOptionalBool(args, "include_completed") ?? false
                    let requested = MacOSIntegrationArgumentParser.trimmedOptional(args, "list_name")
                    let containers = try MacOSIntegrationArgumentParser.effectiveReadContainers(
                        requestedName: requested, rule: rule, integration: .reminders)
                    if let containers, containers.isEmpty {
                        struct EmptyData: Codable { var reminders: [ReminderDTO]; var total: Int }
                        return makeSuccessResult(toolName: Self.name, args: args, data: EmptyData(reminders: [], total: 0))
                    }
                    let dueRange: (start: Date, end: Date)?
                    if let window = MacOSIntegrationArgumentParser.trimmedOptional(args, "window") {
                        dueRange = try MacOSIntegrationArgumentParser.relativeWindow(window, now: nowProvider(), timeZone: timeZone)
                    } else {
                        dueRange = nil
                    }
                    let items = try await adapter.listReminders(
                        listNames: containers,
                        includeCompleted: includeCompleted,
                        dueStart: dueRange?.start,
                        dueEnd: dueRange?.end
                    )
                    let (shown, total, meta) = MacOSIntegrationArgumentParser.slice(items, limit: limit, wasClamped: clamped)
                    struct Data: Codable { var reminders: [ReminderDTO]; var total: Int }
                    return makeSuccessResult(
                        toolName: Self.name, args: args,
                        data: Data(reminders: shown.map { ReminderDTO($0, timeZone: timeZone) }, total: total),
                        meta: meta
                    )

                case "search_reminders":
                    let (limit, clamped) = try MacOSIntegrationArgumentParser.parseLimit(args)
                    let query = try MacOSIntegrationArgumentParser.requiredNonBlankString(args, "query")
                    let includeCompleted = try MacOSIntegrationArgumentParser.parseOptionalBool(args, "include_completed") ?? false
                    let requested = MacOSIntegrationArgumentParser.trimmedOptional(args, "list_name")
                    let containers = try MacOSIntegrationArgumentParser.effectiveReadContainers(
                        requestedName: requested, rule: rule, integration: .reminders)
                    if let containers, containers.isEmpty {
                        struct EmptyData: Codable { var reminders: [ReminderDTO]; var total: Int }
                        return makeSuccessResult(toolName: Self.name, args: args, data: EmptyData(reminders: [], total: 0))
                    }
                    let items = try await adapter.searchReminders(query: query, listNames: containers, includeCompleted: includeCompleted)
                    let (shown, total, meta) = MacOSIntegrationArgumentParser.slice(items, limit: limit, wasClamped: clamped)
                    struct Data: Codable { var reminders: [ReminderDTO]; var total: Int }
                    return makeSuccessResult(
                        toolName: Self.name, args: args,
                        data: Data(reminders: shown.map { ReminderDTO($0, timeZone: timeZone) }, total: total),
                        meta: meta
                    )

                case "create_reminder":
                    let title = try MacOSIntegrationArgumentParser.requiredNonBlankString(args, "title")
                    let dueDate = try MacOSIntegrationArgumentParser.trimmedOptional(args, "due_date")
                        .map { try MacOSIntegrationArgumentParser.parseDate($0, key: "due_date", timeZone: timeZone) }
                    let requestedList = MacOSIntegrationArgumentParser.trimmedOptional(args, "list_name")
                    if rule.allowlistScope == .selectedOnly {
                        let resolvedList: String?
                        if let requestedList {
                            resolvedList = requestedList
                        } else {
                            resolvedList = await adapter.defaultListName()
                        }
                        guard let resolvedList else {
                            throw MacOSIntegrationDenyError(message: "Specify an allowed list_name when Reminders allowlist is restricted.")
                        }
                        try MacOSIntegrationArgumentParser.verifyWriteContainer(resolvedList, rule: rule, integration: .reminders)
                    }
                    let priority = try MacOSIntegrationArgumentParser.parseOptionalPriority(args)
                    let created = try await adapter.createReminder(
                        MacOSReminderDraft(
                            title: title,
                            listName: requestedList,
                            dueDate: dueDate,
                            priority: priority,
                            notes: optionalString(args, "notes")
                        )
                    )
                    struct Data: Codable { var reminder: ReminderDTO }
                    return makeSuccessResult(toolName: Self.name, args: args, data: Data(reminder: ReminderDTO(created, timeZone: timeZone)))

                case "complete_reminder":
                    let id = try MacOSIntegrationArgumentParser.requiredNonBlankString(args, "id")
                    let completed = try MacOSIntegrationArgumentParser.parseOptionalBool(args, "completed") ?? true
                    if rule.allowlistScope == .selectedOnly {
                        guard let existing = try await adapter.reminder(id: id) else {
                            throw MacOSAdapterError.notFound(entity: "Reminder", id: id)
                        }
                        try MacOSIntegrationArgumentParser.verifyWriteContainer(existing.listName, rule: rule, integration: .reminders)
                    }
                    let updated = try await adapter.completeReminder(id: id, completed: completed)
                    struct Data: Codable { var reminder: ReminderDTO }
                    return makeSuccessResult(toolName: Self.name, args: args, data: Data(reminder: ReminderDTO(updated, timeZone: timeZone)))

                case "update_reminder":
                    let id = try MacOSIntegrationArgumentParser.requiredNonBlankString(args, "id")
                    if rule.allowlistScope == .selectedOnly {
                        guard let existing = try await adapter.reminder(id: id) else {
                            throw MacOSAdapterError.notFound(entity: "Reminder", id: id)
                        }
                        try MacOSIntegrationArgumentParser.verifyWriteContainer(existing.listName, rule: rule, integration: .reminders)
                        if let destList = MacOSIntegrationArgumentParser.trimmedOptional(args, "list_name") {
                            try MacOSIntegrationArgumentParser.verifyWriteContainer(destList, rule: rule, integration: .reminders)
                        }
                    }
                    let title = try MacOSIntegrationArgumentParser.parseOptionalNonBlankTitle(args)
                    let rawDue = optionalString(args, "due_date")
                    let clearDueDate = rawDue != nil && rawDue!.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    let dueDate = clearDueDate
                        ? nil
                        : try rawDue.map { try MacOSIntegrationArgumentParser.parseDate($0, key: "due_date", timeZone: timeZone) }
                    let priority = try MacOSIntegrationArgumentParser.parseOptionalPriority(args)
                    let patch = MacOSReminderPatch(
                        title: title,
                        listName: MacOSIntegrationArgumentParser.trimmedOptional(args, "list_name"),
                        dueDate: dueDate,
                        clearDueDate: clearDueDate,
                        priority: priority,
                        notes: optionalString(args, "notes"),
                        isCompleted: try MacOSIntegrationArgumentParser.parseOptionalBool(args, "completed")
                    )
                    let updated = try await adapter.updateReminder(id: id, patch: patch)
                    struct Data: Codable { var reminder: ReminderDTO }
                    return makeSuccessResult(toolName: Self.name, args: args, data: Data(reminder: ReminderDTO(updated, timeZone: timeZone)))

                case "delete_reminder":
                    let id = try MacOSIntegrationArgumentParser.requiredNonBlankString(args, "id")
                    if rule.allowlistScope == .selectedOnly {
                        guard let existing = try await adapter.reminder(id: id) else {
                            throw MacOSAdapterError.notFound(entity: "Reminder", id: id)
                        }
                        try MacOSIntegrationArgumentParser.verifyWriteContainer(existing.listName, rule: rule, integration: .reminders)
                    }
                    try await adapter.deleteReminder(id: id)
                    struct Data: Codable { var deleted: Bool; var id: String }
                    return makeSuccessResult(toolName: Self.name, args: args, data: Data(deleted: true, id: id))

                default:
                    let validActions = MacOSIntegrationArgumentParser.fallbackValidActions(
                        for: .reminders, policy: context.macOSPolicy)
                    throw ToolArgumentError.invalidValue(
                        key: "action",
                        detail: "expected one of: \(validActions.joined(separator: ", "))"
                    )
                }
            } catch let error as MacOSIntegrationDenyError {
                return makeErrorResult(toolName: Self.name, args: args, code: .macOSDenied, message: error.message)
            } catch let error as MacOSAdapterError {
                return makeErrorResult(toolName: Self.name, args: args, code: error.errorCode, message: error.message)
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
        guard context.isAutovisorStep else {
            return MacOSIntegrationArgumentParser.notAutovisorError(toolName: Self.name, args: args)
        }
        return await ToolErrorHandler.execute(toolName: Self.name, args: args) {
            do {
                let action = try MacOSIntegrationArgumentParser.requiredAction(args)
                try MacOSIntegrationArgumentParser.verifyActionEnabled(
                    integration: .contacts, action: action, policy: context.macOSPolicy)
                switch action {
                case "search_contacts":
                    let (limit, clamped) = try MacOSIntegrationArgumentParser.parseLimit(args)
                    let query = try MacOSIntegrationArgumentParser.requiredNonBlankString(args, "query")
                    let all = try await adapter.searchContacts(query: query)
                    let (shown, total, meta) = MacOSIntegrationArgumentParser.slice(all, limit: limit, wasClamped: clamped)
                    struct Data: Codable { var contacts: [ContactSummaryDTO]; var total: Int }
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
                    struct Data: Codable { var groups: [MacOSContactGroupInfo]; var total: Int }
                    return makeSuccessResult(toolName: Self.name, args: args, data: Data(groups: shown, total: total), meta: meta)

                default:
                    let validActions = MacOSIntegrationArgumentParser.fallbackValidActions(
                        for: .contacts, policy: context.macOSPolicy)
                    throw ToolArgumentError.invalidValue(
                        key: "action",
                        detail: "expected one of: \(validActions.joined(separator: ", "))"
                    )
                }
            } catch let error as MacOSIntegrationDenyError {
                return makeErrorResult(toolName: Self.name, args: args, code: .macOSDenied, message: error.message)
            } catch let error as MacOSAdapterError {
                return makeErrorResult(toolName: Self.name, args: args, code: error.errorCode, message: error.message)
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
