import SwiftUI
import XCTest
@testable import NanoTeams

/// Pins the pure set logic behind `ToolSelectionView`'s editable-tools filtering and
/// Select-All / Clear-All. The highest-risk piece: a regression here could silently
/// strip the Autovisor manager's mandatory (locked) tools from the persisted toolset.
final class ToolSelectionLogicTests: XCTestCase {

    private let all = ["read_file", "write_file", "git_status", "list_tasks", "control_task"]

    // MARK: - editableTools

    func testEditableTools_noLockedNoRestrict_returnsAllInOrder() {
        let result = ToolSelectionLogic.editableTools(allCategoryTools: all, locked: [], restrictTo: nil)
        XCTAssertEqual(result, all, "order preserved, nothing dropped")
    }

    func testEditableTools_excludesLocked() {
        let result = ToolSelectionLogic.editableTools(
            allCategoryTools: all, locked: ["list_tasks", "control_task"], restrictTo: nil
        )
        XCTAssertEqual(result, ["read_file", "write_file", "git_status"])
    }

    func testEditableTools_honorsRestrict_andExcludesLocked() {
        // restrict allows file + git + the locked mgmt tools; locked are still removed.
        let result = ToolSelectionLogic.editableTools(
            allCategoryTools: all,
            locked: ["list_tasks", "control_task"],
            restrictTo: ["read_file", "git_status", "list_tasks", "control_task"]
        )
        XCTAssertEqual(result, ["read_file", "git_status"], "restrict applied, locked removed, write_file hidden")
    }

    // MARK: - isAllEditableSelected

    func testIsAllEditableSelected_trueWhenSupersetEvenWithLockedAlsoSelected() {
        let editable = ["read_file", "git_status"]
        let selected: Set<String> = ["read_file", "git_status", "list_tasks"]  // includes a locked tool
        XCTAssertTrue(ToolSelectionLogic.isAllEditableSelected(selected: selected, editable: editable))
    }

    func testIsAllEditableSelected_falseWhenOneMissing() {
        XCTAssertFalse(ToolSelectionLogic.isAllEditableSelected(
            selected: ["read_file"], editable: ["read_file", "git_status"]
        ))
    }

    // MARK: - toggledSelectAll

    func testToggledSelectAll_selectsAllEditable_preservingExisting() {
        let result = ToolSelectionLogic.toggledSelectAll(
            selected: ["list_tasks"], editable: ["read_file", "git_status"]
        )
        XCTAssertEqual(result, ["list_tasks", "read_file", "git_status"])
    }

    func testToggledSelectAll_clearsEditable_butKeepsLocked() {
        // All editable already selected → Clear must remove ONLY editable, keep locked.
        let result = ToolSelectionLogic.toggledSelectAll(
            selected: ["read_file", "git_status", "list_tasks", "control_task"],
            editable: ["read_file", "git_status"]
        )
        XCTAssertEqual(result, ["list_tasks", "control_task"], "locked/mandatory tools survive Clear-All")
    }

    // MARK: - Autovisor macOS Integrations status & filtering

