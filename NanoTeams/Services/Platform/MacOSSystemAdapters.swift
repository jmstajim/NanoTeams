import Contacts
import EventKit
import Foundation

// MARK: - Permission Status

nonisolated enum MacOSPermissionStatus: String, Codable, Hashable, Sendable {
    case notDetermined
    case authorized
    case writeOnly
    case denied
    case restricted
    case unavailable

    var displayName: String {
        switch self {
        case .notDetermined: "Not requested"
        case .authorized: "Authorized"
        case .writeOnly: "Write-only"
        case .denied: "Denied"
        case .restricted: "Restricted"
        case .unavailable: "Unavailable"
        }
    }

    var isUsableForRead: Bool { self == .authorized }
    var isUsableForWrite: Bool { self == .authorized || self == .writeOnly }
}

// MARK: - Stable English Adapter Errors

/// Stable English errors raised by native macOS system adapters.
/// Never carries `error.localizedDescription` or `String(describing: error)`.
nonisolated enum MacOSAdapterError: Error, Equatable, Sendable {
    case unavailable(integration: MacOSIntegrationKind)
    case permissionDenied(integration: MacOSIntegrationKind)
    case permissionRestricted(integration: MacOSIntegrationKind)
    case notFound(entity: String, id: String)
    case containerNotFound(kind: String, name: String)
    case readOnlyContainer(name: String)
    case invalidDateRange
    case operationFailed(operation: String)

    var message: String {
        switch self {
        case .unavailable(let integration):
            "\(integration.displayName) integration adapter is unavailable in this environment."
        case .permissionDenied(let integration):
            "\(integration.displayName) access was denied by macOS. Grant permission in System Settings > Privacy & Security."
        case .permissionRestricted(let integration):
            "\(integration.displayName) access is restricted by macOS policy."
        case .notFound(let entity, let id):
            "\(entity) with id '\(id)' was not found."
        case .containerNotFound(let kind, let name):
            "\(kind) '\(name)' was not found."
        case .readOnlyContainer(let name):
            "'\(name)' is read-only and cannot be modified."
        case .invalidDateRange:
            "End date must be on or after start date."
        case .operationFailed(let operation):
            "macOS failed to \(operation)."
        }
    }

    var errorCode: ToolErrorCode {
        switch self {
        case .permissionDenied, .permissionRestricted, .readOnlyContainer:
            .permissionDenied
        case .invalidDateRange:
            .invalidArgs
        case .unavailable, .notFound, .containerNotFound, .operationFailed:
            .commandFailed
        }
    }
}

// MARK: - Value Records

nonisolated struct MacOSCalendarInfo: Codable, Equatable, Sendable {
    var id: String
    var title: String
    var source: String
    var allowsModifications: Bool
    var isDefault: Bool

    enum CodingKeys: String, CodingKey {
        case id, title, source
        case allowsModifications = "allows_modifications"
        case isDefault = "is_default"
    }
}

nonisolated struct MacOSEventRecord: Equatable, Sendable {
    var id: String
    var title: String
    var calendarName: String
    var startDate: Date
    var endDate: Date
    var isAllDay: Bool
    var location: String?
    var notes: String?
    var url: String?
}

nonisolated struct MacOSEventDraft: Equatable, Sendable {
    var title: String
    var calendarName: String?
    var startDate: Date
    var endDate: Date
    var isAllDay: Bool
    var location: String?
    var notes: String?
    var url: String?
}

nonisolated struct MacOSEventPatch: Equatable, Sendable {
    var title: String?
    var calendarName: String?
    var startDate: Date?
    var endDate: Date?
    var isAllDay: Bool?
    var location: String?
    var notes: String?
    var url: String?
}

nonisolated struct MacOSReminderListInfo: Codable, Equatable, Sendable {
    var id: String
    var title: String
    var source: String
    var allowsModifications: Bool
    var isDefault: Bool

    enum CodingKeys: String, CodingKey {
        case id, title, source
        case allowsModifications = "allows_modifications"
        case isDefault = "is_default"
    }
}

nonisolated struct MacOSReminderRecord: Equatable, Sendable {
    var id: String
    var title: String
    var listName: String
    var isCompleted: Bool
    var dueDate: Date?
    var completionDate: Date?
    var priority: Int
    var notes: String?
}

nonisolated struct MacOSReminderDraft: Equatable, Sendable {
    var title: String
    var listName: String?
    var dueDate: Date?
    var priority: Int?
    var notes: String?
}

nonisolated struct MacOSReminderPatch: Equatable, Sendable {
    var title: String?
    var listName: String?
    var dueDate: Date?
    var clearDueDate: Bool
    var priority: Int?
    var notes: String?
    var isCompleted: Bool?

    init(
        title: String? = nil,
        listName: String? = nil,
        dueDate: Date? = nil,
        clearDueDate: Bool = false,
        priority: Int? = nil,
        notes: String? = nil,
        isCompleted: Bool? = nil
    ) {
        self.title = title
        self.listName = listName
        self.dueDate = dueDate
        self.clearDueDate = clearDueDate
        self.priority = priority
        self.notes = notes
        self.isCompleted = isCompleted
    }
}

nonisolated struct MacOSContactSummary: Equatable, Sendable {
    var id: String
    var fullName: String
    var emails: [String]
    var phones: [String]
    var organization: String?
    var birthday: String?
}

nonisolated struct MacOSContactDetail: Equatable, Sendable {
    var id: String
    var givenName: String
    var familyName: String
    var fullName: String
    var nickname: String?
    var organization: String?
    var jobTitle: String?
    var emails: [String]
    var phones: [String]
    var birthday: String?
    var postalAddresses: [String]
    var urls: [String]
}

nonisolated struct MacOSContactGroupInfo: Codable, Equatable, Sendable {
    var id: String
    var name: String
}

// MARK: - Adapter Protocols

