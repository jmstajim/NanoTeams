import Contacts
import EventKit
import XCTest
@testable import NanoTeams

final class MacOSIntegrationToolsTests: XCTestCase {

    fileprivate static let fixedNow = Date(timeIntervalSince1970: 1_777_674_600)
    private static let utc = TimeZone(secondsFromGMT: 0)!

    private func makeContext(
        isAutovisor: Bool = true,
        policy: MacOSIntegrationPolicy = .default
    ) -> ToolExecutionContext {
        ToolExecutionContext(
            workFolderRoot: URL(fileURLWithPath: "/tmp"),
            taskID: 1,
            runID: 1,
            roleID: isAutovisor ? "autovisor" : "software_engineer",
            isAutovisorStep: isAutovisor,
            macOSPolicy: policy
        )
    }

    private func parseOutput(_ result: ToolExecutionResult) throws -> [String: Any] {
        try XCTUnwrap(JSONUtilities.parseJSONDictionary(result.outputJSON))
    }

    // MARK: - Non-Autovisor guard & registry visibility

    func testAllThreeTools_rejectNonAutovisorStep() async throws {
        let cal = MacOSCalendarTool(adapter: FakeCalendarAdapter())
        let rem = MacOSRemindersTool(adapter: FakeRemindersAdapter())
        let con = MacOSContactsTool(adapter: FakeContactsAdapter())
        let workerContext = makeContext(isAutovisor: false)

        for (tool, args) in [
            (cal as any ToolHandler, ["action": "list_calendars"]),
            (rem as any ToolHandler, ["action": "list_lists"]),
            (con as any ToolHandler, ["action": "list_groups"]),
        ] {
            let result = await tool.handle(context: workerContext, args: args)
            XCTAssertTrue(result.isError, "\(type(of: tool).name) must reject non-Autovisor callers")
            let json = try parseOutput(result)
            let error = try XCTUnwrap(json["error"] as? [String: Any])
            XCTAssertEqual(error["code"] as? String, ToolErrorCode.permissionDenied.rawValue)
        }
    }

    func testTools_hiddenFromRoleEditorAndGeneratedTeams_butInDefinitionCategories() {
        let displayToolNames = Set(ToolConstants.displayCategories.flatMap(\.tools))
        XCTAssertTrue(displayToolNames.isDisjoint(with: ToolNames.macOSIntegrationTools))
        XCTAssertTrue(GeneratedTeamBuilder.roleEligibleToolNames.isDisjoint(with: ToolNames.macOSIntegrationTools))

        let defToolNames = Set(ToolConstants.definitionDisplayCategories.flatMap(\.tools))
        XCTAssertTrue(ToolNames.macOSIntegrationTools.isSubset(of: defToolNames))
    }

    func testResolveToolSchemas_autoInjectedExclusivelyForAutovisor_atTailBeforeMCP() {
        var policy = MacOSIntegrationPolicy.default
        policy.masterEnabled = true
        policy.calendar.enabled = true
        policy.reminders.enabled = true
        policy.contacts.enabled = true

        // Worker role never gets macOS tools even if planted in stored toolIDs.
        var worker = TeamRoleDefinition(
            id: "swe", name: "Engineer", prompt: "",
            toolIDs: [ToolNames.readFile, ToolNames.macOSCalendar, ToolNames.macOSReminders, ToolNames.macOSContacts],
            usePlanningPhase: false,
            dependencies: RoleDependencies(),
            isSystemRole: true, systemRoleID: "software_engineer"
        )
        let workerTeam = Team(id: "t", name: "T", roles: [worker], artifacts: [], settings: TeamSettings(), graphLayout: TeamGraphLayout())
        let workerSchemas = LLMExecutionService.resolveToolSchemas(
            forDefinition: worker, team: workerTeam, approval: .available, macOSPolicy: policy)
        XCTAssertTrue(Set(workerSchemas.map(\.name)).isDisjoint(with: ToolNames.macOSIntegrationTools))
        worker.toolIDs = []

        // Autovisor gets all three in deterministic order at the tail.
        let avTeam = TeamTemplateFactory.autovisor()
        let avSchemas = LLMExecutionService.resolveToolSchemas(
            for: .autovisor, team: avTeam, approval: .available, macOSPolicy: policy)
        let tail = avSchemas.suffix(3).map(\.name)
        XCTAssertEqual(tail, [ToolNames.macOSCalendar, ToolNames.macOSReminders, ToolNames.macOSContacts])

        // When masterEnabled is false, none are injected.
        let offSchemas = LLMExecutionService.resolveToolSchemas(
            for: .autovisor, team: avTeam, approval: .available, macOSPolicy: .default)
        XCTAssertTrue(Set(offSchemas.map(\.name)).isDisjoint(with: ToolNames.macOSIntegrationTools))
    }

    func testEffectiveToolsetResolve_threadsMacOSPolicy_autovisorOnly() throws {
        var policy = MacOSIntegrationPolicy.default
        policy.masterEnabled = true
        policy.calendar.enabled = true
        policy.calendar.read = .allow
        policy.reminders.enabled = true
        policy.reminders.read = .ask
        policy.contacts.enabled = true
        policy.contacts.read = .allow

        let avTeam = TeamTemplateFactory.autovisor()
        let avRole = try XCTUnwrap(avTeam.nonSupervisorRoles.first)

        // Default parameter (`macOSPolicy: .default`) omits all three tools.
        let defaultResolved = EffectiveToolset.resolve(
            role: avRole, team: avTeam, allTeams: [avTeam], storage: .defaultStorage,
            selectedScheme: nil, isVisionConfigured: false, approval: .available,
            autovisorTeamPolicy: .unrestricted)
        XCTAssertTrue(Set(defaultResolved.map(\.name)).isDisjoint(with: ToolNames.macOSIntegrationTools))

        // Interactive pass (`humanPresent == true`): all three appear in deterministic tail order,
        // surviving default-storage filtering.
        let interactiveResolved = EffectiveToolset.resolve(
            role: avRole, team: avTeam, allTeams: [avTeam], storage: .defaultStorage,
            selectedScheme: nil, isVisionConfigured: false, approval: .available,
            autovisorTeamPolicy: .unrestricted, macOSPolicy: policy)
        XCTAssertEqual(
            interactiveResolved.suffix(3).map(\.name),
            [ToolNames.macOSCalendar, ToolNames.macOSReminders, ToolNames.macOSContacts])

        // Background pass (`humanPresent == false`): `.allow` Calendar & Contacts appear, `.ask` Reminders omitted.
        let bgApproval = ToolApprovalAvailability(bashMode: .manual, computerUseMode: .manual, humanPresent: false)
        let bgResolved = EffectiveToolset.resolve(
            role: avRole, team: avTeam, allTeams: [avTeam], storage: .defaultStorage,
            selectedScheme: nil, isVisionConfigured: false, approval: bgApproval,
            autovisorTeamPolicy: .unrestricted, macOSPolicy: policy)
        let bgNames = Set(bgResolved.map(\.name))
        XCTAssertTrue(bgNames.contains(ToolNames.macOSCalendar))
        XCTAssertFalse(bgNames.contains(ToolNames.macOSReminders))
        XCTAssertTrue(bgNames.contains(ToolNames.macOSContacts))

        // Regular worker role NEVER receives macOS tools even when planted in `toolIDs`.
        let worker = TeamRoleDefinition(
            id: "swe", name: "Engineer", prompt: "",
            toolIDs: [ToolNames.readFile, ToolNames.macOSCalendar, ToolNames.macOSReminders, ToolNames.macOSContacts],
            usePlanningPhase: false,
            dependencies: RoleDependencies(),
            isSystemRole: true, systemRoleID: "software_engineer"
        )
        let workerTeam = Team(
            id: "t", name: "T", roles: [worker], artifacts: [],
            settings: TeamSettings(), graphLayout: TeamGraphLayout())
        let workerResolved = EffectiveToolset.resolve(
            role: worker, team: workerTeam, allTeams: [workerTeam], storage: .defaultStorage,
            selectedScheme: nil, isVisionConfigured: false, approval: .available,
            autovisorTeamPolicy: .unrestricted, macOSPolicy: policy)
        XCTAssertTrue(Set(workerResolved.map(\.name)).isDisjoint(with: ToolNames.macOSIntegrationTools))
    }

    // MARK: - Dynamic schema narrowing

    func testDynamicBuildSchema_narrowsActionEnum() {
        var policy = MacOSIntegrationPolicy.default
        XCTAssertNil(MacOSCalendarTool.buildSchema(policy: policy, humanPresent: true))
        XCTAssertNil(MacOSRemindersTool.buildSchema(policy: policy, humanPresent: true))
        XCTAssertNil(MacOSContactsTool.buildSchema(policy: policy, humanPresent: true))

        policy.masterEnabled = true
        policy.calendar.enabled = true
        policy.calendar.read = .allow
        policy.calendar.create = .off
        policy.calendar.modify = .off
        policy.calendar.delete = .ask

        let bgSchema = MacOSCalendarTool.buildSchema(policy: policy, humanPresent: false)
        XCTAssertEqual(bgSchema?.parameters.properties?["action"]?.enumValues, ["list_calendars", "list_events", "search_events"])

        let fgSchema = MacOSCalendarTool.buildSchema(policy: policy, humanPresent: true)
        XCTAssertEqual(fgSchema?.parameters.properties?["action"]?.enumValues, ["list_calendars", "list_events", "search_events", "delete_event"])
    }