    func testMacOSIntegrationStatus_coversDisabledInteractiveOnlyAndActiveAllPasses() {
        // Master off → disabled.
        XCTAssertEqual(
            ToolSelectionLogic.macOSIntegrationStatus(for: .calendar, policy: .default),
            .disabled
        )

        // Master on, rule off → disabled.
        var policy = MacOSIntegrationPolicy.default
        policy.masterEnabled = true
        XCTAssertEqual(
            ToolSelectionLogic.macOSIntegrationStatus(for: .calendar, policy: policy),
            .disabled
        )

        // Rule on, all axes .off → disabled.
        policy.calendar.enabled = true
        policy.calendar.read = .off
        policy.calendar.create = .off
        policy.calendar.modify = .off
        policy.calendar.delete = .off
        XCTAssertEqual(
            ToolSelectionLogic.macOSIntegrationStatus(for: .calendar, policy: policy),
            .disabled
        )

        // Default `.allow` read mode when turned on → activeAllPasses.
        policy.reminders.enabled = true
        XCTAssertEqual(
            ToolSelectionLogic.macOSIntegrationStatus(for: .reminders, policy: policy),
            .activeAllPasses
        )

        // Explicit `.ask` mode → interactiveOnly.
        policy.reminders.read = .ask
        XCTAssertEqual(
            ToolSelectionLogic.macOSIntegrationStatus(for: .reminders, policy: policy),
            .interactiveOnly
        )

        // `.autoJudge` with judge disabled → interactiveOnly.
        policy.judgeEnabled = false
        policy.contacts.enabled = true
        policy.contacts.read = .autoJudge
        XCTAssertEqual(
            ToolSelectionLogic.macOSIntegrationStatus(for: .contacts, policy: policy),
            .interactiveOnly
        )

        // `.autoJudge` with judge enabled → activeAllPasses.
        policy.judgeEnabled = true
        XCTAssertEqual(
            ToolSelectionLogic.macOSIntegrationStatus(for: .contacts, policy: policy),
            .activeAllPasses
        )

        // `.allow` → activeAllPasses.
        policy.calendar.read = .allow
        XCTAssertEqual(
            ToolSelectionLogic.macOSIntegrationStatus(for: .calendar, policy: policy),
            .activeAllPasses
        )

        // `.ask` with a usable standing grant → activeAllPasses.
        policy.reminders.recordStandingGrant(actionKind: .read, containerName: "Inbox")
        XCTAssertEqual(
            ToolSelectionLogic.macOSIntegrationStatus(for: .reminders, policy: policy),
            .activeAllPasses
        )

        // Badge labels & hints.
        XCTAssertEqual(MacOSIntegrationToolStatus.activeAllPasses.badgeLabel, "Auto")
        XCTAssertEqual(MacOSIntegrationToolStatus.activeAllPasses.hint, "Enabled in Settings → Autovisor")
        XCTAssertEqual(MacOSIntegrationToolStatus.interactiveOnly.badgeLabel, "Ask")
        XCTAssertEqual(
            MacOSIntegrationToolStatus.interactiveOnly.hint,
            "Interactive chats only (Ask in Settings → Autovisor)"
        )
        XCTAssertEqual(MacOSIntegrationToolStatus.disabled.badgeLabel, "Off")
        XCTAssertEqual(
            MacOSIntegrationToolStatus.disabled.hint,
            "Off in Settings → Autovisor → macOS Integrations"
        )
    }

    func testMacOSIntegrationRows_autovisorShowsAllThreeAcrossStates_workerRoleHidden() {
        var policy = MacOSIntegrationPolicy.default
        policy.masterEnabled = true
        policy.calendar.enabled = true
        policy.calendar.read = .allow
        policy.reminders.enabled = true
        policy.reminders.read = .ask
        policy.contacts.enabled = false

        let descriptions: [String: String] = [
            ToolNames.macOSCalendar: "Manage macOS Calendar events.",
            ToolNames.macOSReminders: "Manage macOS Reminders.",
            ToolNames.macOSContacts: "Read macOS Contacts records and groups.",
        ]

        let avRows = ToolSelectionLogic.macOSIntegrationRows(
            isManagedSingletonRole: true,
            policy: policy,
            searchText: "",
            descriptions: descriptions
        )
        XCTAssertEqual(
            avRows.map(\.toolName),
            [ToolNames.macOSCalendar, ToolNames.macOSReminders, ToolNames.macOSContacts]
        )
        XCTAssertEqual(avRows.map(\.status), [.activeAllPasses, .interactiveOnly, .disabled])
        XCTAssertEqual(avRows[0].description, "Manage macOS Calendar events.")
        XCTAssertEqual(avRows[2].description, "Read macOS Contacts records and groups.")

        // Regular worker roles NEVER see the MACOS INTEGRATIONS section.
        let workerRows = ToolSelectionLogic.macOSIntegrationRows(
            isManagedSingletonRole: false,
            policy: policy,
            searchText: "",
            descriptions: descriptions
        )
        XCTAssertTrue(workerRows.isEmpty)
    }

    func testMacOSIntegrationRows_searchMatchesNameSectionAndDescription() {
        let descriptions: [String: String] = [
            ToolNames.macOSCalendar: "Manage macOS Calendar events.",
            ToolNames.macOSReminders: "Manage macOS Reminders.",
            ToolNames.macOSContacts: "Read macOS Contacts records and groups.",
        ]

        // Section title match returns all three.
        XCTAssertEqual(
            ToolSelectionLogic.macOSIntegrationRows(
                isManagedSingletonRole: true, policy: .default,
                searchText: "integrations", descriptions: descriptions
            ).map(\.toolName),
            [ToolNames.macOSCalendar, ToolNames.macOSReminders, ToolNames.macOSContacts]
        )

        // Tool name match.
        XCTAssertEqual(
            ToolSelectionLogic.macOSIntegrationRows(
                isManagedSingletonRole: true, policy: .default,
                searchText: "macos_reminders", descriptions: descriptions
            ).map(\.toolName),
            [ToolNames.macOSReminders]
        )

        // Description match.
        XCTAssertEqual(
            ToolSelectionLogic.macOSIntegrationRows(
                isManagedSingletonRole: true, policy: .default,
                searchText: "records", descriptions: descriptions
            ).map(\.toolName),
            [ToolNames.macOSContacts]
        )

        // Unrelated query hides section.
        XCTAssertTrue(
            ToolSelectionLogic.macOSIntegrationRows(
                isManagedSingletonRole: true, policy: .default,
                searchText: "git_status", descriptions: descriptions
            ).isEmpty
        )
    }