nonisolated protocol MacOSCalendarAdapter: Sendable {
    func authorizationStatus() -> MacOSPermissionStatus
    func requestAccess() async -> MacOSPermissionStatus
    func listCalendars() async throws -> [MacOSCalendarInfo]
    func defaultCalendarName() async -> String?
    func event(id: String) async throws -> MacOSEventRecord?
    func listEvents(start: Date, end: Date, calendarNames: [String]?) async throws -> [MacOSEventRecord]
    func searchEvents(query: String, start: Date, end: Date, calendarNames: [String]?) async throws -> [MacOSEventRecord]
    func createEvent(_ draft: MacOSEventDraft) async throws -> MacOSEventRecord
    func updateEvent(id: String, patch: MacOSEventPatch) async throws -> MacOSEventRecord
    func deleteEvent(id: String) async throws
}

nonisolated protocol MacOSRemindersAdapter: Sendable {
    func authorizationStatus() -> MacOSPermissionStatus
    func requestAccess() async -> MacOSPermissionStatus
    func listLists() async throws -> [MacOSReminderListInfo]
    func defaultListName() async -> String?
    func reminder(id: String) async throws -> MacOSReminderRecord?
    func listReminders(listNames: [String]?, includeCompleted: Bool, dueStart: Date?, dueEnd: Date?) async throws -> [MacOSReminderRecord]
    func searchReminders(query: String, listNames: [String]?, includeCompleted: Bool) async throws -> [MacOSReminderRecord]
    func createReminder(_ draft: MacOSReminderDraft) async throws -> MacOSReminderRecord
    func updateReminder(id: String, patch: MacOSReminderPatch) async throws -> MacOSReminderRecord
    func completeReminder(id: String, completed: Bool) async throws -> MacOSReminderRecord
    func deleteReminder(id: String) async throws
}

nonisolated protocol MacOSContactsAdapter: Sendable {
    func authorizationStatus() -> MacOSPermissionStatus
    func requestAccess() async -> MacOSPermissionStatus
    func searchContacts(query: String) async throws -> [MacOSContactSummary]
    func getContact(id: String) async throws -> MacOSContactDetail?
    func listGroups() async throws -> [MacOSContactGroupInfo]
}

// MARK: - Adapter Bundle

/// Bundle of native macOS adapters. Defaults to `.inert` everywhere so tests, previews,
/// and headless runs never touch EventKit, Contacts, or trigger TCC prompts.
/// `.live` is named ONLY in `NanoTeamsApp.swift`.
nonisolated struct MacOSSystemAdapters: Sendable {
    let calendar: any MacOSCalendarAdapter
    let reminders: any MacOSRemindersAdapter
    let contacts: any MacOSContactsAdapter

    init(
        calendar: any MacOSCalendarAdapter = InertMacOSCalendarAdapter(),
        reminders: any MacOSRemindersAdapter = InertMacOSRemindersAdapter(),
        contacts: any MacOSContactsAdapter = InertMacOSContactsAdapter()
    ) {
        self.calendar = calendar
        self.reminders = reminders
        self.contacts = contacts
    }

    static let inert = MacOSSystemAdapters()

    static var live: MacOSSystemAdapters {
        let store = SystemEventKitStore()
        return MacOSSystemAdapters(
            calendar: EventKitCalendarAdapter(backend: store),
            reminders: EventKitRemindersAdapter(backend: store),
            contacts: ContactsStoreAdapter(backend: SystemContactsStore())
        )
    }

    func authorizationStatus(for kind: MacOSIntegrationKind) -> MacOSPermissionStatus {
        switch kind {
        case .calendar: calendar.authorizationStatus()
        case .reminders: reminders.authorizationStatus()
        case .contacts: contacts.authorizationStatus()
        }
    }

    func requestAccess(for kind: MacOSIntegrationKind) async -> MacOSPermissionStatus {
        switch kind {
        case .calendar: await calendar.requestAccess()
        case .reminders: await reminders.requestAccess()
        case .contacts: await contacts.requestAccess()
        }
    }
}

// MARK: - Inert Defaults (Tests / Previews / Headless)

nonisolated struct InertMacOSCalendarAdapter: MacOSCalendarAdapter {
    func authorizationStatus() -> MacOSPermissionStatus { .unavailable }
    func requestAccess() async -> MacOSPermissionStatus { .unavailable }
    func listCalendars() async throws -> [MacOSCalendarInfo] { throw MacOSAdapterError.unavailable(integration: .calendar) }
    func defaultCalendarName() async -> String? { nil }
    func event(id _: String) async throws -> MacOSEventRecord? { throw MacOSAdapterError.unavailable(integration: .calendar) }
    func listEvents(start _: Date, end _: Date, calendarNames _: [String]?) async throws -> [MacOSEventRecord] {
        throw MacOSAdapterError.unavailable(integration: .calendar)
    }
    func searchEvents(query _: String, start _: Date, end _: Date, calendarNames _: [String]?) async throws -> [MacOSEventRecord] {
        throw MacOSAdapterError.unavailable(integration: .calendar)
    }
    func createEvent(_: MacOSEventDraft) async throws -> MacOSEventRecord {
        throw MacOSAdapterError.unavailable(integration: .calendar)
    }
    func updateEvent(id _: String, patch _: MacOSEventPatch) async throws -> MacOSEventRecord {
        throw MacOSAdapterError.unavailable(integration: .calendar)
    }
    func deleteEvent(id _: String) async throws {
        throw MacOSAdapterError.unavailable(integration: .calendar)
    }
}

nonisolated struct InertMacOSRemindersAdapter: MacOSRemindersAdapter {
    func authorizationStatus() -> MacOSPermissionStatus { .unavailable }
    func requestAccess() async -> MacOSPermissionStatus { .unavailable }
    func listLists() async throws -> [MacOSReminderListInfo] { throw MacOSAdapterError.unavailable(integration: .reminders) }
    func defaultListName() async -> String? { nil }
    func reminder(id _: String) async throws -> MacOSReminderRecord? { throw MacOSAdapterError.unavailable(integration: .reminders) }
    func listReminders(listNames _: [String]?, includeCompleted _: Bool, dueStart _: Date?, dueEnd _: Date?) async throws -> [MacOSReminderRecord] {
        throw MacOSAdapterError.unavailable(integration: .reminders)
    }
    func searchReminders(query _: String, listNames _: [String]?, includeCompleted _: Bool) async throws -> [MacOSReminderRecord] {
        throw MacOSAdapterError.unavailable(integration: .reminders)
    }
    func createReminder(_: MacOSReminderDraft) async throws -> MacOSReminderRecord {
        throw MacOSAdapterError.unavailable(integration: .reminders)
    }
    func updateReminder(id _: String, patch _: MacOSReminderPatch) async throws -> MacOSReminderRecord {
        throw MacOSAdapterError.unavailable(integration: .reminders)
    }
    func completeReminder(id _: String, completed _: Bool) async throws -> MacOSReminderRecord {
        throw MacOSAdapterError.unavailable(integration: .reminders)
    }
    func deleteReminder(id _: String) async throws {
        throw MacOSAdapterError.unavailable(integration: .reminders)
    }
}