    func testDynamicBuildSchema_readOnlyOmitsWritePropsAndCleansCopyAndFallbackErrors() async throws {
        var policy = MacOSIntegrationPolicy.default
        policy.masterEnabled = true
        policy.calendar.enabled = true
        policy.calendar.read = .allow
        policy.calendar.create = .off
        policy.calendar.modify = .off
        policy.calendar.delete = .off
        policy.reminders.enabled = true
        policy.reminders.read = .allow
        policy.reminders.create = .off
        policy.reminders.modify = .off
        policy.reminders.delete = .off
        policy.contacts.enabled = true
        policy.contacts.read = .allow

        let calRO = try XCTUnwrap(MacOSCalendarTool.buildSchema(policy: policy, humanPresent: false))
        XCTAssertEqual(calRO.description, "Read macOS Calendar events.")
        XCTAssertEqual(
            Set((calRO.parameters.properties ?? [:]).keys),
            ["action", "calendar_name", "window", "start", "end", "query", "limit"]
        )
        let calROText = ([calRO.description] + (calRO.parameters.properties?.values.compactMap(\.description) ?? []))
            .joined(separator: "\n")
        for forbidden in ["EventKit", "Autovisor only", "create_event", "update_event", "delete_event", "default"] {
            XCTAssertFalse(calROText.contains(forbidden), "read-only calendar schema must not contain '\(forbidden)': \(calROText)")
        }

        // Read + delete Calendar exposes `id` naming only `delete_event` (never withheld `update_event`).
        policy.calendar.delete = .ask
        let calDel = try XCTUnwrap(MacOSCalendarTool.buildSchema(policy: policy, humanPresent: true))
        XCTAssertEqual(calDel.description, "Manage macOS Calendar events.")
        let idDescription = try XCTUnwrap(calDel.parameters.properties?["id"]?.description)
        XCTAssertTrue(idDescription.contains("delete_event"), idDescription)
        XCTAssertFalse(idDescription.contains("update_event"), idDescription)
        XCTAssertNil(calDel.parameters.properties?["title"])
        XCTAssertNil(calDel.parameters.properties?["location"])

        // Read-only Reminders omits write-only properties and withheld action mentions.
        let remRO = try XCTUnwrap(MacOSRemindersTool.buildSchema(policy: policy, humanPresent: false))
        XCTAssertEqual(remRO.description, "Read macOS Reminders.")
        XCTAssertEqual(
            Set((remRO.parameters.properties ?? [:]).keys),
            ["action", "list_name", "include_completed", "window", "query", "limit"]
        )
        let remROText = ([remRO.description] + (remRO.parameters.properties?.values.compactMap(\.description) ?? []))
            .joined(separator: "\n")
        for forbidden in [
            "EventKit", "Autovisor only", "create_reminder", "complete_reminder",
            "update_reminder", "delete_reminder", "default",
        ] {
            XCTAssertFalse(remROText.contains(forbidden), "read-only reminders schema must not contain '\(forbidden)': \(remROText)")
        }

        // Contacts schema omits `(Autovisor only)` and restated defaults.
        let conSchema = try XCTUnwrap(MacOSContactsTool.buildSchema(policy: policy, humanPresent: false))
        XCTAssertEqual(conSchema.description, "Read macOS Contacts records and groups.")
        let conText = ([conSchema.description] + (conSchema.parameters.properties?.values.compactMap(\.description) ?? []))
            .joined(separator: "\n")
        XCTAssertFalse(conText.contains("Autovisor only"), conText)
        XCTAssertFalse(conText.contains("default"), conText)

        // notAutovisorError names "your tool list", never "system prompt".
        let deniedNonAV = MacOSIntegrationArgumentParser.notAutovisorError(toolName: ToolNames.macOSCalendar, args: [:])
        XCTAssertTrue(deniedNonAV.outputJSON.contains("your tool list"), deniedNonAV.outputJSON)
        XCTAssertFalse(deniedNonAV.outputJSON.contains("system prompt"), deniedNonAV.outputJSON)

        // Fallback unknown-action errors list only allowed actions for the live policy.
        policy.calendar.delete = .off
        let roContext = makeContext(policy: policy)
        let calBad = await MacOSCalendarTool(adapter: FakeCalendarAdapter()).handle(context: roContext, args: ["action": "bogus"])
        XCTAssertTrue(calBad.isError)
        XCTAssertTrue(calBad.outputJSON.contains("list_calendars, list_events, search_events"), calBad.outputJSON)
        XCTAssertFalse(calBad.outputJSON.contains("delete_event"), calBad.outputJSON)

        let remBad = await MacOSRemindersTool(adapter: FakeRemindersAdapter()).handle(context: roContext, args: ["action": "bogus"])
        XCTAssertTrue(remBad.isError)
        XCTAssertTrue(remBad.outputJSON.contains("list_lists, list_reminders, search_reminders"), remBad.outputJSON)
        XCTAssertFalse(remBad.outputJSON.contains("create_reminder"), remBad.outputJSON)
    }

    // MARK: - Calendar CRUD & allowlist & limit

    func testCalendarTool_allActionsAndLimitClampingAndAllowlist() async throws {
        let fake = FakeCalendarAdapter()
        var policy = MacOSIntegrationPolicy.default
        policy.masterEnabled = true
        policy.calendar.enabled = true
        policy.calendar.delete = .ask
        policy.calendar.allowlistScope = .selectedOnly
        policy.calendarNames = ["Work"]
        let tool = MacOSCalendarTool(adapter: fake, nowProvider: { Self.fixedNow }, timeZone: Self.utc)
        let context = makeContext(policy: policy)

        // list_calendars filters by allowlist
        let listed = await tool.handle(context: context, args: ["action": "list_calendars"])
        XCTAssertFalse(listed.isError)
        let calData = try XCTUnwrap((try parseOutput(listed))["data"] as? [String: Any])
        let calendars = try XCTUnwrap(calData["calendars"] as? [[String: Any]])
        XCTAssertEqual(calendars.map { $0["title"] as? String }, ["Work"])

        // create_event in allowed calendar succeeds
        let created = await tool.handle(context: context, args: [
            "action": "create_event",
            "title": "Standup",
            "calendar_name": "Work",
            "start": "2026-05-01T22:00:00Z",
            "end": "2026-05-01T22:30:00Z",
        ])
        XCTAssertFalse(created.isError, created.outputJSON)
        let createdEvent = try XCTUnwrap(((try parseOutput(created))["data"] as? [String: Any])?["event"] as? [String: Any])
        let eventID = try XCTUnwrap(createdEvent["id"] as? String)

        // create_event in disallowed calendar fails
        let deniedCreate = await tool.handle(context: context, args: [
            "action": "create_event",
            "title": "Private",
            "calendar_name": "Personal",
            "start": "2026-05-01T22:15:00Z",
            "end": "2026-05-01T22:45:00Z",
        ])
        XCTAssertTrue(deniedCreate.isError)

        // list_events with window: today & clamped limit 999
        let eventsResult = await tool.handle(context: context, args: [
            "action": "list_events",
            "window": "today",
            "limit": 999,
        ])
        XCTAssertFalse(eventsResult.isError)
        let meta = try XCTUnwrap((try parseOutput(eventsResult))["meta"] as? [String: Any])
        let warnings = meta["warnings"] as? [String] ?? []
        XCTAssertTrue(warnings.contains { $0.contains("200") })

        // invalid limit <= 0 returns error
        let badLimit = await tool.handle(context: context, args: ["action": "list_events", "limit": 0])
        XCTAssertTrue(badLimit.isError)

        // invalid date range returns error
        let badRange = await tool.handle(context: context, args: [
            "action": "list_events",
            "start": "2026-05-10T22:00:00Z",
            "end": "2026-05-01T22:00:00Z",
        ])
        XCTAssertTrue(badRange.isError)

        // search_events
        let searchResult = await tool.handle(context: context, args: [
            "action": "search_events",
            "query": "standup",
            "window": "next_7_days",
        ])
        XCTAssertFalse(searchResult.isError)

        // update_event
        let updResult = await tool.handle(context: context, args: [
            "action": "update_event",
            "id": eventID,
            "title": "Standup v2",
        ])
        XCTAssertFalse(updResult.isError, updResult.outputJSON)

        // delete_event
        let delResult = await tool.handle(context: context, args: [
            "action": "delete_event",
            "id": eventID,
        ])
        XCTAssertFalse(delResult.isError, delResult.outputJSON)
    }

    // MARK: - Reminders CRUD

    func testRemindersTool_allActionsAndPriorityValidation() async throws {
        let fake = FakeRemindersAdapter()
        var policy = MacOSIntegrationPolicy.default
        policy.masterEnabled = true
        policy.reminders.enabled = true
        policy.reminders.delete = .ask
        let tool = MacOSRemindersTool(adapter: fake, nowProvider: { Self.fixedNow }, timeZone: Self.utc)
        let context = makeContext(policy: policy)

        let lists = await tool.handle(context: context, args: ["action": "list_lists"])
        XCTAssertFalse(lists.isError)

        let badPriority = await tool.handle(context: context, args: [
            "action": "create_reminder",
            "title": "Bad",
            "priority": 42,
        ])
        XCTAssertTrue(badPriority.isError)

        let created = await tool.handle(context: context, args: [
            "action": "create_reminder",
            "title": "Buy coffee",
            "list_name": "Inbox",
            "priority": 1,
        ])
        XCTAssertFalse(created.isError, created.outputJSON)
        let remID = try XCTUnwrap((((try parseOutput(created))["data"] as? [String: Any])?["reminder"] as? [String: Any])?["id"] as? String)

        let listed = await tool.handle(context: context, args: ["action": "list_reminders"])
        XCTAssertFalse(listed.isError)

        let searched = await tool.handle(context: context, args: ["action": "search_reminders", "query": "coffee"])
        XCTAssertFalse(searched.isError)

        let completed = await tool.handle(context: context, args: ["action": "complete_reminder", "id": remID])
        XCTAssertFalse(completed.isError)

        let updated = await tool.handle(context: context, args: ["action": "update_reminder", "id": remID, "title": "Buy espresso"])
        XCTAssertFalse(updated.isError)

        let deleted = await tool.handle(context: context, args: ["action": "delete_reminder", "id": remID])
        XCTAssertFalse(deleted.isError)
    }

    // MARK: - Contacts read-only

    func testContactsTool_readOnlyActionsAndMissingContact() async throws {
        let fake = FakeContactsAdapter()
        let tool = MacOSContactsTool(adapter: fake)
        var policy = MacOSIntegrationPolicy.default
        policy.masterEnabled = true
        policy.contacts.enabled = true
        let context = makeContext(policy: policy)

        let search = await tool.handle(context: context, args: ["action": "search_contacts", "query": "Ada"])
        XCTAssertFalse(search.isError)

        let detail = await tool.handle(context: context, args: ["action": "get_contact", "id": "c-1"])
        XCTAssertFalse(detail.isError)

        let missing = await tool.handle(context: context, args: ["action": "get_contact", "id": "nope"])
        XCTAssertTrue(missing.isError)

        let groups = await tool.handle(context: context, args: ["action": "list_groups"])
        XCTAssertFalse(groups.isError)

        let invalid = await tool.handle(context: context, args: ["action": "delete_contact", "id": "c-1"])
        XCTAssertTrue(invalid.isError)
    }

    // MARK: - Inert adapters produce stable English errors

