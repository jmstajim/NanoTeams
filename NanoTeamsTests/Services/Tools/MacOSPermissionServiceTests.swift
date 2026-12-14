import XCTest
@testable import NanoTeams

final class MacOSPermissionServiceTests: XCTestCase {

    func testClassification_coversAll16Actions() {
        XCTAssertEqual(MacOSPermissionService.calendarActions.count, 6)
        XCTAssertEqual(MacOSPermissionService.remindersActions.count, 7)
        XCTAssertEqual(MacOSPermissionService.contactsActions.count, 3)

        XCTAssertEqual(MacOSPermissionService.actionKind(for: .calendar, action: "list_calendars"), .read)
        XCTAssertEqual(MacOSPermissionService.actionKind(for: .calendar, action: "list_events"), .read)
        XCTAssertEqual(MacOSPermissionService.actionKind(for: .calendar, action: "search_events"), .read)
        XCTAssertEqual(MacOSPermissionService.actionKind(for: .calendar, action: "create_event"), .create)
        XCTAssertEqual(MacOSPermissionService.actionKind(for: .calendar, action: "update_event"), .modify)
        XCTAssertEqual(MacOSPermissionService.actionKind(for: .calendar, action: "delete_event"), .delete)
        XCTAssertNil(MacOSPermissionService.actionKind(for: .calendar, action: "unknown"))

        XCTAssertEqual(MacOSPermissionService.actionKind(for: .reminders, action: "list_lists"), .read)
        XCTAssertEqual(MacOSPermissionService.actionKind(for: .reminders, action: "list_reminders"), .read)
        XCTAssertEqual(MacOSPermissionService.actionKind(for: .reminders, action: "search_reminders"), .read)
        XCTAssertEqual(MacOSPermissionService.actionKind(for: .reminders, action: "create_reminder"), .create)
        XCTAssertEqual(MacOSPermissionService.actionKind(for: .reminders, action: "complete_reminder"), .modify)
        XCTAssertEqual(MacOSPermissionService.actionKind(for: .reminders, action: "update_reminder"), .modify)
        XCTAssertEqual(MacOSPermissionService.actionKind(for: .reminders, action: "delete_reminder"), .delete)

        XCTAssertEqual(MacOSPermissionService.actionKind(for: .contacts, action: "search_contacts"), .read)
        XCTAssertEqual(MacOSPermissionService.actionKind(for: .contacts, action: "get_contact"), .read)
        XCTAssertEqual(MacOSPermissionService.actionKind(for: .contacts, action: "list_groups"), .read)
        XCTAssertNil(MacOSPermissionService.actionKind(for: .contacts, action: "delete_contact"))

        // Case and whitespace normalization.
        XCTAssertEqual(MacOSPermissionService.actionKind(for: .calendar, action: "DELETE_EVENT"), .delete)
        XCTAssertEqual(MacOSPermissionService.actionKind(for: .calendar, action: " Create_Event "), .create)
        XCTAssertEqual(MacOSPermissionService.actionKind(for: .reminders, action: " UPDATE_REMINDER "), .modify)
        XCTAssertEqual(MacOSPermissionService.actionKind(for: .contacts, action: "GET_CONTACT"), .read)
        XCTAssertEqual(
            MacOSPermissionService.classify(toolName: ToolNames.macOSCalendar, action: "DELETE_EVENT")?.actionKind,
            .delete
        )
    }

    func testEvaluate_masterOffAndIntegrationOffDeny() {
        var policy = MacOSIntegrationPolicy.default
        if case .deny = MacOSPermissionService.evaluate(
            integration: .calendar, action: "list_events", targetContainers: ["Work"], policy: policy
        ) {} else {
            XCTFail("Expected deny when masterEnabled is false")
        }

        policy.masterEnabled = true
        if case .deny = MacOSPermissionService.evaluate(
            integration: .calendar, action: "list_events", targetContainers: ["Work"], policy: policy
        ) {} else {
            XCTFail("Expected deny when integration is disabled")
        }
    }