nonisolated struct InertMacOSContactsAdapter: MacOSContactsAdapter {
    func authorizationStatus() -> MacOSPermissionStatus { .unavailable }
    func requestAccess() async -> MacOSPermissionStatus { .unavailable }
    func searchContacts(query _: String) async throws -> [MacOSContactSummary] {
        throw MacOSAdapterError.unavailable(integration: .contacts)
    }
    func getContact(id _: String) async throws -> MacOSContactDetail? {
        throw MacOSAdapterError.unavailable(integration: .contacts)
    }
    func listGroups() async throws -> [MacOSContactGroupInfo] {
        throw MacOSAdapterError.unavailable(integration: .contacts)
    }
}

// MARK: - Thin OS Store Backend Seams

nonisolated struct EventKitContainerSnapshot: Equatable, Sendable {
    var id: String
    var title: String
    var source: String
    var allowsModifications: Bool
    var isDefault: Bool
}

nonisolated struct EventKitEventWritePayload: Equatable, Sendable {
    var calendarID: String
    var title: String
    var startDate: Date
    var endDate: Date
    var isAllDay: Bool
    var location: String?
    var notes: String?
    var url: URL?
}

nonisolated struct EventKitReminderWritePayload: Equatable, Sendable {
    var listID: String
    var title: String
    var dueDate: Date?
    var priority: Int
    var notes: String?
    var isCompleted: Bool
    var completionDate: Date?
}

nonisolated protocol EventKitCalendarBackend: Sendable {
    func calendarAuthorizationStatus() -> MacOSPermissionStatus
    func requestCalendarAccess() async throws -> Bool
    func fetchContainers(for entityType: EKEntityType) async -> [EventKitContainerSnapshot]
    func defaultContainer(for entityType: EKEntityType) async -> EventKitContainerSnapshot?
    func fetchEvent(id: String) async -> MacOSEventRecord?
    func fetchEvents(start: Date, end: Date, calendarIDs: [String]?) async -> [MacOSEventRecord]
    func saveEvent(id: String?, payload: EventKitEventWritePayload) async throws -> MacOSEventRecord?
    func removeEvent(id: String) async throws -> Bool
}

nonisolated protocol EventKitRemindersBackend: Sendable {
    func remindersAuthorizationStatus() -> MacOSPermissionStatus
    func requestRemindersAccess() async throws -> Bool
    func fetchContainers(for entityType: EKEntityType) async -> [EventKitContainerSnapshot]
    func defaultContainer(for entityType: EKEntityType) async -> EventKitContainerSnapshot?
    func fetchReminder(id: String) async -> MacOSReminderRecord?
    func fetchReminders(calendarIDs: [String]?, includeCompleted: Bool, dueStart: Date?, dueEnd: Date?) async -> [MacOSReminderRecord]
    func saveReminder(id: String?, payload: EventKitReminderWritePayload) async throws -> MacOSReminderRecord?
    func removeReminder(id: String) async throws -> Bool
}

nonisolated protocol ContactsStoreBackend: Sendable {
    func authorizationStatus() -> MacOSPermissionStatus
    func requestAccess() async throws -> Bool
    func fetchContactSummaries() async throws -> [MacOSContactSummary]
    func fetchContactDetail(id: String) async throws -> MacOSContactDetail?
    func listGroups() async throws -> [MacOSContactGroupInfo]
}

// MARK: - Status Mapping & Pure Container Helpers