    func testInertAdapters_statusUnavailableAndStableEnglishErrors() async {
        let inert = MacOSSystemAdapters.inert
        XCTAssertEqual(inert.calendar.authorizationStatus(), .unavailable)
        XCTAssertEqual(inert.reminders.authorizationStatus(), .unavailable)
        XCTAssertEqual(inert.contacts.authorizationStatus(), .unavailable)

        let requestCal = await inert.calendar.requestAccess()
        XCTAssertEqual(requestCal, .unavailable)

        do {
            _ = try await inert.calendar.listCalendars()
            XCTFail("Expected unavailable error")
        } catch let error as MacOSAdapterError {
            XCTAssertEqual(error, .unavailable(integration: .calendar))
            XCTAssertFalse(error.message.isEmpty)
        } catch {
            XCTFail("Unexpected error type: \(error)")
        }

        // Exercise remaining Inert methods & bundle helpers + all error & status variants.
        for kind in MacOSIntegrationKind.allCases {
            XCTAssertEqual(inert.authorizationStatus(for: kind), .unavailable)
            let requested = await inert.requestAccess(for: kind)
            XCTAssertEqual(requested, .unavailable)
        }
        let d0 = Self.fixedNow
        let defaultCal = await inert.calendar.defaultCalendarName()
        let defaultRem = await inert.reminders.defaultListName()
        XCTAssertNil(defaultCal)
        XCTAssertNil(defaultRem)
        do { _ = try await inert.calendar.event(id: "1"); XCTFail() } catch is MacOSAdapterError {} catch { XCTFail() }
        do { _ = try await inert.calendar.listEvents(start: d0, end: d0, calendarNames: nil); XCTFail() } catch is MacOSAdapterError {} catch { XCTFail() }
        do { _ = try await inert.calendar.searchEvents(query: "q", start: d0, end: d0, calendarNames: nil); XCTFail() } catch is MacOSAdapterError {} catch { XCTFail() }
        do { _ = try await inert.calendar.createEvent(.init(title: "t", startDate: d0, endDate: d0, isAllDay: false)); XCTFail() } catch is MacOSAdapterError {} catch { XCTFail() }
        do { _ = try await inert.calendar.updateEvent(id: "1", patch: .init()); XCTFail() } catch is MacOSAdapterError {} catch { XCTFail() }
        do { try await inert.calendar.deleteEvent(id: "1"); XCTFail() } catch is MacOSAdapterError {} catch { XCTFail() }
        do { _ = try await inert.reminders.listLists(); XCTFail() } catch is MacOSAdapterError {} catch { XCTFail() }
        do { _ = try await inert.reminders.reminder(id: "1"); XCTFail() } catch is MacOSAdapterError {} catch { XCTFail() }
        do { _ = try await inert.reminders.listReminders(listNames: nil, includeCompleted: false, dueStart: nil, dueEnd: nil); XCTFail() } catch is MacOSAdapterError {} catch { XCTFail() }
        do { _ = try await inert.reminders.searchReminders(query: "q", listNames: nil, includeCompleted: false); XCTFail() } catch is MacOSAdapterError {} catch { XCTFail() }
        do { _ = try await inert.reminders.createReminder(.init(title: "t")); XCTFail() } catch is MacOSAdapterError {} catch { XCTFail() }
        do { _ = try await inert.reminders.updateReminder(id: "1", patch: .init()); XCTFail() } catch is MacOSAdapterError {} catch { XCTFail() }
        do { _ = try await inert.reminders.completeReminder(id: "1", completed: true); XCTFail() } catch is MacOSAdapterError {} catch { XCTFail() }
        do { try await inert.reminders.deleteReminder(id: "1"); XCTFail() } catch is MacOSAdapterError {} catch { XCTFail() }
        do { _ = try await inert.contacts.searchContacts(query: "q"); XCTFail() } catch is MacOSAdapterError {} catch { XCTFail() }
        do { _ = try await inert.contacts.getContact(id: "1"); XCTFail() } catch is MacOSAdapterError {} catch { XCTFail() }
        do { _ = try await inert.contacts.listGroups(); XCTFail() } catch is MacOSAdapterError {} catch { XCTFail() }

        for status in [
            MacOSPermissionStatus.notDetermined, .authorized, .writeOnly, .denied, .restricted, .unavailable,
        ] {
            XCTAssertFalse(status.displayName.isEmpty)
        }
        let errors: [(MacOSAdapterError, ToolErrorCode)] = [
            (.unavailable(integration: .calendar), .commandFailed),
            (.permissionDenied(integration: .reminders), .permissionDenied),
            (.permissionRestricted(integration: .contacts), .permissionDenied),
            (.notFound(entity: "Event", id: "1"), .commandFailed),
            (.containerNotFound(kind: "Calendar", name: "X"), .commandFailed),
            (.readOnlyContainer(name: "Holidays"), .permissionDenied),
            (.invalidDateRange, .invalidArgs),
            (.operationFailed(operation: "save"), .commandFailed),
        ]
        for (error, code) in errors {
            XCTAssertEqual(error.errorCode, code)
            XCTAssertFalse(error.message.isEmpty)
        }
    }

    // MARK: - Parser & handler edge cases (date-only end, DST all-day, null limit, priority, blank strings, URL)

    func testArgumentParserAndHandlers_edgeCasesAndBugFixes() async throws {
        // JSON null limit defaults cleanly; explicit valid limit passes; non-int limit rejects.
        let nullLim = try MacOSIntegrationArgumentParser.parseLimit(["limit": NSNull()])
        XCTAssertEqual(nullLim.limit, MacOSIntegrationConstants.defaultLimit)
        let explicitLim = try MacOSIntegrationArgumentParser.parseLimit(["limit": 5])
        XCTAssertEqual(explicitLim.limit, 5)
        XCTAssertFalse(explicitLim.wasClamped)
        XCTAssertThrowsError(try MacOSIntegrationArgumentParser.parseLimit(["limit": "many"]))

        // parseOptionalBool supports Bool, CFBoolean NSNumber, string true/false, null, and rejects invalid.
        XCTAssertNil(try MacOSIntegrationArgumentParser.parseOptionalBool(["flag": NSNull()], "flag"))
        XCTAssertEqual(try MacOSIntegrationArgumentParser.parseOptionalBool(["flag": true], "flag"), true)
        XCTAssertEqual(try MacOSIntegrationArgumentParser.parseOptionalBool(["flag": NSNumber(value: true)], "flag"), true)
        XCTAssertEqual(try MacOSIntegrationArgumentParser.parseOptionalBool(["flag": "TRUE"], "flag"), true)
        XCTAssertEqual(try MacOSIntegrationArgumentParser.parseOptionalBool(["flag": "false"], "flag"), false)
        XCTAssertThrowsError(try MacOSIntegrationArgumentParser.parseOptionalBool(["flag": "maybe"], "flag"))
        XCTAssertThrowsError(try MacOSIntegrationArgumentParser.parseOptionalBool(["flag": NSNumber(value: 2)], "flag"))

        // parseDate supports fractional ISO, standard ISO, local formats, and rejects blank/garbage.
        _ = try MacOSIntegrationArgumentParser.parseDate("2026-05-01T22:30:00.123Z", key: "start", timeZone: Self.utc)
        _ = try MacOSIntegrationArgumentParser.parseDate("2026-05-01T22:30:00", key: "start", timeZone: Self.utc)
        _ = try MacOSIntegrationArgumentParser.parseDate("2026-05-01 22:30", key: "start", timeZone: Self.utc)
        XCTAssertThrowsError(try MacOSIntegrationArgumentParser.parseDate("   ", key: "start", timeZone: Self.utc))
        XCTAssertThrowsError(try MacOSIntegrationArgumentParser.parseDate("not-a-date", key: "start", timeZone: Self.utc))

        // Date-only `end` expands to 23:59:59 so single-day ranges are NOT zero-second windows.
        let singleDay = try MacOSIntegrationArgumentParser.resolveDateRange(
            window: nil, startRaw: "2026-05-01", endRaw: "2026-05-01", now: Self.fixedNow, timeZone: Self.utc)
        XCTAssertEqual(singleDay.end.timeIntervalSince(singleDay.start), 86_399, accuracy: 0.1)

        // Start-only and end-only ranges + default window + invalid window.
        let startOnly = try MacOSIntegrationArgumentParser.resolveDateRange(
            window: nil, startRaw: "2026-05-01", endRaw: nil, now: Self.fixedNow, timeZone: Self.utc)
        XCTAssertEqual(startOnly.end.timeIntervalSince(startOnly.start), 7 * 86_400, accuracy: 0.1)
        let endOnly = try MacOSIntegrationArgumentParser.resolveDateRange(
            window: nil, startRaw: nil, endRaw: "2026-05-10", now: Self.fixedNow, timeZone: Self.utc)
        XCTAssertGreaterThan(endOnly.end, endOnly.start)
        let defaultRange = try MacOSIntegrationArgumentParser.resolveDateRange(
            window: nil, startRaw: nil, endRaw: nil, now: Self.fixedNow, timeZone: Self.utc)
        XCTAssertGreaterThan(defaultRange.end, defaultRange.start)
        XCTAssertThrowsError(try MacOSIntegrationArgumentParser.relativeWindow("next_year", now: Self.fixedNow, timeZone: Self.utc))

        // DST spring-forward day in America/New_York (2026-03-08 is 23 hours long):
        // all-day event without explicit `end` must end at 23:59:59 local time, not 00:59:59 next day!
        let ny = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        let daylightSavingCalendarFake = FakeCalendarAdapter()
        let daylightSavingTool = MacOSCalendarTool(adapter: daylightSavingCalendarFake, timeZone: ny)
        var daylightSavingPolicy = MacOSIntegrationPolicy.default
        daylightSavingPolicy.masterEnabled = true
        daylightSavingPolicy.calendar.enabled = true
        let daylightSavingCreate = await daylightSavingTool.handle(context: makeContext(policy: daylightSavingPolicy), args: [
            "action": "create_event",
            "title": "Spring Forward Day",
            "start": "2026-03-08",
            "all_day": true,
        ])
        XCTAssertFalse(daylightSavingCreate.isError, daylightSavingCreate.outputJSON)
        let createdDaylightSavingEvent = try XCTUnwrap(daylightSavingCalendarFake.events.last)
        XCTAssertEqual(createdDaylightSavingEvent.endDate.timeIntervalSince(createdDaylightSavingEvent.startDate), 23 * 3600 - 1, accuracy: 0.1)

        // Truncation warning in slice.
        let sliced = MacOSIntegrationArgumentParser.slice([1, 2, 3], limit: 2, wasClamped: false)
        XCTAssertEqual(sliced.shown, [1, 2])
        XCTAssertTrue(sliced.meta.truncated)

        // Calendar handler: blank title/id/query, invalid url, empty allowlist reads, move across allowlist,
        // unknown action, missing default calendar, and update invalid range.
        let calFake = FakeCalendarAdapter()
        var policy = MacOSIntegrationPolicy.default
        policy.masterEnabled = true
        policy.calendar.enabled = true
        policy.calendar.delete = .ask
        policy.calendar.allowlistScope = .selectedOnly
        policy.calendarNames = []
        let calTool = MacOSCalendarTool(adapter: calFake, nowProvider: { Self.fixedNow }, timeZone: Self.utc)
        let emptyContext = makeContext(policy: policy)
        func assertError(_ tool: any ToolHandler, _ context: ToolExecutionContext, _ args: [String: Any], expected: Bool, line: UInt = #line) async {
            let result = await tool.handle(context: context, args: args)
            XCTAssertEqual(result.isError, expected, result.outputJSON, line: line)
        }
        await assertError(calTool, emptyContext, ["action": "list_events"], expected: false)
        await assertError(calTool, emptyContext, ["action": "search_events", "query": "x"], expected: false)
        await assertError(calTool, emptyContext, ["action": "list_events", "calendar_name": "Work"], expected: true)
        await assertError(calTool, emptyContext, ["action": "create_event", "title": "   ", "start": "2026-05-01"], expected: true)
        await assertError(calTool, emptyContext, ["action": "create_event", "title": "Ok", "start": "2026-05-01", "url": "not a url"], expected: true)
        await assertError(calTool, emptyContext, ["action": "bad_action"], expected: true)
        await assertError(calTool, emptyContext, ["action": "update_event", "id": "   "], expected: true)
        await assertError(calTool, emptyContext, ["action": "update_event", "id": "missing"], expected: true)
        await assertError(calTool, emptyContext, ["action": "delete_event", "id": "missing"], expected: true)

        policy.calendarNames = ["Work"]
        let workContext = makeContext(policy: policy)
        calFake.defaultName = nil
        await assertError(calTool, workContext, ["action": "create_event", "title": "No default", "start": "2026-05-01T22:00:00Z"], expected: true)
        calFake.defaultName = "Work"
        await assertError(calTool, workContext, ["action": "create_event", "title": "Default cal", "start": "2026-05-01T22:00:00Z", "url": "https://example.com"], expected: false)
        let evID = try XCTUnwrap(calFake.events.last?.id)
        await assertError(calTool, workContext, ["action": "update_event", "id": evID, "calendar_name": "Personal"], expected: true)
        await assertError(calTool, workContext, ["action": "update_event", "id": evID, "title": "   "], expected: true)
        await assertError(calTool, workContext, ["action": "update_event", "id": evID, "start": "2026-05-05T22:00:00Z", "end": "2026-05-04T22:00:00Z"], expected: true)
        await assertError(calTool, workContext, ["action": "update_event", "id": evID, "all_day": true, "end": "2026-05-02", "url": ""], expected: false)
        await assertError(calTool, workContext, ["action": "create_event", "title": "Bad", "start": "2026-05-02T22:00:00Z", "end": "2026-05-01T22:00:00Z"], expected: true)
        await assertError(calTool, workContext, ["action": "create_event", "title": "AllDay", "start": "2026-05-01", "end": "2026-05-02", "all_day": true, "url": "   "], expected: false)

        // Reminders handler: non-int priority rejected, empty allowlist reads, window, due_date clearing,
        // move across allowlist, missing item, unknown action, missing default list.
        let remFake = FakeRemindersAdapter()
        policy.reminders.enabled = true
        policy.reminders.delete = .ask
        policy.reminders.allowlistScope = .selectedOnly
        policy.reminderListNames = []
        let remTool = MacOSRemindersTool(adapter: remFake, nowProvider: { Self.fixedNow }, timeZone: Self.utc)
        let remEmptyContext = makeContext(policy: policy)
        await assertError(remTool, remEmptyContext, ["action": "list_lists"], expected: false)
        await assertError(remTool, remEmptyContext, ["action": "list_reminders"], expected: false)
        await assertError(remTool, remEmptyContext, ["action": "search_reminders", "query": "x"], expected: false)
        await assertError(remTool, remEmptyContext, ["action": "bad_action"], expected: true)
        await assertError(remTool, remEmptyContext, ["action": "complete_reminder", "id": "missing"], expected: true)
        await assertError(remTool, remEmptyContext, ["action": "update_reminder", "id": "missing"], expected: true)
        await assertError(remTool, remEmptyContext, ["action": "delete_reminder", "id": "missing"], expected: true)

        policy.reminderListNames = ["Inbox"]
        let remInboxContext = makeContext(policy: policy)
        remFake.defaultName = nil
        await assertError(remTool, remInboxContext, ["action": "create_reminder", "title": "No def"], expected: true)
        remFake.defaultName = "Inbox"
        await assertError(remTool, remInboxContext, ["action": "create_reminder", "title": "Bad prio", "priority": "high"], expected: true)
        await assertError(remTool, remInboxContext, ["action": "create_reminder", "title": "Pay bill", "due_date": "2026-05-01T22:00:00Z", "priority": NSNull()], expected: false)
        let remID = try XCTUnwrap(remFake.reminders.last?.id)
        await assertError(remTool, remInboxContext, ["action": "list_reminders", "window": "today"], expected: false)
        await assertError(remTool, remInboxContext, ["action": "list_reminders", "list_name": "Inbox"], expected: false)
        await assertError(remTool, remInboxContext, ["action": "create_reminder", "title": "Explicit list", "list_name": "Inbox"], expected: false)
        await assertError(remTool, remInboxContext, ["action": "complete_reminder", "id": remID, "completed": true], expected: false)
        await assertError(remTool, remInboxContext, ["action": "update_reminder", "id": remID, "due_date": ""], expected: false)
        await assertError(remTool, remInboxContext, ["action": "update_reminder", "id": remID, "due_date": "2026-05-02T22:00:00Z", "priority": 5], expected: false)
        await assertError(remTool, remInboxContext, ["action": "update_reminder", "id": remID, "list_name": "Secret"], expected: true)
        await assertError(remTool, remInboxContext, ["action": "delete_reminder", "id": remID], expected: false)

        // Default init nowProvider exercises default closure too.
        _ = MacOSCalendarTool().nowProvider()
        _ = MacOSRemindersTool().nowProvider()

        // buildSchema when enabled for reminders & contacts.
        policy.contacts.enabled = true
        XCTAssertNotNil(MacOSRemindersTool.buildSchema(policy: policy, humanPresent: true))
        XCTAssertNotNil(MacOSContactsTool.buildSchema(policy: policy, humanPresent: true))
    }