    func testEvaluate_fourApprovalModesAndJudgeDisabledFailClosed() {
        var policy = MacOSIntegrationPolicy.default
        policy.masterEnabled = true
        policy.calendar.enabled = true

        policy.calendar.read = .off
        if case .deny = MacOSPermissionService.evaluate(
            integration: .calendar, action: "list_events", targetContainers: [], policy: policy
        ) {} else { XCTFail("Expected .deny for .off") }

        policy.calendar.read = .ask
        if case .ask = MacOSPermissionService.evaluate(
            integration: .calendar, action: "list_events", targetContainers: [], policy: policy
        ) {} else { XCTFail("Expected .ask for .ask") }

        policy.calendar.read = .allow
        XCTAssertEqual(
            MacOSPermissionService.evaluate(
                integration: .calendar, action: "list_events", targetContainers: [], policy: policy),
            .allow
        )

        policy.calendar.read = .autoJudge
        policy.judgeEnabled = true
        if case .autoJudge = MacOSPermissionService.evaluate(
            integration: .calendar, action: "list_events", targetContainers: [], policy: policy
        ) {} else { XCTFail("Expected .autoJudge when judgeEnabled == true") }

        // Fail-closed: `.autoJudge` degrades to `.ask` when `judgeEnabled == false`.
        policy.judgeEnabled = false
        if case .ask = MacOSPermissionService.evaluate(
            integration: .calendar, action: "list_events", targetContainers: [], policy: policy
        ) {} else { XCTFail("Expected fail-closed .ask when judgeEnabled == false") }
    }

    func testEvaluate_allowlistEnforcedAboveEveryMode() {
        for mode in [MacOSApprovalMode.allow, .ask, .autoJudge] {
            var policy = MacOSIntegrationPolicy.default
            policy.masterEnabled = true
            policy.judgeEnabled = true
            policy.calendar.enabled = true
            policy.calendar.create = mode
            policy.calendar.allowlistScope = .selectedOnly
            policy.calendarNames = ["Work"]

            // Disallowed container denied regardless of mode
            if case .deny = MacOSPermissionService.evaluate(
                integration: .calendar, action: "create_event", targetContainers: ["Personal"], policy: policy
            ) {} else {
                XCTFail("Expected allowlist deny for mode \(mode)")
            }

            // Empty allowlist denies writes
            policy.calendarNames = []
            if case .deny = MacOSPermissionService.evaluate(
                integration: .calendar, action: "create_event", targetContainers: ["Work"], policy: policy
            ) {} else {
                XCTFail("Expected empty allowlist write deny for mode \(mode)")
            }
        }
    }

    func testEvaluate_standingContainerGrant_scopedToActionAndContainer() {
        var policy = MacOSIntegrationPolicy.default
        policy.masterEnabled = true
        policy.calendar.enabled = true
        policy.calendar.create = .ask
        policy.calendar.delete = .ask
        policy.calendar.recordStandingGrant(actionKind: .create, containerName: "Work")

        XCTAssertEqual(
            MacOSPermissionService.evaluate(
                integration: .calendar, action: "create_event", targetContainers: ["work"], policy: policy),
            .allow
        )
        // Different container still asks
        if case .ask = MacOSPermissionService.evaluate(
            integration: .calendar, action: "create_event", targetContainers: ["Personal"], policy: policy
        ) {} else { XCTFail("Standing grant must not cross containers") }
        // Different action kind still asks
        if case .ask = MacOSPermissionService.evaluate(
            integration: .calendar, action: "delete_event", targetContainers: ["Work"], policy: policy
        ) {} else { XCTFail("Standing grant must not cross action axes") }
        // Even with a standing grant, allowlist still overrides
        policy.calendar.allowlistScope = .selectedOnly
        policy.calendarNames = ["Personal"]
        if case .deny = MacOSPermissionService.evaluate(
            integration: .calendar, action: "create_event", targetContainers: ["Work"], policy: policy
        ) {} else { XCTFail("Allowlist must override standing grant") }
    }

    func testAllowedActions_narrowsForBackgroundPass() {
        var policy = MacOSIntegrationPolicy.default
        policy.masterEnabled = true
        policy.judgeEnabled = true
        policy.calendar.enabled = true
        policy.calendar.read = .allow
        policy.calendar.create = .ask
        policy.calendar.modify = .autoJudge
        policy.calendar.delete = .off

        let interactive = MacOSPermissionService.allowedActions(for: .calendar, policy: policy, humanPresent: true)
        XCTAssertEqual(interactive, ["list_calendars", "list_events", "search_events", "create_event", "update_event"])

        let background = MacOSPermissionService.allowedActions(for: .calendar, policy: policy, humanPresent: false)
        XCTAssertEqual(background, ["list_calendars", "list_events", "search_events", "update_event"])

        // Turning judge off drops `.autoJudge` from background pass too (degrades to `.ask`).
        policy.judgeEnabled = false
        let bgNoJudge = MacOSPermissionService.allowedActions(for: .calendar, policy: policy, humanPresent: false)
        XCTAssertEqual(bgNoJudge, ["list_calendars", "list_events", "search_events"])
    }