nonisolated enum MacOSAdapterHelpers {
    static func mapEKStatus(_ status: EKAuthorizationStatus) -> MacOSPermissionStatus {
        switch status {
        case .notDetermined: .notDetermined
        case .fullAccess: .authorized
        case .writeOnly: .writeOnly
        case .denied: .denied
        case .restricted: .restricted
        @unknown default: .denied
        }
    }

    static func mapCNStatus(_ status: CNAuthorizationStatus) -> MacOSPermissionStatus {
        switch status {
        case .notDetermined: .notDetermined
        case .authorized: .authorized
        case .denied: .denied
        case .restricted: .restricted
        @unknown default: .denied
        }
    }

    static func resolveContainerIDs(
        all: [EventKitContainerSnapshot],
        names: [String]?
    ) -> [String]? {
        guard let names else { return nil }
        let wanted = Set(names.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
        return all.filter { wanted.contains($0.title.lowercased()) }.map(\.id)
    }

    static func prepareWritableUpdate<Item>(
        ensureAccess: () async throws -> Void,
        fetchItem: () async -> Item?,
        entity: String,
        id: String,
        containerName: (Item) -> String,
        requestedContainerName: String?,
        fetchContainers: () async -> [EventKitContainerSnapshot],
        defaultContainer: @autoclosure () async -> EventKitContainerSnapshot?,
        kind: String,
        defaultOperation: String
    ) async throws -> (existing: Item, targetContainer: EventKitContainerSnapshot) {
        try await ensureAccess()
        guard let existing = await fetchItem() else {
            throw MacOSAdapterError.notFound(entity: entity, id: id)
        }
        let containers = await fetchContainers()
        let targetContainer = try await resolveWritableTargetContainer(
            existingName: containerName(existing),
            requestedName: requestedContainerName,
            containers: containers,
            fallback: await defaultContainer(),
            kind: kind,
            defaultOperation: defaultOperation
        )
        return (existing, targetContainer)
    }

    static func resolveWritableTargetContainer(
        existingName: String,
        requestedName: String?,
        containers: [EventKitContainerSnapshot],
        fallback: @autoclosure () async -> EventKitContainerSnapshot?,
        kind: String,
        defaultOperation: String
    ) async throws -> EventKitContainerSnapshot {
        // Always guard the source container even when moving the item to another container.
        let source = containerByName(existingName, in: containers)
        if let source, !source.allowsModifications {
            throw MacOSAdapterError.readOnlyContainer(name: source.title)
        }
        if let requestedName {
            let target = try pickContainer(
                all: containers,
                fallback: await fallback(),
                name: requestedName,
                kind: kind,
                defaultOperation: defaultOperation
            )
            guard target.allowsModifications else {
                throw MacOSAdapterError.readOnlyContainer(name: target.title)
            }
            return target
        }
        if let source {
            return source
        }
        throw MacOSAdapterError.containerNotFound(kind: kind, name: existingName)
    }

    static func pickContainer(
        all: [EventKitContainerSnapshot],
        fallback: EventKitContainerSnapshot?,
        name: String?,
        kind: String,
        defaultOperation: String
    ) throws -> EventKitContainerSnapshot {
        if let name {
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                if let match = all.first(where: { $0.title.caseInsensitiveCompare(trimmed) == .orderedSame }) {
                    return match
                }
                if let fallback, fallback.title.caseInsensitiveCompare(trimmed) == .orderedSame {
                    return fallback
                }
                throw MacOSAdapterError.containerNotFound(kind: kind, name: trimmed)
            }
        }
        guard let fallback else {
            throw MacOSAdapterError.operationFailed(operation: defaultOperation)
        }
        return fallback
    }

    static func containerByName(
        _ name: String,
        in all: [EventKitContainerSnapshot]
    ) -> EventKitContainerSnapshot? {
        all.first { $0.title.caseInsensitiveCompare(name) == .orderedSame }
    }

    static func ensureFullAccess(
        integration: MacOSIntegrationKind,
        request: () async -> MacOSPermissionStatus
    ) async throws {
        switch await request() {
        case .authorized: return
        case .restricted: throw MacOSAdapterError.permissionRestricted(integration: integration)
        default: throw MacOSAdapterError.permissionDenied(integration: integration)
        }
    }

    static func mapContainerFields(
        id: String, title: String, sourceTitle: String?, allowsModifications: Bool, defaultID: String?
    ) -> EventKitContainerSnapshot {
        EventKitContainerSnapshot(
            id: id, title: title, source: sourceTitle ?? "",
            allowsModifications: allowsModifications, isDefault: id == defaultID
        )
    }

    static func mapEventFields(
        id: String?, title: String?, calendarTitle: String?,
        startDate: Date?, endDate: Date?, isAllDay: Bool,
        location: String?, notes: String?, url: URL?,
        fallbackDate: Date = Date()
    ) -> MacOSEventRecord {
        let start = startDate ?? fallbackDate
        return MacOSEventRecord(
            id: id ?? "", title: title ?? "", calendarName: calendarTitle ?? "",
            startDate: start, endDate: endDate ?? start, isAllDay: isAllDay,
            location: location?.isEmpty == false ? location : nil,
            notes: notes?.isEmpty == false ? notes : nil,
            url: url?.absoluteString
        )
    }

    static func mapReminderFields(
        id: String, title: String?, listTitle: String?,
        isCompleted: Bool, dueDateComponents: DateComponents?,
        completionDate: Date?, priority: Int, notes: String?
    ) -> MacOSReminderRecord {
        MacOSReminderRecord(
            id: id, title: title ?? "", listName: listTitle ?? "",
            isCompleted: isCompleted,
            dueDate: dueDateComponents.flatMap { Calendar.current.date(from: $0) },
            completionDate: completionDate, priority: priority,
            notes: notes?.isEmpty == false ? notes : nil
        )
    }

    static func requestAccess(
        currentStatus: () -> MacOSPermissionStatus,
        prompt: () async throws -> Bool
    ) async -> MacOSPermissionStatus {
        let current = currentStatus()
        if current == .authorized || current == .restricted || current == .denied {
            return current
        }
        do {
            return try await prompt() ? .authorized : currentStatus()
        } catch {
            return .denied
        }
    }
}

// MARK: - EventKit Calendar Adapter (Testable over EventKitCalendarBackend)