    func testT26AndT17c_boolCoercionActionCasingWindowConflictAndSchemaBounds() async throws {
        // parseOptionalBool aligns with coerceBool ("1"/"yes"/1/"0"/"no"/0).
        XCTAssertEqual(try MacOSIntegrationArgumentParser.parseOptionalBool(["flag": "1"], "flag"), true)
        XCTAssertEqual(try MacOSIntegrationArgumentParser.parseOptionalBool(["flag": "yes"], "flag"), true)
        XCTAssertEqual(try MacOSIntegrationArgumentParser.parseOptionalBool(["flag": 1], "flag"), true)
        XCTAssertEqual(try MacOSIntegrationArgumentParser.parseOptionalBool(["flag": "0"], "flag"), false)
        XCTAssertEqual(try MacOSIntegrationArgumentParser.parseOptionalBool(["flag": "no"], "flag"), false)
        XCTAssertEqual(try MacOSIntegrationArgumentParser.parseOptionalBool(["flag": 0], "flag"), false)

        // Combining window with start or end is refused with actionable wording.
        XCTAssertThrowsError(
            try MacOSIntegrationArgumentParser.resolveDateRange(
                window: "today", startRaw: "2026-05-01", endRaw: nil,
                now: Self.fixedNow, timeZone: Self.utc)
        ) { error in
            XCTAssertTrue(
                error.localizedDescription.contains("Send either window or start/end, not both."),
                error.localizedDescription)
        }
        XCTAssertThrowsError(
            try MacOSIntegrationArgumentParser.resolveDateRange(
                window: "today", startRaw: nil, endRaw: "2026-05-02",
                now: Self.fixedNow, timeZone: Self.utc))

        // Uppercase/padded action names work across all three tools.
        let cal = MacOSCalendarTool(adapter: FakeCalendarAdapter(), nowProvider: { Self.fixedNow }, timeZone: Self.utc)
        let rem = MacOSRemindersTool(adapter: FakeRemindersAdapter(), nowProvider: { Self.fixedNow }, timeZone: Self.utc)
        let con = MacOSContactsTool(adapter: FakeContactsAdapter())
        var allEnabledPolicy = MacOSIntegrationPolicy.default
        allEnabledPolicy.masterEnabled = true
        allEnabledPolicy.calendar.enabled = true
        allEnabledPolicy.reminders.enabled = true
        allEnabledPolicy.contacts.enabled = true
        let context = makeContext(policy: allEnabledPolicy)

        let calResult = await cal.handle(context: context, args: ["action": " LIST_CALENDARS "])
        XCTAssertFalse(calResult.isError, calResult.outputJSON)
        let remResult = await rem.handle(context: context, args: ["action": " LIST_LISTS "])
        XCTAssertFalse(remResult.isError, remResult.outputJSON)
        let conResult = await con.handle(context: context, args: ["action": " LIST_GROUPS "])
        XCTAssertFalse(conResult.isError, conResult.outputJSON)

        // Calendar list_events refuses window + start together.
        let conflictResult = await cal.handle(context: context, args: [
            "action": "list_events",
            "window": "today",
            "start": "2026-05-01",
        ])
        XCTAssertTrue(conflictResult.isError, conflictResult.outputJSON)
        XCTAssertTrue(conflictResult.outputJSON.contains("Send either window or start/end, not both."), conflictResult.outputJSON)

        // Schema integer bounds (T17c).
        for schema in [MacOSCalendarTool.schema, MacOSRemindersTool.schema, MacOSContactsTool.schema] {
            let limitProp = schema.parameters.properties?["limit"]
            XCTAssertEqual(limitProp?.minimum, 1, schema.name)
            XCTAssertEqual(limitProp?.maximum, 200, schema.name)
        }
        let priorityProp = MacOSRemindersTool.schema.parameters.properties?["priority"]
        XCTAssertEqual(priorityProp?.minimum, 0)
        XCTAssertEqual(priorityProp?.maximum, 9)
    }