    func testAllowlistSummary() {
        var rule = MacOSIntegrationRule.defaultRule(for: .calendar)
        XCTAssertEqual(MacOSPermissionService.allowlistSummary(for: .calendar, rule: rule), "All calendars")
        rule.allowlistScope = .selectedOnly
        XCTAssertTrue(MacOSPermissionService.allowlistSummary(for: .calendar, rule: rule).contains("none"))
        rule.allowedNames = ["Work", "Home"]
        XCTAssertEqual(MacOSPermissionService.allowlistSummary(for: .calendar, rule: rule), "Selected only: Home, Work")
        XCTAssertEqual(MacOSPermissionService.allowlistSummary(for: .contacts, rule: .defaultRule(for: .contacts)), "All contacts (read-only)")
    }

    func testEvaluate_unknownAction_emptyAllowlistNoTarget_andStandingGrantWithJudgeOff() {
        var policy = MacOSIntegrationPolicy.default
        policy.masterEnabled = true
        policy.judgeEnabled = false
        policy.calendar.enabled = true
        policy.calendar.create = .autoJudge

        if case .deny = MacOSPermissionService.evaluate(
            integration: .calendar, action: "bogus", targetContainers: [], policy: policy
        ) {} else { XCTFail("Expected .deny for unknown action") }

        XCTAssertNil(MacOSPermissionService.classify(toolName: "other", action: "list_events"))
        XCTAssertEqual(MacOSPermissionService.classify(toolName: ToolNames.macOSContacts, action: "get_contact")?.integration, .contacts)

        // Empty selectedOnly allowlist denies writes even when targetContainers is empty
        // and strips write actions from allowedActions.
        policy.calendar.allowlistScope = .selectedOnly
        policy.calendarNames = []
        if case .deny = MacOSPermissionService.evaluate(
            integration: .calendar, action: "create_event", targetContainers: [], policy: policy
        ) {} else { XCTFail("Expected empty allowlist write deny with empty targets") }
        XCTAssertEqual(
            MacOSPermissionService.allowedActions(for: .calendar, policy: policy, humanPresent: true),
            ["list_calendars", "list_events", "search_events"]
        )

        // Standing grant on allowed container permits `.autoJudge` when judgeEnabled == false
        // AND surfaces the action on background passes (`humanPresent == false`).
        policy.calendarNames = ["Work"]
        policy.calendar.read = .off
        policy.calendar.modify = .ask
        policy.calendar.recordStandingGrant(actionKind: .create, containerName: "Work")
        policy.calendar.recordStandingGrant(actionKind: .modify, containerName: "Work")
        XCTAssertEqual(
            MacOSPermissionService.evaluate(
                integration: .calendar, action: "create_event", targetContainers: ["Work"], policy: policy),
            .allow
        )
        XCTAssertEqual(
            MacOSPermissionService.allowedActions(for: .calendar, policy: policy, humanPresent: false),
            ["create_event", "update_event"]
        )

        // Standing grant on a disallowed container does NOT expose the action in background pass.
        policy.calendarNames = ["Personal"]
        XCTAssertEqual(
            MacOSPermissionService.allowedActions(for: .calendar, policy: policy, humanPresent: false),
            []
        )
    }

    func testEvaluate_allowStandingGrantsFalse_blocksBypassUnderAskAndJudgeOff() {
        var policy = MacOSIntegrationPolicy.default
        policy.masterEnabled = true
        policy.calendar.enabled = true
        policy.calendar.modify = .ask
        policy.calendar.recordStandingGrant(actionKind: .modify, containerName: "Work")

        // Baseline: standing grant allows when source container is known.
        XCTAssertEqual(
            MacOSPermissionService.evaluate(
                integration: .calendar, action: "UPDATE_EVENT",
                targetContainers: ["Work"], policy: policy, allowStandingGrants: true),
            .allow
        )

        // With allowStandingGrants == false (e.g., TCC .notDetermined), must require .ask.
        if case .ask = MacOSPermissionService.evaluate(
            integration: .calendar, action: "update_event",
            targetContainers: ["Work"], policy: policy, allowStandingGrants: false
        ) {} else {
            XCTFail("Expected .ask when allowStandingGrants is false under .ask")
        }

        // Same under .autoJudge when judgeEnabled == false.
        policy.calendar.modify = .autoJudge
        policy.judgeEnabled = false
        if case .ask = MacOSPermissionService.evaluate(
            integration: .calendar, action: "update_event",
            targetContainers: ["Work"], policy: policy, allowStandingGrants: false
        ) {} else {
            XCTFail("Expected .ask when allowStandingGrants is false under .autoJudge with judge off")
        }

        // Allowlist denial still fires even when allowStandingGrants is false.
        policy.calendar.allowlistScope = .selectedOnly
        policy.calendarNames = ["Work"]
        if case .deny = MacOSPermissionService.evaluate(
            integration: .calendar, action: "update_event",
            targetContainers: ["Personal"], policy: policy, allowStandingGrants: false
        ) {} else {
            XCTFail("Expected .deny for disallowed target container")
        }
    }
}