nonisolated struct EventKitCalendarAdapter: MacOSCalendarAdapter {
    let backend: any EventKitCalendarBackend

    func authorizationStatus() -> MacOSPermissionStatus {
        backend.calendarAuthorizationStatus()
    }

    func requestAccess() async -> MacOSPermissionStatus {
        await MacOSAdapterHelpers.requestAccess(
            currentStatus: { backend.calendarAuthorizationStatus() },
            prompt: { try await backend.requestCalendarAccess() }
        )
    }

    private func ensureFullAccess() async throws {
        try await MacOSAdapterHelpers.ensureFullAccess(integration: .calendar, request: requestAccess)
    }

    private func ensureWriteAccess() async throws {
        if authorizationStatus().isUsableForWrite { return }
        try await ensureFullAccess()
    }

    func listCalendars() async throws -> [MacOSCalendarInfo] {
        try await ensureFullAccess()
        return await backend.fetchContainers(for: .event)
            .map {
                MacOSCalendarInfo(
                    id: $0.id,
                    title: $0.title,
                    source: $0.source,
                    allowsModifications: $0.allowsModifications,
                    isDefault: $0.isDefault
                )
            }
            .sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
    }

    func defaultCalendarName() async -> String? {
        guard authorizationStatus().isUsableForWrite else { return nil }
        return await backend.defaultContainer(for: .event)?.title
    }

    func event(id: String) async throws -> MacOSEventRecord? {
        try await ensureFullAccess()
        return await backend.fetchEvent(id: id)
    }

    func listEvents(start: Date, end: Date, calendarNames: [String]?) async throws -> [MacOSEventRecord] {
        guard end >= start else { throw MacOSAdapterError.invalidDateRange }
        try await ensureFullAccess()
        let ids = MacOSAdapterHelpers.resolveContainerIDs(
            all: await backend.fetchContainers(for: .event), names: calendarNames)
        // Never pass an empty non-nil array to EventKit: `predicateForEvents` treats `[]` as all calendars.
        if let ids, ids.isEmpty { return [] }
        return await backend.fetchEvents(start: start, end: end, calendarIDs: ids)
            .sorted { $0.startDate < $1.startDate }
    }

    func searchEvents(query: String, start: Date, end: Date, calendarNames: [String]?) async throws -> [MacOSEventRecord] {
        let lowered = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let events = try await listEvents(start: start, end: end, calendarNames: calendarNames)
        guard !lowered.isEmpty else { return events }
        return events.filter { event in
            event.title.lowercased().contains(lowered)
                || (event.location?.lowercased().contains(lowered) ?? false)
                || (event.notes?.lowercased().contains(lowered) ?? false)
        }
    }

    func createEvent(_ draft: MacOSEventDraft) async throws -> MacOSEventRecord {
        guard draft.endDate >= draft.startDate else { throw MacOSAdapterError.invalidDateRange }
        try await ensureWriteAccess()
        let calendar = try MacOSAdapterHelpers.pickContainer(
            all: await backend.fetchContainers(for: .event),
            fallback: await backend.defaultContainer(for: .event),
            name: draft.calendarName,
            kind: "Calendar",
            defaultOperation: "resolve default calendar"
        )
        guard calendar.allowsModifications else {
            throw MacOSAdapterError.readOnlyContainer(name: calendar.title)
        }
        let parsedURL = draft.url
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .flatMap { $0.isEmpty ? nil : URL(string: $0) }
        let payload = EventKitEventWritePayload(
            calendarID: calendar.id,
            title: draft.title,
            startDate: draft.startDate,
            endDate: draft.endDate,
            isAllDay: draft.isAllDay,
            location: draft.location,
            notes: draft.notes,
            url: parsedURL
        )
        do {
            guard let saved = try await backend.saveEvent(id: nil, payload: payload) else {
                throw MacOSAdapterError.operationFailed(operation: "save calendar event")
            }
            return saved
        } catch let error as MacOSAdapterError {
            throw error
        } catch {
            throw MacOSAdapterError.operationFailed(operation: "save calendar event")
        }
    }

    func updateEvent(id: String, patch: MacOSEventPatch) async throws -> MacOSEventRecord {
        let (existing, targetCal) = try await MacOSAdapterHelpers.prepareWritableUpdate(
            ensureAccess: ensureFullAccess,
            fetchItem: { await backend.fetchEvent(id: id) },
            entity: "Calendar event",
            id: id,
            containerName: \.calendarName,
            requestedContainerName: patch.calendarName,
            fetchContainers: { await backend.fetchContainers(for: .event) },
            defaultContainer: await backend.defaultContainer(for: .event),
            kind: "Calendar",
            defaultOperation: "resolve default calendar"
        )
        let newStart = patch.startDate ?? existing.startDate
        let newEnd = patch.endDate ?? existing.endDate
        guard newEnd >= newStart else { throw MacOSAdapterError.invalidDateRange }
        let location = patch.location.map { $0.isEmpty ? nil : $0 } ?? existing.location
        let notes = patch.notes.map { $0.isEmpty ? nil : $0 } ?? existing.notes
        let urlString: String? = patch.url.map {
            let trimmed = $0.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        } ?? existing.url
        let payload = EventKitEventWritePayload(
            calendarID: targetCal.id,
            title: patch.title ?? existing.title,
            startDate: newStart,
            endDate: newEnd,
            isAllDay: patch.isAllDay ?? existing.isAllDay,
            location: location,
            notes: notes,
            url: urlString.flatMap(URL.init(string:))
        )
        do {
            guard let updated = try await backend.saveEvent(id: id, payload: payload) else {
                throw MacOSAdapterError.notFound(entity: "Calendar event", id: id)
            }
            return updated
        } catch let error as MacOSAdapterError {
            throw error
        } catch {
            throw MacOSAdapterError.operationFailed(operation: "update calendar event")
        }
    }

    func deleteEvent(id: String) async throws {
        try await ensureFullAccess()
        guard let existing = await backend.fetchEvent(id: id) else {
            throw MacOSAdapterError.notFound(entity: "Calendar event", id: id)
        }
        let containers = await backend.fetchContainers(for: .event)
        if let sourceCal = MacOSAdapterHelpers.containerByName(existing.calendarName, in: containers),
           !sourceCal.allowsModifications {
            throw MacOSAdapterError.readOnlyContainer(name: sourceCal.title)
        }
        do {
            guard try await backend.removeEvent(id: id) else {
                throw MacOSAdapterError.notFound(entity: "Calendar event", id: id)
            }
        } catch let error as MacOSAdapterError {
            throw error
        } catch {
            throw MacOSAdapterError.operationFailed(operation: "delete calendar event")
        }
    }
}

// MARK: - EventKit Reminders Adapter (Testable over EventKitRemindersBackend)