    func testHandlers_refuseRawInputActionFallback_andEnforceDefenseInDepthPolicy() async throws {
        let calFake = FakeCalendarAdapter()
        let remFake = FakeRemindersAdapter()
        let conFake = FakeContactsAdapter()
        let cal = MacOSCalendarTool(adapter: calFake, nowProvider: { Self.fixedNow }, timeZone: Self.utc)
        let rem = MacOSRemindersTool(adapter: remFake, nowProvider: { Self.fixedNow }, timeZone: Self.utc)
        let con = MacOSContactsTool(adapter: conFake)

        var enabledPolicy = MacOSIntegrationPolicy.default
        enabledPolicy.masterEnabled = true
        enabledPolicy.calendar.enabled = true
        enabledPolicy.reminders.enabled = true
        enabledPolicy.contacts.enabled = true
        let enabledContext = makeContext(policy: enabledPolicy)

        // 1. Bare prose (`__raw_input__`) and non-string action must NEVER execute any action.
        for (tool, rawAction) in [
            (cal as any ToolHandler, "list_events"),
            (rem as any ToolHandler, "list_lists"),
            (con as any ToolHandler, "list_groups"),
        ] {
            let bareResult = await tool.handle(context: enabledContext, args: [ToolRuntime.rawInputKey: rawAction])
            XCTAssertTrue(bareResult.isError, "\(type(of: tool).name) must refuse __raw_input__")
            XCTAssertTrue(bareResult.outputJSON.contains(ToolErrorCode.invalidArgs.rawValue), bareResult.outputJSON)

            let nestedJSONResult = await tool.handle(
                context: enabledContext,
                args: [ToolRuntime.rawInputKey: #"{"action":"\#(rawAction)"}"#]
            )
            XCTAssertTrue(nestedJSONResult.isError, "\(type(of: tool).name) must refuse JSON in __raw_input__")
            XCTAssertTrue(nestedJSONResult.outputJSON.contains(ToolErrorCode.invalidArgs.rawValue), nestedJSONResult.outputJSON)

            let nonStringResult = await tool.handle(context: enabledContext, args: ["action": 42])
            XCTAssertTrue(nonStringResult.isError)
            XCTAssertTrue(nonStringResult.outputJSON.contains(ToolErrorCode.invalidArgs.rawValue), nonStringResult.outputJSON)
        }

        // 2. Defense-in-depth: masterEnabled == false refuses all three handlers with MACOS_DENIED.
        let masterOffContext = makeContext(policy: .default)
        for (tool, args) in [
            (cal as any ToolHandler, ["action": "list_calendars"]),
            (rem as any ToolHandler, ["action": "list_lists"]),
            (con as any ToolHandler, ["action": "list_groups"]),
        ] {
            let result = await tool.handle(context: masterOffContext, args: args)
            XCTAssertTrue(result.isError)
            XCTAssertTrue(result.outputJSON.contains(ToolErrorCode.macOSDenied.rawValue), result.outputJSON)
        }

        // 3. Defense-in-depth: integration.enabled == false refuses with MACOS_DENIED.
        var intOffPolicy = MacOSIntegrationPolicy.default
        intOffPolicy.masterEnabled = true
        let intOffContext = makeContext(policy: intOffPolicy)
        for (tool, args) in [
            (cal as any ToolHandler, ["action": "list_calendars"]),
            (rem as any ToolHandler, ["action": "list_lists"]),
            (con as any ToolHandler, ["action": "list_groups"]),
        ] {
            let result = await tool.handle(context: intOffContext, args: args)
            XCTAssertTrue(result.isError)
            XCTAssertTrue(result.outputJSON.contains(ToolErrorCode.macOSDenied.rawValue), result.outputJSON)
        }

        // 4. Defense-in-depth: `.off` action axis refuses even in Read-Only mode (and Contacts read == .off).
        var readOnlyPolicy = MacOSIntegrationPolicy.default
        readOnlyPolicy.masterEnabled = true
        readOnlyPolicy.calendar.enabled = true
        readOnlyPolicy.calendar.read = .allow
        readOnlyPolicy.calendar.create = .off
        readOnlyPolicy.calendar.modify = .off
        readOnlyPolicy.calendar.delete = .off
        readOnlyPolicy.reminders.enabled = true
        readOnlyPolicy.reminders.read = .allow
        readOnlyPolicy.reminders.create = .off
        readOnlyPolicy.reminders.modify = .off
        readOnlyPolicy.reminders.delete = .off
        readOnlyPolicy.contacts.enabled = true
        readOnlyPolicy.contacts.read = .off
        let roContext = makeContext(policy: readOnlyPolicy)

        let calCreateOff = await cal.handle(
            context: roContext,
            args: ["action": "CREATE_EVENT", "title": "Sneaky", "start": "2026-05-01T22:00:00Z"])
        XCTAssertTrue(calCreateOff.isError)
        XCTAssertTrue(calCreateOff.outputJSON.contains(ToolErrorCode.macOSDenied.rawValue), calCreateOff.outputJSON)
        XCTAssertTrue(calFake.events.isEmpty, "adapter must never be called when axis is .off")

        let remCreateOff = await rem.handle(
            context: roContext,
            args: ["action": "create_reminder", "title": "Sneaky"])
        XCTAssertTrue(remCreateOff.isError)
        XCTAssertTrue(remCreateOff.outputJSON.contains(ToolErrorCode.macOSDenied.rawValue), remCreateOff.outputJSON)
        XCTAssertTrue(remFake.reminders.isEmpty, "adapter must never be called when axis is .off")

        let conReadOff = await con.handle(context: roContext, args: ["action": "list_groups"])
        XCTAssertTrue(conReadOff.isError)
        XCTAssertTrue(conReadOff.outputJSON.contains(ToolErrorCode.macOSDenied.rawValue), conReadOff.outputJSON)
    }

    // MARK: - Testable EventKit & Contacts adapters over backend seams (zero TCC prompts)

    func testEventKitCalendarAdapter_authEmptyArrayReadOnlySourceAndCrud() async throws {
        XCTAssertEqual(MacOSAdapterHelpers.mapEKStatus(.notDetermined), .notDetermined)
        XCTAssertEqual(MacOSAdapterHelpers.mapEKStatus(.fullAccess), .authorized)
        XCTAssertEqual(MacOSAdapterHelpers.mapEKStatus(.writeOnly), .writeOnly)
        XCTAssertEqual(MacOSAdapterHelpers.mapEKStatus(.denied), .denied)
        XCTAssertEqual(MacOSAdapterHelpers.mapEKStatus(.restricted), .restricted)
        XCTAssertEqual(MacOSAdapterHelpers.mapCNStatus(.notDetermined), .notDetermined)
        XCTAssertEqual(MacOSAdapterHelpers.mapCNStatus(.authorized), .authorized)
        XCTAssertEqual(MacOSAdapterHelpers.mapCNStatus(.denied), .denied)
        XCTAssertEqual(MacOSAdapterHelpers.mapCNStatus(.restricted), .restricted)

        let backend = FakeEKBackend()
        let adapter = EventKitCalendarAdapter(backend: backend)

        // Denied / restricted / throwing requestAccess
        backend.calStatus = .denied
        let deniedSt = await adapter.requestAccess()
        XCTAssertEqual(deniedSt, .denied)
        let nilDefCal = await adapter.defaultCalendarName()
        XCTAssertNil(nilDefCal)
        do { _ = try await adapter.listCalendars(); XCTFail() } catch MacOSAdapterError.permissionDenied(.calendar) {}

        backend.calStatus = .restricted
        let restrictedSt = await adapter.requestAccess()
        XCTAssertEqual(restrictedSt, .restricted)
        do { _ = try await adapter.listCalendars(); XCTFail() } catch MacOSAdapterError.permissionRestricted(.calendar) {}

        backend.calStatus = .notDetermined
        backend.requestThrows = true
        let threwSt = await adapter.requestAccess()
        XCTAssertEqual(threwSt, .denied)
        backend.requestThrows = false
        backend.grantAccess = false
        let notGrantedSt = await adapter.requestAccess()
        XCTAssertEqual(notGrantedSt, .notDetermined)
        backend.grantAccess = true

        // .writeOnly allows createEvent using default calendar even when fetchContainers returns empty!
        backend.calStatus = .writeOnly
        backend.eventContainers = []
        backend.defaultEventContainer = EventKitContainerSnapshot(
            id: "def", title: "Default", source: "iCloud", allowsModifications: true, isDefault: true)
        let woDef = await adapter.defaultCalendarName()
        XCTAssertEqual(woDef, "Default")
        let t0 = Self.fixedNow
        let t1 = t0.addingTimeInterval(1800)
        let woCreated = try await adapter.createEvent(.init(
            title: "WriteOnly Event", calendarName: "Default", startDate: t0, endDate: t1,
            isAllDay: false, location: "Room", notes: "Hi", url: "https://example.com"))
        XCTAssertEqual(woCreated.calendarName, "Default")

        // Full access: listCalendars sorted, empty non-nil calendarNames: [] returns [] WITHOUT calling backend!
        backend.calStatus = .authorized
        backend.eventContainers = [
            .init(id: "c-work", title: "Work", source: "iCloud", allowsModifications: true, isDefault: true),
            .init(id: "c-hol", title: "Holidays", source: "Sub", allowsModifications: false, isDefault: false),
            .init(id: "c-alpha", title: "Alpha", source: "Local", allowsModifications: true, isDefault: false),
        ]
        backend.defaultEventContainer = backend.eventContainers[0]
        let cals = try await adapter.listCalendars()
        XCTAssertEqual(cals.map(\.title), ["Alpha", "Holidays", "Work"])

        backend.fetchEventsCalls = 0
        let empty = try await adapter.listEvents(start: t0, end: t1, calendarNames: [])
        XCTAssertTrue(empty.isEmpty)
        XCTAssertEqual(backend.fetchEventsCalls, 0, "empty non-nil calendarNames must never reach EventKit predicate")
        do { _ = try await adapter.listEvents(start: t1, end: t0, calendarNames: nil); XCTFail() } catch MacOSAdapterError.invalidDateRange {}

        // Create, search (title/location/notes + blank query), read single event
        let ev = try await adapter.createEvent(.init(
            title: "Standup", calendarName: nil, startDate: t0, endDate: t1,
            isAllDay: false, location: "Deck 4", notes: "Bring tea", url: "   "))
        let fetchedEv = try await adapter.event(id: ev.id)
        XCTAssertEqual(fetchedEv?.title, "Standup")
        let byLocation = try await adapter.searchEvents(query: "deck", start: t0, end: t1, calendarNames: ["Work"])
        let byNotes = try await adapter.searchEvents(query: "tea", start: t0, end: t1, calendarNames: nil)
        let byBlank = try await adapter.searchEvents(query: "   ", start: t0, end: t1, calendarNames: nil)
        XCTAssertEqual(byLocation.count, 1)
        XCTAssertEqual(byNotes.count, 1)
        XCTAssertEqual(byBlank.count, 2)

        // Read-only calendar blocks create, update, move-OUT, and delete!
        do {
            _ = try await adapter.createEvent(.init(title: "X", calendarName: "Holidays", startDate: t0, endDate: t1, isAllDay: false))
            XCTFail()
        } catch MacOSAdapterError.readOnlyContainer("Holidays") {}
        do {
            _ = try await adapter.createEvent(.init(title: "X", calendarName: "Ghost", startDate: t0, endDate: t1, isAllDay: false))
            XCTFail()
        } catch MacOSAdapterError.containerNotFound(kind: "Calendar", name: "Ghost") {}
        backend.defaultEventContainer = nil
        do {
            _ = try await adapter.createEvent(.init(title: "X", calendarName: nil, startDate: t0, endDate: t1, isAllDay: false))
            XCTFail()
        } catch MacOSAdapterError.operationFailed {}
        backend.defaultEventContainer = backend.eventContainers[0]
        do {
            _ = try await adapter.createEvent(.init(title: "X", calendarName: "Work", startDate: t1, endDate: t0, isAllDay: false))
            XCTFail()
        } catch MacOSAdapterError.invalidDateRange {}

        backend.events["ro-1"] = MacOSEventRecord(
            id: "ro-1", title: "Holiday", calendarName: "Holidays", startDate: t0, endDate: t1, isAllDay: true)
        do {
            // Regression test: moving OUT of a read-only source calendar to writable "Work" must throw readOnlyContainer!
            _ = try await adapter.updateEvent(id: "ro-1", patch: .init(calendarName: "Work"))
            XCTFail("Expected readOnlyContainer when moving out of read-only calendar")
        } catch MacOSAdapterError.readOnlyContainer("Holidays") {}
        do {
            try await adapter.deleteEvent(id: "ro-1")
            XCTFail()
        } catch MacOSAdapterError.readOnlyContainer("Holidays") {}

        // Update destination read-only, invalid range, clear optional fields, missing id, save errors
        do { _ = try await adapter.updateEvent(id: ev.id, patch: .init(calendarName: "Holidays")); XCTFail() } catch MacOSAdapterError.readOnlyContainer("Holidays") {}
        do { _ = try await adapter.updateEvent(id: ev.id, patch: .init(startDate: t1, endDate: t0)); XCTFail() } catch MacOSAdapterError.invalidDateRange {}
        do { _ = try await adapter.updateEvent(id: "nope", patch: .init(title: "Y")); XCTFail() } catch MacOSAdapterError.notFound {}
        let updated = try await adapter.updateEvent(id: ev.id, patch: .init(
            title: "Standup 2", calendarName: "Alpha", isAllDay: true, location: "", notes: "", url: ""))
        XCTAssertEqual(updated.calendarName, "Alpha")
        XCTAssertNil(updated.location)
        XCTAssertNil(updated.notes)
        XCTAssertNil(updated.url)
        let sameCal = try await adapter.updateEvent(id: ev.id, patch: .init(notes: "kept"))
        XCTAssertEqual(sameCal.notes, "kept")

        backend.events["orphan"] = MacOSEventRecord(id: "orphan", title: "O", calendarName: "Vanished", startDate: t0, endDate: t1, isAllDay: false)
        do { _ = try await adapter.updateEvent(id: "orphan", patch: .init(title: "Z")); XCTFail() } catch MacOSAdapterError.containerNotFound {}

        backend.saveReturnsNil = true
        do { _ = try await adapter.createEvent(.init(title: "N", calendarName: "Work", startDate: t0, endDate: t1, isAllDay: false)); XCTFail() } catch MacOSAdapterError.operationFailed {}
        do { _ = try await adapter.updateEvent(id: ev.id, patch: .init(title: "N")); XCTFail() } catch MacOSAdapterError.notFound {}
        backend.saveReturnsNil = false
        backend.saveThrows = true
        do { _ = try await adapter.createEvent(.init(title: "E", calendarName: "Work", startDate: t0, endDate: t1, isAllDay: false)); XCTFail() } catch MacOSAdapterError.operationFailed {}
        do { _ = try await adapter.updateEvent(id: ev.id, patch: .init(title: "E")); XCTFail() } catch MacOSAdapterError.operationFailed {}
        do { try await adapter.deleteEvent(id: ev.id); XCTFail() } catch MacOSAdapterError.operationFailed {}
        backend.saveThrows = false
        backend.removeReturnsFalse = true
        do { try await adapter.deleteEvent(id: ev.id); XCTFail() } catch MacOSAdapterError.notFound {}
        backend.removeReturnsFalse = false
        do { try await adapter.deleteEvent(id: "nope"); XCTFail() } catch MacOSAdapterError.notFound {}
        try await adapter.deleteEvent(id: ev.id)
        let deletedEv = try await adapter.event(id: ev.id)
        XCTAssertNil(deletedEv)

        // Pure field mappers (cover nil/empty defaults without instantiating EKEventStore).
        let mappedCal = MacOSAdapterHelpers.mapContainerFields(
            id: "c1", title: "Work", sourceTitle: nil, allowsModifications: true, defaultID: "c1")
        XCTAssertEqual(mappedCal.source, "")
        XCTAssertTrue(mappedCal.isDefault)
        let mappedNilEv = MacOSAdapterHelpers.mapEventFields(
            id: nil, title: nil, calendarTitle: nil, startDate: nil, endDate: nil,
            isAllDay: false, location: "", notes: "", url: nil, fallbackDate: Self.fixedNow)
        XCTAssertEqual(mappedNilEv.id, "")
        XCTAssertNil(mappedNilEv.location)
        XCTAssertNil(mappedNilEv.notes)
        let mappedFullEv = MacOSAdapterHelpers.mapEventFields(
            id: "e1", title: "T", calendarTitle: "Work", startDate: Self.fixedNow, endDate: Self.fixedNow,
            isAllDay: true, location: "L", notes: "N", url: URL(string: "https://example.com"))
        XCTAssertEqual(mappedFullEv.location, "L")
        XCTAssertEqual(mappedFullEv.url, "https://example.com")
        let mappedRem = MacOSAdapterHelpers.mapReminderFields(
            id: "r1", title: nil, listTitle: nil, isCompleted: true,
            dueDateComponents: DateComponents(year: 2026, month: 5, day: 1),
            completionDate: Self.fixedNow, priority: 1, notes: "")
        XCTAssertEqual(mappedRem.title, "")
        XCTAssertNotNil(mappedRem.dueDate)
        XCTAssertNil(mappedRem.notes)

        // Exercise searchEvents on nil location/notes + Reminders/Contacts requestAccess prompt closures.
        let bareEv = try await adapter.createEvent(.init(
            title: "Plain", calendarName: "Work", startDate: t0, endDate: t1, isAllDay: false))
        let missSearch = try await adapter.searchEvents(query: "zzznomatch", start: t0, end: t1, calendarNames: nil)
        XCTAssertTrue(missSearch.isEmpty)
        let keptEv = try await adapter.updateEvent(id: bareEv.id, patch: .init(url: "https://example.com"))
        XCTAssertEqual(keptEv.url, "https://example.com")

        // Upgrade from .notDetermined -> .authorized on write
        backend.calStatus = .notDetermined
        backend.grantAccess = true
        _ = try await adapter.createEvent(.init(title: "Upgraded", calendarName: "Work", startDate: t0, endDate: t1, isAllDay: false))
    }

    func testEventKitRemindersAdapter_emptyArrayDueFilteringReadOnlySourceAndCrud() async throws {
        let backend = FakeEKBackend()
        let fixed = Self.fixedNow
        let adapter = EventKitRemindersAdapter(backend: backend, nowProvider: { fixed })
        _ = EventKitRemindersAdapter(backend: backend).nowProvider()

        backend.remStatus = .notDetermined
        let remRequestStatus = await adapter.requestAccess()
        XCTAssertEqual(remRequestStatus, .authorized)
        backend.remStatus = .denied
        let nilDefRem = await adapter.defaultListName()
        XCTAssertNil(nilDefRem)
        do { _ = try await adapter.listLists(); XCTFail() } catch MacOSAdapterError.permissionDenied(.reminders) {}

        backend.remStatus = .authorized
        backend.reminderContainers = [
            .init(id: "l-inbox", title: "Inbox", source: "iCloud", allowsModifications: true, isDefault: true),
            .init(id: "l-ro", title: "SharedRO", source: "iCloud", allowsModifications: false, isDefault: false),
            .init(id: "l-err", title: "Errands", source: "Local", allowsModifications: true, isDefault: false),
        ]
        backend.defaultReminderContainer = backend.reminderContainers[0]
        let defRemTitle = await adapter.defaultListName()
        XCTAssertEqual(defRemTitle, "Inbox")
        let allLists = try await adapter.listLists()
        XCTAssertEqual(allLists.map(\.title), ["Errands", "Inbox", "SharedRO"])

        // Empty non-nil listNames: [] returns [] without reaching EventKit predicate.
        backend.fetchRemindersCalls = 0
        let emptyRems = try await adapter.listReminders(listNames: [], includeCompleted: false, dueStart: nil, dueEnd: nil)
        XCTAssertTrue(emptyRems.isEmpty)
        XCTAssertEqual(backend.fetchRemindersCalls, 0)
        do {
            _ = try await adapter.listReminders(
                listNames: nil, includeCompleted: false,
                dueStart: fixed.addingTimeInterval(100), dueEnd: fixed)
            XCTFail()
        } catch MacOSAdapterError.invalidDateRange {}

        // Create with clamped priority + sorting (dated asc, undated alpha) + due range filtering on incomplete too.
        let r1 = try await adapter.createReminder(.init(title: "B undated", listName: nil, dueDate: nil, priority: 99, notes: "note-b"))
        let r2 = try await adapter.createReminder(.init(title: "A undated", listName: "Inbox", dueDate: nil, priority: -3))
        let r3 = try await adapter.createReminder(.init(title: "Late", listName: "Inbox", dueDate: fixed.addingTimeInterval(7200)))
        let r4 = try await adapter.createReminder(.init(title: "Early", listName: "Inbox", dueDate: fixed.addingTimeInterval(1800)))
        XCTAssertEqual(r1.priority, 9)
        XCTAssertEqual(r2.priority, 0)
        let fetchedR1 = try await adapter.reminder(id: r1.id)
        XCTAssertEqual(fetchedR1?.title, "B undated")

        let sorted = try await adapter.listReminders(listNames: nil, includeCompleted: false, dueStart: nil, dueEnd: nil)
        XCTAssertEqual(sorted.map(\.title), ["Early", "Late", "A undated", "B undated"])

        let inWindow = try await adapter.listReminders(
            listNames: ["Inbox"], includeCompleted: false,
            dueStart: fixed.addingTimeInterval(1000), dueEnd: fixed.addingTimeInterval(3600))
        XCTAssertEqual(inWindow.map(\.title), ["Early"])

        // Complete, uncomplete, search, includeCompleted
        let done = try await adapter.completeReminder(id: r4.id, completed: true)
        XCTAssertTrue(done.isCompleted)
        XCTAssertEqual(done.completionDate, fixed)
        let openAfterDone = try await adapter.listReminders(listNames: nil, includeCompleted: false, dueStart: nil, dueEnd: nil)
        XCTAssertEqual(openAfterDone.count, 3)
        let completedInWin = try await adapter.listReminders(listNames: nil, includeCompleted: true, dueStart: fixed, dueEnd: fixed.addingTimeInterval(3600))
        XCTAssertEqual(completedInWin.map(\.title), ["Early"])
        let undone = try await adapter.completeReminder(id: r4.id, completed: false)
        XCTAssertFalse(undone.isCompleted)
        XCTAssertNil(undone.completionDate)

        let byRemNote = try await adapter.searchReminders(query: "note-b", listNames: nil, includeCompleted: true)
        let byRemBlank = try await adapter.searchReminders(query: "   ", listNames: nil, includeCompleted: true)
        XCTAssertEqual(byRemNote.count, 1)
        XCTAssertEqual(byRemBlank.count, 4)

        // clearDueDate & move & read-only source check on move!
        let cleared = try await adapter.updateReminder(id: r3.id, patch: .init(
            title: "Cleared", listName: "Errands", clearDueDate: true, priority: 12, notes: ""))
        XCTAssertNil(cleared.dueDate)
        XCTAssertEqual(cleared.listName, "Errands")
        XCTAssertEqual(cleared.priority, 9)
        XCTAssertNil(cleared.notes)

        backend.reminders["ro-rem"] = MacOSReminderRecord(id: "ro-rem", title: "RO", listName: "SharedRO", isCompleted: false, priority: 0)
        do { _ = try await adapter.createReminder(.init(title: "X", listName: "SharedRO")); XCTFail() } catch MacOSAdapterError.readOnlyContainer("SharedRO") {}
        do { _ = try await adapter.updateReminder(id: "ro-rem", patch: .init(listName: "Inbox")); XCTFail() } catch MacOSAdapterError.readOnlyContainer("SharedRO") {}
        do { _ = try await adapter.updateReminder(id: r1.id, patch: .init(listName: "SharedRO")); XCTFail() } catch MacOSAdapterError.readOnlyContainer("SharedRO") {}
        do { try await adapter.deleteReminder(id: "ro-rem"); XCTFail() } catch MacOSAdapterError.readOnlyContainer("SharedRO") {}
        do { _ = try await adapter.updateReminder(id: "missing", patch: .init()); XCTFail() } catch MacOSAdapterError.notFound {}
        do { try await adapter.deleteReminder(id: "missing"); XCTFail() } catch MacOSAdapterError.notFound {}
        backend.reminders["orphan"] = MacOSReminderRecord(id: "orphan", title: "O", listName: "Gone", isCompleted: false, priority: 0)
        do { _ = try await adapter.updateReminder(id: "orphan", patch: .init(title: "Z")); XCTFail() } catch MacOSAdapterError.containerNotFound {}

        backend.saveReturnsNil = true
        do { _ = try await adapter.createReminder(.init(title: "N", listName: "Inbox")); XCTFail() } catch MacOSAdapterError.operationFailed {}
        do { _ = try await adapter.updateReminder(id: r1.id, patch: .init(title: "N")); XCTFail() } catch MacOSAdapterError.notFound {}
        backend.saveReturnsNil = false
        backend.saveThrows = true
        do { _ = try await adapter.createReminder(.init(title: "E", listName: "Inbox")); XCTFail() } catch MacOSAdapterError.operationFailed {}
        do { _ = try await adapter.updateReminder(id: r1.id, patch: .init(title: "E")); XCTFail() } catch MacOSAdapterError.operationFailed {}
        do { try await adapter.deleteReminder(id: r1.id); XCTFail() } catch MacOSAdapterError.operationFailed {}
        backend.saveThrows = false
        backend.removeReturnsFalse = true
        do { try await adapter.deleteReminder(id: r1.id); XCTFail() } catch MacOSAdapterError.notFound {}
        backend.removeReturnsFalse = false
        try await adapter.deleteReminder(id: r1.id)
        let deletedR1 = try await adapter.reminder(id: r1.id)
        XCTAssertNil(deletedR1)
    }

    func testContactsStoreAdapter_realCNMutableContactMapping_noNoteKey_andErrors() async throws {
        // Verify CNContactNoteKey is NEVER requested (no Portal capability required).
        let detailKeys = ContactsStoreAdapter.makeDetailKeys().map { "\($0)" }
        XCTAssertFalse(detailKeys.contains(CNContactNoteKey))

        let ada = CNMutableContact()
        ada.givenName = "Ada"
        ada.familyName = "Lovelace"
        ada.nickname = "Countess"
        ada.organizationName = "Analytical Engine"
        ada.jobTitle = "Mathematician"
        ada.emailAddresses = [CNLabeledValue(label: CNLabelWork, value: "ada@example.com" as NSString)]
        ada.phoneNumbers = [CNLabeledValue(label: CNLabelPhoneNumberMain, value: CNPhoneNumber(stringValue: "+15550100"))]
        ada.birthday = DateComponents(year: 1815, month: 12, day: 10)
        ada.urlAddresses = [CNLabeledValue(label: CNLabelURLAddressHomePage, value: "https://example.com" as NSString)]
        let address = CNMutablePostalAddress()
        address.street = "10 St James"
        address.city = "London"
        ada.postalAddresses = [CNLabeledValue(label: CNLabelHome, value: address)]

        let orgOnly = CNMutableContact()
        orgOnly.organizationName = "Acme Corp"
        orgOnly.birthday = DateComponents(month: 7, day: 4) // year omitted -> "--07-04"

        let nameless = CNMutableContact()

        let backend = FakeContactsBackend(
            contacts: [ada, orgOnly, nameless],
            groups: [.init(id: "g2", name: "Work"), .init(id: "g1", name: "Family")]
        )
        let adapter = ContactsStoreAdapter(backend: backend)

        backend.status = .notDetermined
        let conRequestStatus = await adapter.requestAccess()
        XCTAssertEqual(conRequestStatus, .authorized)
        XCTAssertEqual(adapter.authorizationStatus(), .authorized)
        let byEmail = try await adapter.searchContacts(query: "ada@example.com")
        let byPhone = try await adapter.searchContacts(query: "5550100")
        let byBday = try await adapter.searchContacts(query: "1815-12-10")
        let byOrg = try await adapter.searchContacts(query: "acme")
        let byNoYearBday = try await adapter.searchContacts(query: "--07-04")
        XCTAssertEqual(byEmail.count, 1)
        XCTAssertEqual(byPhone.count, 1)
        XCTAssertEqual(byBday.count, 1)
        XCTAssertEqual(byOrg.first?.fullName, "Acme Corp")
        XCTAssertEqual(byNoYearBday.count, 1)
        let all = try await adapter.searchContacts(query: "")
        XCTAssertEqual(all.last?.fullName, "(No name)")

        let rawDetail = try await adapter.getContact(id: ada.identifier)
        let detail = try XCTUnwrap(rawDetail)
        XCTAssertEqual(detail.fullName, "Ada Lovelace")
        XCTAssertEqual(detail.nickname, "Countess")
        XCTAssertEqual(detail.jobTitle, "Mathematician")
        XCTAssertEqual(detail.birthday, "1815-12-10")
        XCTAssertFalse(detail.postalAddresses.isEmpty)
        XCTAssertEqual(detail.urls, ["https://example.com"])

        let rawNameless = try await adapter.getContact(id: nameless.identifier)
        let namelessDetail = try XCTUnwrap(rawNameless)
        XCTAssertNil(namelessDetail.nickname)
        XCTAssertNil(namelessDetail.organization)
        XCTAssertNil(namelessDetail.jobTitle)
        XCTAssertNil(namelessDetail.birthday)

        let missingContact = try await adapter.getContact(id: "missing")
        XCTAssertNil(missingContact)
        let sortedGroups = try await adapter.listGroups()
        XCTAssertEqual(sortedGroups.map(\.name), ["Family", "Work"])

        backend.shouldFail = true
        do { _ = try await adapter.searchContacts(query: "a"); XCTFail() } catch MacOSAdapterError.operationFailed {}
        do { _ = try await adapter.getContact(id: "a"); XCTFail() } catch MacOSAdapterError.operationFailed {}
        do { _ = try await adapter.listGroups(); XCTFail() } catch MacOSAdapterError.operationFailed {}
    }

    func testDynamicBuildSchema_writeOnlyCreateOrModifyPolicies_tailorTitleAndContainerDescriptions() throws {
        var policy = MacOSIntegrationPolicy.default
        policy.masterEnabled = true

        // Calendar: create-only (no read, no update, no delete).
        policy.calendar.enabled = true
        policy.calendar.read = .off
        policy.calendar.create = .allow
        policy.calendar.modify = .off
        policy.calendar.delete = .off

        let calCreateOnly = try XCTUnwrap(MacOSCalendarTool.buildSchema(policy: policy, humanPresent: false))
        XCTAssertEqual(calCreateOnly.description, "Manage macOS Calendar events.")
        XCTAssertEqual(calCreateOnly.parameters.properties?["action"]?.enumValues, ["create_event"])
        XCTAssertEqual(
            calCreateOnly.parameters.properties?["title"]?.description,
            "Event title (required for create_event).")
        let calCreateContainer = try XCTUnwrap(calCreateOnly.parameters.properties?["calendar_name"]?.description)
        XCTAssertTrue(calCreateContainer.hasPrefix("Target calendar display name."), calCreateContainer)
        XCTAssertNil(calCreateOnly.parameters.properties?["id"])
        XCTAssertNil(calCreateOnly.parameters.properties?["window"])
        XCTAssertNil(calCreateOnly.parameters.properties?["query"])
        XCTAssertNil(calCreateOnly.parameters.properties?["limit"])

        // Calendar: modify-only (no read, no create, no delete).
        policy.calendar.create = .off
        policy.calendar.modify = .allow

        let calModifyOnly = try XCTUnwrap(MacOSCalendarTool.buildSchema(policy: policy, humanPresent: false))
        XCTAssertEqual(calModifyOnly.parameters.properties?["action"]?.enumValues, ["update_event"])
        XCTAssertEqual(
            calModifyOnly.parameters.properties?["title"]?.description,
            "Updated event title for update_event.")
        let calModifyContainer = try XCTUnwrap(calModifyOnly.parameters.properties?["calendar_name"]?.description)
        XCTAssertTrue(calModifyContainer.hasPrefix("Target calendar display name."), calModifyContainer)
        let calModifyID = try XCTUnwrap(calModifyOnly.parameters.properties?["id"]?.description)
        XCTAssertTrue(calModifyID.contains("update_event"), calModifyID)
        XCTAssertFalse(calModifyID.contains("delete_event"), calModifyID)
        XCTAssertNil(calModifyOnly.parameters.properties?["limit"])

        // Reminders: modify-only (no read, no create, no delete).
        policy.reminders.enabled = true
        policy.reminders.read = .off
        policy.reminders.create = .off
        policy.reminders.modify = .allow
        policy.reminders.delete = .off

        let remModifyOnly = try XCTUnwrap(MacOSRemindersTool.buildSchema(policy: policy, humanPresent: false))
        XCTAssertEqual(remModifyOnly.description, "Manage macOS Reminders.")
        XCTAssertEqual(
            remModifyOnly.parameters.properties?["action"]?.enumValues,
            ["complete_reminder", "update_reminder"])
        XCTAssertEqual(
            remModifyOnly.parameters.properties?["title"]?.description,
            "Updated reminder title for update_reminder.")
        let remModifyList = try XCTUnwrap(remModifyOnly.parameters.properties?["list_name"]?.description)
        XCTAssertTrue(remModifyList.hasPrefix("Target reminder list display name."), remModifyList)
        XCTAssertTrue(
            remModifyOnly.parameters.properties?["due_date"]?.description?.contains("update_reminder") == true)
        XCTAssertNil(remModifyOnly.parameters.properties?["include_completed"])
        XCTAssertNil(remModifyOnly.parameters.properties?["window"])
        XCTAssertNil(remModifyOnly.parameters.properties?["query"])
        XCTAssertNil(remModifyOnly.parameters.properties?["limit"])

        // Reminders: create-only (no read, no modify, no delete).
        policy.reminders.create = .allow
        policy.reminders.modify = .off

        let remCreateOnly = try XCTUnwrap(MacOSRemindersTool.buildSchema(policy: policy, humanPresent: false))
        XCTAssertEqual(remCreateOnly.parameters.properties?["action"]?.enumValues, ["create_reminder"])
        XCTAssertEqual(
            remCreateOnly.parameters.properties?["title"]?.description,
            "Reminder title (required for create_reminder).")
        let remCreateList = try XCTUnwrap(remCreateOnly.parameters.properties?["list_name"]?.description)
        XCTAssertTrue(remCreateList.hasPrefix("Target reminder list display name."), remCreateList)
        XCTAssertEqual(
            remCreateOnly.parameters.properties?["due_date"]?.description,
            "Due date/time in ISO-8601 format.")
    }
}

// MARK: - Test Fakes

private final class FakeCalendarAdapter: MacOSCalendarAdapter, @unchecked Sendable {
    private let lock = NSLock()
    var status: MacOSPermissionStatus = .authorized
    var calendars: [MacOSCalendarInfo] = [
        MacOSCalendarInfo(id: "cal-1", title: "Work", source: "iCloud", allowsModifications: true, isDefault: true),
        MacOSCalendarInfo(id: "cal-2", title: "Personal", source: "iCloud", allowsModifications: true, isDefault: false),
    ]
    var defaultName: String? = "Work"
    var events: [MacOSEventRecord] = []