    func testVisibleAutoInjectedTools_deduplicatesMacOSToolsOnAutovisor_andFixesHints() {
        let injected = [
            ToolNames.askSupervisorForm,
            ToolNames.macOSCalendar,
            ToolNames.macOSReminders,
            ToolNames.macOSContacts,
        ]

        // Autovisor excludes macos_* from AutoInjectedToolsSection (shown in MACOS INTEGRATIONS instead).
        XCTAssertEqual(
            ToolSelectionLogic.visibleAutoInjectedTools(
                autoInjectedTools: injected, excludesMacOSIntegrations: true, searchText: ""
            ),
            [ToolNames.askSupervisorForm]
        )

        // Non-Autovisor / fallback keeps passed entries intact.
        XCTAssertEqual(
            ToolSelectionLogic.visibleAutoInjectedTools(
                autoInjectedTools: injected, excludesMacOSIntegrations: false, searchText: ""
            ),
            injected
        )

        // Autovisor gets an honest interactive-chats hint for ask_supervisor_form.
        XCTAssertEqual(
            ToolSelectionLogic.autoInjectedHint(
                for: ToolNames.askSupervisorForm,
                producedArtifacts: [],
                delegationHint: "",
                isManagedSingletonRole: true
            ),
            "Interactive chats only"
        )
        XCTAssertEqual(
            ToolSelectionLogic.autoInjectedHint(
                for: ToolNames.askSupervisorForm,
                producedArtifacts: [],
                delegationHint: "",
                isManagedSingletonRole: false
            ),
            "Role has no output artifacts"
        )
        for tool in ToolNames.macOSIntegrationTools {
            XCTAssertEqual(
                ToolSelectionLogic.autoInjectedHint(
                    for: tool,
                    producedArtifacts: [],
                    delegationHint: "",
                    isManagedSingletonRole: false
                ),
                "Enabled in Settings → Autovisor"
            )
        }
    }

    @MainActor
    func testToolSelectionView_handsLiveDescriptionsAndRoleFlagToMacOSHelper() {
        var policy = MacOSIntegrationPolicy.default
        policy.masterEnabled = true
        policy.contacts.enabled = true

        let avView = ToolSelectionView(
            selectedTools: .constant([]),
            producedArtifacts: [],
            isVisionConfigured: false,
            approval: ToolApprovalAvailability(bashMode: .semiAutomatic, computerUseMode: .semiAutomatic, humanPresent: false),
            autoInjectedTools: [ToolNames.askSupervisorForm, ToolNames.macOSContacts],
            delegationHint: "",
            isManagedSingletonRole: true,
            macOSPolicy: policy
        )
        let avRows = avView.macOSIntegrationRows(matching: "")
        XCTAssertEqual(avRows.count, 3)
        XCTAssertEqual(avRows.first(where: { $0.toolName == ToolNames.macOSContacts })?.status, .activeAllPasses)
        XCTAssertFalse(avRows.first(where: { $0.toolName == ToolNames.macOSContacts })?.description.isEmpty ?? true)

        var askPolicy = policy
        askPolicy.contacts.read = .ask
        let askView = ToolSelectionView(
            selectedTools: .constant([]),
            producedArtifacts: [],
            isVisionConfigured: false,
            approval: ToolApprovalAvailability(bashMode: .semiAutomatic, computerUseMode: .semiAutomatic, humanPresent: false),
            autoInjectedTools: [ToolNames.askSupervisorForm, ToolNames.macOSContacts],
            delegationHint: "",
            isManagedSingletonRole: true,
            macOSPolicy: askPolicy
        )
        XCTAssertEqual(
            askView.macOSIntegrationRows(matching: "").first(where: { $0.toolName == ToolNames.macOSContacts })?.status,
            .interactiveOnly
        )

        let workerView = ToolSelectionView(
            selectedTools: .constant([]),
            producedArtifacts: [],
            isVisionConfigured: false,
            approval: .available,
            autoInjectedTools: [],
            delegationHint: "",
            isManagedSingletonRole: false,
            macOSPolicy: policy
        )
        XCTAssertTrue(workerView.macOSIntegrationRows(matching: "").isEmpty)
    }
}