nonisolated struct EventKitRemindersAdapter: MacOSRemindersAdapter {
    let backend: any EventKitRemindersBackend
    let nowProvider: @Sendable () -> Date

    init(
        backend: any EventKitRemindersBackend,
        nowProvider: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.backend = backend
        self.nowProvider = nowProvider
    }

    func authorizationStatus() -> MacOSPermissionStatus {
        backend.remindersAuthorizationStatus()
    }

    func requestAccess() async -> MacOSPermissionStatus {
        await MacOSAdapterHelpers.requestAccess(
            currentStatus: { backend.remindersAuthorizationStatus() },
            prompt: { try await backend.requestRemindersAccess() }
        )
    }

    private func ensureFullAccess() async throws {
        try await MacOSAdapterHelpers.ensureFullAccess(integration: .reminders, request: requestAccess)
    }

    func listLists() async throws -> [MacOSReminderListInfo] {
        try await ensureFullAccess()
        return await backend.fetchContainers(for: .reminder)
            .map {
                MacOSReminderListInfo(
                    id: $0.id,
                    title: $0.title,
                    source: $0.source,
                    allowsModifications: $0.allowsModifications,
                    isDefault: $0.isDefault
                )
            }
            .sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
    }

    func defaultListName() async -> String? {
        guard authorizationStatus().isUsableForRead else { return nil }
        return await backend.defaultContainer(for: .reminder)?.title
    }

    func reminder(id: String) async throws -> MacOSReminderRecord? {
        try await ensureFullAccess()
        return await backend.fetchReminder(id: id)
    }

    func listReminders(
        listNames: [String]?,
        includeCompleted: Bool,
        dueStart: Date?,
        dueEnd: Date?
    ) async throws -> [MacOSReminderRecord] {
        if let dueStart, let dueEnd, dueEnd < dueStart {
            throw MacOSAdapterError.invalidDateRange
        }
        try await ensureFullAccess()
        let ids = MacOSAdapterHelpers.resolveContainerIDs(
            all: await backend.fetchContainers(for: .reminder), names: listNames)
        if let ids, ids.isEmpty { return [] }
        let fetched = await backend.fetchReminders(
            calendarIDs: ids, includeCompleted: includeCompleted, dueStart: dueStart, dueEnd: dueEnd)
        return fetched
            .filter {
                Self.matchesReminderFilter(
                    $0, includeCompleted: includeCompleted, dueStart: dueStart, dueEnd: dueEnd)
            }
            .sorted(by: Self.compareReminders)
    }

    private static func matchesReminderFilter(
        _ record: MacOSReminderRecord,
        includeCompleted: Bool,
        dueStart: Date?,
        dueEnd: Date?
    ) -> Bool {
        if !includeCompleted, record.isCompleted { return false }
        guard dueStart != nil || dueEnd != nil else { return true }
        guard let due = record.dueDate else { return false }
        if let dueStart, due < dueStart { return false }
        if let dueEnd, due > dueEnd { return false }
        return true
    }

    private static func compareReminders(_ lhs: MacOSReminderRecord, _ rhs: MacOSReminderRecord) -> Bool {
        switch (lhs.dueDate, rhs.dueDate) {
        case (let firstDue?, let secondDue?): return firstDue < secondDue
        case (_?, nil): return true
        case (nil, _?): return false
        case (nil, nil):
            return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
        }
    }

    func searchReminders(query: String, listNames: [String]?, includeCompleted: Bool) async throws -> [MacOSReminderRecord] {
        let lowered = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let items = try await listReminders(listNames: listNames, includeCompleted: includeCompleted, dueStart: nil, dueEnd: nil)
        guard !lowered.isEmpty else { return items }
        return items.filter { item in
            item.title.lowercased().contains(lowered)
                || (item.notes?.lowercased().contains(lowered) ?? false)
        }
    }

    func createReminder(_ draft: MacOSReminderDraft) async throws -> MacOSReminderRecord {
        try await ensureFullAccess()
        let list = try MacOSAdapterHelpers.pickContainer(
            all: await backend.fetchContainers(for: .reminder),
            fallback: await backend.defaultContainer(for: .reminder),
            name: draft.listName,
            kind: "Reminder list",
            defaultOperation: "resolve default reminder list"
        )
        guard list.allowsModifications else {
            throw MacOSAdapterError.readOnlyContainer(name: list.title)
        }
        let payload = EventKitReminderWritePayload(
            listID: list.id,
            title: draft.title,
            dueDate: draft.dueDate,
            priority: draft.priority.map { max(0, min(9, $0)) } ?? 0,
            notes: draft.notes,
            isCompleted: false,
            completionDate: nil
        )
        do {
            guard let saved = try await backend.saveReminder(id: nil, payload: payload) else {
                throw MacOSAdapterError.operationFailed(operation: "save reminder")
            }
            return saved
        } catch let error as MacOSAdapterError {
            throw error
        } catch {
            throw MacOSAdapterError.operationFailed(operation: "save reminder")
        }
    }

    func updateReminder(id: String, patch: MacOSReminderPatch) async throws -> MacOSReminderRecord {
        let (existing, targetList) = try await MacOSAdapterHelpers.prepareWritableUpdate(
            ensureAccess: ensureFullAccess,
            fetchItem: { await backend.fetchReminder(id: id) },
            entity: "Reminder",
            id: id,
            containerName: \.listName,
            requestedContainerName: patch.listName,
            fetchContainers: { await backend.fetchContainers(for: .reminder) },
            defaultContainer: await backend.defaultContainer(for: .reminder),
            kind: "Reminder list",
            defaultOperation: "resolve default reminder list"
        )
        let dueDate: Date? = patch.clearDueDate ? nil : (patch.dueDate ?? existing.dueDate)
        let notes = patch.notes.map { $0.isEmpty ? nil : $0 } ?? existing.notes
        let isCompleted = patch.isCompleted ?? existing.isCompleted
        let completionDate: Date? = patch.isCompleted.map { $0 ? nowProvider() : nil } ?? existing.completionDate
        let payload = EventKitReminderWritePayload(
            listID: targetList.id,
            title: patch.title ?? existing.title,
            dueDate: dueDate,
            priority: patch.priority.map { max(0, min(9, $0)) } ?? existing.priority,
            notes: notes,
            isCompleted: isCompleted,
            completionDate: completionDate
        )
        do {
            guard let updated = try await backend.saveReminder(id: id, payload: payload) else {
                throw MacOSAdapterError.notFound(entity: "Reminder", id: id)
            }
            return updated
        } catch let error as MacOSAdapterError {
            throw error
        } catch {
            throw MacOSAdapterError.operationFailed(operation: "update reminder")
        }
    }

    func completeReminder(id: String, completed: Bool) async throws -> MacOSReminderRecord {
        try await updateReminder(id: id, patch: MacOSReminderPatch(isCompleted: completed))
    }

    func deleteReminder(id: String) async throws {
        try await ensureFullAccess()
        guard let existing = await backend.fetchReminder(id: id) else {
            throw MacOSAdapterError.notFound(entity: "Reminder", id: id)
        }
        let containers = await backend.fetchContainers(for: .reminder)
        if let sourceList = MacOSAdapterHelpers.containerByName(existing.listName, in: containers),
           !sourceList.allowsModifications {
            throw MacOSAdapterError.readOnlyContainer(name: sourceList.title)
        }
        do {
            guard try await backend.removeReminder(id: id) else {
                throw MacOSAdapterError.notFound(entity: "Reminder", id: id)
            }
        } catch let error as MacOSAdapterError {
            throw error
        } catch {
            throw MacOSAdapterError.operationFailed(operation: "delete reminder")
        }
    }
}