    func authorizationStatus() -> MacOSPermissionStatus { status }
    func requestAccess() async -> MacOSPermissionStatus { status }
    func listCalendars() async throws -> [MacOSCalendarInfo] { calendars }
    func defaultCalendarName() async -> String? { defaultName }
    func event(id: String) async throws -> MacOSEventRecord? {
        lock.withLock { events.first { $0.id == id } }
    }
    func listEvents(start _: Date, end _: Date, calendarNames: [String]?) async throws -> [MacOSEventRecord] {
        lock.withLock {
            guard let calendarNames else { return events }
            return events.filter { ev in calendarNames.contains { $0.caseInsensitiveCompare(ev.calendarName) == .orderedSame } }
        }
    }
    func searchEvents(query: String, start: Date, end: Date, calendarNames: [String]?) async throws -> [MacOSEventRecord] {
        let all = try await listEvents(start: start, end: end, calendarNames: calendarNames)
        return all.filter { $0.title.localizedCaseInsensitiveContains(query) }
    }
    func createEvent(_ draft: MacOSEventDraft) async throws -> MacOSEventRecord {
        let record = MacOSEventRecord(
            id: "evt-\(UUID().uuidString.prefix(6))",
            title: draft.title,
            calendarName: draft.calendarName ?? "Work",
            startDate: draft.startDate,
            endDate: draft.endDate,
            isAllDay: draft.isAllDay,
            location: draft.location,
            notes: draft.notes,
            url: draft.url
        )
        lock.withLock { events.append(record) }
        return record
    }
    func updateEvent(id: String, patch: MacOSEventPatch) async throws -> MacOSEventRecord {
        try lock.withLock {
            guard let index = events.firstIndex(where: { $0.id == id }) else {
                throw MacOSAdapterError.notFound(entity: "Event", id: id)
            }
            if let title = patch.title { events[index].title = title }
            if let cal = patch.calendarName { events[index].calendarName = cal }
            return events[index]
        }
    }
    func deleteEvent(id: String) async throws {
        try lock.withLock {
            guard let index = events.firstIndex(where: { $0.id == id }) else {
                throw MacOSAdapterError.notFound(entity: "Event", id: id)
            }
            events.remove(at: index)
        }
    }
}

private final class FakeRemindersAdapter: MacOSRemindersAdapter, @unchecked Sendable {
    private let lock = NSLock()
    var status: MacOSPermissionStatus = .authorized
    var lists: [MacOSReminderListInfo] = [
        MacOSReminderListInfo(id: "rem-l1", title: "Inbox", source: "iCloud", allowsModifications: true, isDefault: true),
    ]
    var defaultName: String? = "Inbox"
    var reminders: [MacOSReminderRecord] = []

    func authorizationStatus() -> MacOSPermissionStatus { status }
    func requestAccess() async -> MacOSPermissionStatus { status }
    func listLists() async throws -> [MacOSReminderListInfo] { lists }
    func defaultListName() async -> String? { defaultName }
    func reminder(id: String) async throws -> MacOSReminderRecord? {
        lock.withLock { reminders.first { $0.id == id } }
    }
    func listReminders(listNames: [String]?, includeCompleted: Bool, dueStart _: Date?, dueEnd _: Date?) async throws -> [MacOSReminderRecord] {
        lock.withLock {
            reminders.filter { r in
                (includeCompleted || !r.isCompleted)
                    && (listNames == nil || listNames!.contains { $0.caseInsensitiveCompare(r.listName) == .orderedSame })
            }
        }
    }
    func searchReminders(query: String, listNames: [String]?, includeCompleted: Bool) async throws -> [MacOSReminderRecord] {
        let all = try await listReminders(listNames: listNames, includeCompleted: includeCompleted, dueStart: nil, dueEnd: nil)
        return all.filter { $0.title.localizedCaseInsensitiveContains(query) }
    }
    func createReminder(_ draft: MacOSReminderDraft) async throws -> MacOSReminderRecord {
        let record = MacOSReminderRecord(
            id: "rem-\(UUID().uuidString.prefix(6))",
            title: draft.title,
            listName: draft.listName ?? "Inbox",
            isCompleted: false,
            dueDate: draft.dueDate,
            completionDate: nil,
            priority: draft.priority ?? 0,
            notes: draft.notes
        )
        lock.withLock { reminders.append(record) }
        return record
    }
    func updateReminder(id: String, patch: MacOSReminderPatch) async throws -> MacOSReminderRecord {
        try lock.withLock {
            guard let index = reminders.firstIndex(where: { $0.id == id }) else {
                throw MacOSAdapterError.notFound(entity: "Reminder", id: id)
            }
            if let title = patch.title { reminders[index].title = title }
            return reminders[index]
        }
    }
    func completeReminder(id: String, completed: Bool) async throws -> MacOSReminderRecord {
        try lock.withLock {
            guard let index = reminders.firstIndex(where: { $0.id == id }) else {
                throw MacOSAdapterError.notFound(entity: "Reminder", id: id)
            }
            reminders[index].isCompleted = completed
            reminders[index].completionDate = completed ? MacOSIntegrationToolsTests.fixedNow : nil
            return reminders[index]
        }
    }
    func deleteReminder(id: String) async throws {
        try lock.withLock {
            guard let index = reminders.firstIndex(where: { $0.id == id }) else {
                throw MacOSAdapterError.notFound(entity: "Reminder", id: id)
            }
            reminders.remove(at: index)
        }
    }
}

private final class FakeContactsAdapter: MacOSContactsAdapter, @unchecked Sendable {
    func authorizationStatus() -> MacOSPermissionStatus { .authorized }
    func requestAccess() async -> MacOSPermissionStatus { .authorized }
    func searchContacts(query: String) async throws -> [MacOSContactSummary] {
        let ada = MacOSContactSummary(
            id: "c-1", fullName: "Ada Lovelace", emails: ["ada@example.com"],
            phones: ["+15550100"], organization: "Analytical Engine", birthday: "1815-12-10")
        return ada.fullName.localizedCaseInsensitiveContains(query) ? [ada] : []
    }
    func getContact(id: String) async throws -> MacOSContactDetail? {
        guard id == "c-1" else { return nil }
        return MacOSContactDetail(
            id: "c-1", givenName: "Ada", familyName: "Lovelace", fullName: "Ada Lovelace",
            nickname: nil, organization: "Analytical Engine", jobTitle: "Mathematician",
            emails: ["ada@example.com"], phones: ["+15550100"], birthday: "1815-12-10",
            postalAddresses: [], urls: [])
    }
    func listGroups() async throws -> [MacOSContactGroupInfo] {
        [MacOSContactGroupInfo(id: "g-1", name: "Colleagues")]
    }
}

private struct FakeBackendError: Error {}

private final class FakeEKBackend: EventKitCalendarBackend, EventKitRemindersBackend, @unchecked Sendable {
    var calStatus: MacOSPermissionStatus = .authorized
    var remStatus: MacOSPermissionStatus = .authorized
    var grantAccess = true
    var requestThrows = false
    var saveThrows = false
    var saveReturnsNil = false
    var removeReturnsFalse = false
    var fetchEventsCalls = 0
    var fetchRemindersCalls = 0
    var eventContainers: [EventKitContainerSnapshot] = []
    var defaultEventContainer: EventKitContainerSnapshot?
    var reminderContainers: [EventKitContainerSnapshot] = []
    var defaultReminderContainer: EventKitContainerSnapshot?
    var events: [String: MacOSEventRecord] = [:]
    var reminders: [String: MacOSReminderRecord] = [:]