// MARK: - Contacts Adapter (Read-Only, no CNContactNoteKey, testable over ContactsStoreBackend)

nonisolated struct ContactsStoreAdapter: MacOSContactsAdapter {
    let backend: any ContactsStoreBackend

    /// Deliberately excludes `CNContactNoteKey`, which requires the restricted
    /// `com.apple.developer.contacts.notes` Portal capability on macOS.
    static func makeSummaryKeys() -> [CNKeyDescriptor] {
        [
            CNContactIdentifierKey as CNKeyDescriptor,
            CNContactGivenNameKey as CNKeyDescriptor,
            CNContactFamilyNameKey as CNKeyDescriptor,
            CNContactOrganizationNameKey as CNKeyDescriptor,
            CNContactEmailAddressesKey as CNKeyDescriptor,
            CNContactPhoneNumbersKey as CNKeyDescriptor,
            CNContactBirthdayKey as CNKeyDescriptor,
        ]
    }

    static func makeDetailKeys() -> [CNKeyDescriptor] {
        makeSummaryKeys() + [
            CNContactNicknameKey as CNKeyDescriptor,
            CNContactJobTitleKey as CNKeyDescriptor,
            CNContactPostalAddressesKey as CNKeyDescriptor,
            CNContactUrlAddressesKey as CNKeyDescriptor,
        ]
    }

    func authorizationStatus() -> MacOSPermissionStatus {
        backend.authorizationStatus()
    }

    func requestAccess() async -> MacOSPermissionStatus {
        await MacOSAdapterHelpers.requestAccess(
            currentStatus: { backend.authorizationStatus() },
            prompt: { try await backend.requestAccess() }
        )
    }

    private func ensureReadAccess() async throws {
        try await MacOSAdapterHelpers.ensureFullAccess(integration: .contacts, request: requestAccess)
    }

    func searchContacts(query: String) async throws -> [MacOSContactSummary] {
        try await ensureReadAccess()
        let lowered = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let summaries: [MacOSContactSummary]
        do {
            summaries = try await backend.fetchContactSummaries()
        } catch {
            throw MacOSAdapterError.operationFailed(operation: "search contacts")
        }
        return summaries.filter { lowered.isEmpty || Self.matches($0, query: lowered) }
    }

    func getContact(id: String) async throws -> MacOSContactDetail? {
        try await ensureReadAccess()
        do {
            return try await backend.fetchContactDetail(id: id)
        } catch let error as CNError where error.code == .recordDoesNotExist {
            return nil
        } catch {
            throw MacOSAdapterError.operationFailed(operation: "read contact")
        }
    }

    func listGroups() async throws -> [MacOSContactGroupInfo] {
        try await ensureReadAccess()
        do {
            return try await backend.listGroups()
                .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        } catch {
            throw MacOSAdapterError.operationFailed(operation: "list contact groups")
        }
    }

    static func matches(_ summary: MacOSContactSummary, query: String) -> Bool {
        summary.fullName.lowercased().contains(query)
            || (summary.organization?.lowercased().contains(query) ?? false)
            || summary.emails.contains { $0.lowercased().contains(query) }
            || summary.phones.contains { $0.lowercased().contains(query) }
            || (summary.birthday?.lowercased().contains(query) ?? false)
    }

    static func formatFullName(_ contact: CNContact) -> String {
        let joined = [contact.givenName, contact.familyName]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        if !joined.isEmpty { return joined }
        let org = contact.organizationName.trimmingCharacters(in: .whitespacesAndNewlines)
        return org.isEmpty ? "(No name)" : org
    }

    static func formatBirthday(_ components: DateComponents?) -> String? {
        guard let components, let month = components.month, let day = components.day else { return nil }
        if let year = components.year {
            return String(format: "%04d-%02d-%02d", year, month, day)
        }
        return String(format: "--%02d-%02d", month, day)
    }

    static func mapSummary(_ contact: CNContact) -> MacOSContactSummary {
        MacOSContactSummary(
            id: contact.identifier,
            fullName: formatFullName(contact),
            emails: contact.emailAddresses.map { String($0.value) },
            phones: contact.phoneNumbers.map { $0.value.stringValue },
            organization: contact.organizationName.isEmpty ? nil : contact.organizationName,
            birthday: formatBirthday(contact.birthday)
        )
    }

    static func mapDetail(_ contact: CNContact) -> MacOSContactDetail {
        let formatter = CNPostalAddressFormatter()
        let addresses = contact.postalAddresses.map {
            formatter.string(from: $0.value)
                .replacingOccurrences(of: "\n", with: ", ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }.filter { !$0.isEmpty }
        return MacOSContactDetail(
            id: contact.identifier,
            givenName: contact.givenName,
            familyName: contact.familyName,
            fullName: formatFullName(contact),
            nickname: contact.nickname.isEmpty ? nil : contact.nickname,
            organization: contact.organizationName.isEmpty ? nil : contact.organizationName,
            jobTitle: contact.jobTitle.isEmpty ? nil : contact.jobTitle,
            emails: contact.emailAddresses.map { String($0.value) },
            phones: contact.phoneNumbers.map { $0.value.stringValue },
            birthday: formatBirthday(contact.birthday),
            postalAddresses: addresses,
            urls: contact.urlAddresses.map { String($0.value) }
        )
    }
}

// MARK: - Live OS Store Backends (TCC-gated; instantiated only via MacOSSystemAdapters.live)

private actor SystemEventKitStore: EventKitCalendarBackend, EventKitRemindersBackend {
    private let store = EKEventStore()

    nonisolated func calendarAuthorizationStatus() -> MacOSPermissionStatus { MacOSAdapterHelpers.mapEKStatus(EKEventStore.authorizationStatus(for: .event)) }
    nonisolated func remindersAuthorizationStatus() -> MacOSPermissionStatus { MacOSAdapterHelpers.mapEKStatus(EKEventStore.authorizationStatus(for: .reminder)) }
    func requestCalendarAccess() async throws -> Bool { try await store.requestFullAccessToEvents() }
    func requestRemindersAccess() async throws -> Bool { try await store.requestFullAccessToReminders() }

    private nonisolated static func mapContainer(_ cal: EKCalendar, defaultID: String?) -> EventKitContainerSnapshot {
        MacOSAdapterHelpers.mapContainerFields(id: cal.calendarIdentifier, title: cal.title, sourceTitle: cal.source?.title, allowsModifications: cal.allowsContentModifications, defaultID: defaultID)
    }

    private nonisolated static func mapEvent(_ ev: EKEvent) -> MacOSEventRecord {
        MacOSAdapterHelpers.mapEventFields(id: ev.eventIdentifier, title: ev.title, calendarTitle: ev.calendar?.title, startDate: ev.startDate, endDate: ev.endDate, isAllDay: ev.isAllDay, location: ev.location, notes: ev.notes, url: ev.url)
    }

    private nonisolated static func mapReminder(_ rem: EKReminder) -> MacOSReminderRecord {
        MacOSAdapterHelpers.mapReminderFields(id: rem.calendarItemIdentifier, title: rem.title, listTitle: rem.calendar?.title, isCompleted: rem.isCompleted, dueDateComponents: rem.dueDateComponents, completionDate: rem.completionDate, priority: rem.priority, notes: rem.notes)
    }

    func fetchContainers(for entityType: EKEntityType) -> [EventKitContainerSnapshot] {
        let defID = (entityType == .event ? store.defaultCalendarForNewEvents : store.defaultCalendarForNewReminders())?.calendarIdentifier
        return store.calendars(for: entityType).map { Self.mapContainer($0, defaultID: defID) }
    }

    func defaultContainer(for entityType: EKEntityType) -> EventKitContainerSnapshot? {
        (entityType == .event ? store.defaultCalendarForNewEvents : store.defaultCalendarForNewReminders()).map { Self.mapContainer($0, defaultID: $0.calendarIdentifier) }
    }

    func fetchEvent(id: String) -> MacOSEventRecord? { store.event(withIdentifier: id).map(Self.mapEvent) }

    func fetchEvents(start: Date, end: Date, calendarIDs: [String]?) -> [MacOSEventRecord] {
        let cals = calendarIDs.map { $0.compactMap { store.calendar(withIdentifier: $0) } }
        guard cals?.isEmpty != true else { return [] }
        return store.events(matching: store.predicateForEvents(withStart: start, end: end, calendars: cals)).map(Self.mapEvent)
    }

    func saveEvent(id: String?, payload: EventKitEventWritePayload) throws -> MacOSEventRecord? {
        let target: EKEvent? = if let id { store.event(withIdentifier: id) } else { EKEvent(eventStore: store) }
        guard let ev = target, let cal = store.calendar(withIdentifier: payload.calendarID) else { return nil }
        (ev.calendar, ev.title, ev.startDate, ev.endDate, ev.isAllDay, ev.location, ev.notes, ev.url) = (cal, payload.title, payload.startDate, payload.endDate, payload.isAllDay, payload.location, payload.notes, payload.url)
        try store.save(ev, span: .thisEvent, commit: true)
        return Self.mapEvent(ev)
    }

    func removeEvent(id: String) throws -> Bool {
        guard let ev = store.event(withIdentifier: id) else { return false }
        try store.remove(ev, span: .thisEvent, commit: true)
        return true
    }

    func fetchReminder(id: String) -> MacOSReminderRecord? { (store.calendarItem(withIdentifier: id) as? EKReminder).map(Self.mapReminder) }

    func fetchReminders(calendarIDs: [String]?, includeCompleted: Bool, dueStart: Date?, dueEnd: Date?) async -> [MacOSReminderRecord] {
        let cals = calendarIDs.map { $0.compactMap { store.calendar(withIdentifier: $0) } }
        guard cals?.isEmpty != true else { return [] }
        let pred = includeCompleted ? store.predicateForReminders(in: cals) : store.predicateForIncompleteReminders(withDueDateStarting: dueStart, ending: dueEnd, calendars: cals)
        return await withCheckedContinuation { cont in store.fetchReminders(matching: pred) { cont.resume(returning: ($0 ?? []).map(Self.mapReminder)) } }
    }

    func saveReminder(id: String?, payload: EventKitReminderWritePayload) throws -> MacOSReminderRecord? {
        let target: EKReminder? = if let id { store.calendarItem(withIdentifier: id) as? EKReminder } else { EKReminder(eventStore: store) }
        guard let rem = target, let cal = store.calendar(withIdentifier: payload.listID) else { return nil }
        let comps = payload.dueDate.map { Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second, .timeZone], from: $0) }
        (rem.calendar, rem.title, rem.dueDateComponents, rem.priority, rem.notes, rem.isCompleted, rem.completionDate) = (cal, payload.title, comps, payload.priority, payload.notes, payload.isCompleted, payload.completionDate)
        try store.save(rem, commit: true)
        return Self.mapReminder(rem)
    }

    func removeReminder(id: String) throws -> Bool {
        guard let rem = store.calendarItem(withIdentifier: id) as? EKReminder else { return false }
        try store.remove(rem, commit: true)
        return true
    }
}

private actor SystemContactsStore: ContactsStoreBackend {
    private let store = CNContactStore()

    nonisolated func authorizationStatus() -> MacOSPermissionStatus { MacOSAdapterHelpers.mapCNStatus(CNContactStore.authorizationStatus(for: .contacts)) }
    func requestAccess() async throws -> Bool { try await store.requestAccess(for: .contacts) }

    func fetchContactSummaries() throws -> [MacOSContactSummary] {
        var out: [MacOSContactSummary] = []
        let request = CNContactFetchRequest(keysToFetch: ContactsStoreAdapter.makeSummaryKeys())
        request.sortOrder = .userDefault
        try store.enumerateContacts(with: request) { contact, _ in out.append(ContactsStoreAdapter.mapSummary(contact)) }
        return out
    }

    func fetchContactDetail(id: String) throws -> MacOSContactDetail? {
        ContactsStoreAdapter.mapDetail(try store.unifiedContact(withIdentifier: id, keysToFetch: ContactsStoreAdapter.makeDetailKeys()))
    }

    func listGroups() throws -> [MacOSContactGroupInfo] {
        try store.groups(matching: nil).map { MacOSContactGroupInfo(id: $0.identifier, name: $0.name) }
    }
}