    func calendarAuthorizationStatus() -> MacOSPermissionStatus { calStatus }
    func remindersAuthorizationStatus() -> MacOSPermissionStatus { remStatus }
    func requestCalendarAccess() async throws -> Bool {
        if requestThrows { throw FakeBackendError() }
        if grantAccess { calStatus = .authorized }
        return grantAccess
    }
    func requestRemindersAccess() async throws -> Bool {
        if requestThrows { throw FakeBackendError() }
        if grantAccess { remStatus = .authorized }
        return grantAccess
    }
    func fetchContainers(for entityType: EKEntityType) -> [EventKitContainerSnapshot] {
        entityType == .event ? eventContainers : reminderContainers
    }
    func defaultContainer(for entityType: EKEntityType) -> EventKitContainerSnapshot? {
        entityType == .event ? defaultEventContainer : defaultReminderContainer
    }
    func fetchEvent(id: String) -> MacOSEventRecord? { events[id] }
    func fetchEvents(start _: Date, end _: Date, calendarIDs: [String]?) -> [MacOSEventRecord] {
        fetchEventsCalls += 1
        guard let calendarIDs else { return Array(events.values) }
        let titles = Set(eventContainers.filter { calendarIDs.contains($0.id) }.map(\.title))
        return events.values.filter { titles.contains($0.calendarName) }
    }
    func saveEvent(id: String?, payload: EventKitEventWritePayload) throws -> MacOSEventRecord? {
        if saveThrows { throw FakeBackendError() }
        if saveReturnsNil { return nil }
        let calTitle = (eventContainers + [defaultEventContainer].compactMap { $0 })
            .first(where: { $0.id == payload.calendarID })?.title ?? ""
        let targetID = id ?? "ev-\(events.count + 1)"
        let rec = MacOSEventRecord(
            id: targetID, title: payload.title, calendarName: calTitle,
            startDate: payload.startDate, endDate: payload.endDate, isAllDay: payload.isAllDay,
            location: payload.location, notes: payload.notes, url: payload.url?.absoluteString)
        events[targetID] = rec
        return rec
    }
    func removeEvent(id: String) throws -> Bool {
        if saveThrows { throw FakeBackendError() }
        if removeReturnsFalse { return false }
        return events.removeValue(forKey: id) != nil
    }
    func fetchReminder(id: String) -> MacOSReminderRecord? { reminders[id] }
    func fetchReminders(calendarIDs: [String]?, includeCompleted _: Bool, dueStart _: Date?, dueEnd _: Date?) async -> [MacOSReminderRecord] {
        fetchRemindersCalls += 1
        guard let calendarIDs else { return Array(reminders.values) }
        let titles = Set(reminderContainers.filter { calendarIDs.contains($0.id) }.map(\.title))
        return reminders.values.filter { titles.contains($0.listName) }
    }
    func saveReminder(id: String?, payload: EventKitReminderWritePayload) throws -> MacOSReminderRecord? {
        if saveThrows { throw FakeBackendError() }
        if saveReturnsNil { return nil }
        let listTitle = (reminderContainers + [defaultReminderContainer].compactMap { $0 })
            .first(where: { $0.id == payload.listID })?.title ?? ""
        let targetID = id ?? "rm-\(reminders.count + 1)"
        let rec = MacOSReminderRecord(
            id: targetID, title: payload.title, listName: listTitle,
            isCompleted: payload.isCompleted, dueDate: payload.dueDate,
            completionDate: payload.completionDate, priority: payload.priority, notes: payload.notes)
        reminders[targetID] = rec
        return rec
    }
    func removeReminder(id: String) throws -> Bool {
        if saveThrows { throw FakeBackendError() }
        if removeReturnsFalse { return false }
        return reminders.removeValue(forKey: id) != nil
    }
}

private final class FakeContactsBackend: ContactsStoreBackend, @unchecked Sendable {
    var status: MacOSPermissionStatus = .authorized
    var shouldFail = false
    let contacts: [CNContact]
    let groups: [MacOSContactGroupInfo]
    init(contacts: [CNContact], groups: [MacOSContactGroupInfo]) {
        self.contacts = contacts
        self.groups = groups
    }
    func authorizationStatus() -> MacOSPermissionStatus { status }
    func requestAccess() async throws -> Bool { status = .authorized; return true }
    func fetchContactSummaries() async throws -> [MacOSContactSummary] {
        if shouldFail { throw FakeBackendError() }
        return contacts.map(ContactsStoreAdapter.mapSummary)
    }
    func fetchContactDetail(id: String) async throws -> MacOSContactDetail? {
        if shouldFail { throw FakeBackendError() }
        guard let match = contacts.first(where: { $0.identifier == id }) else {
            throw CNError(.recordDoesNotExist)
        }
        return ContactsStoreAdapter.mapDetail(match)
    }
    func listGroups() throws -> [MacOSContactGroupInfo] {
        if shouldFail { throw FakeBackendError() }
        return groups
    }
}
