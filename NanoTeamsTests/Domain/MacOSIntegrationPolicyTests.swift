import XCTest
@testable import NanoTeams

final class MacOSIntegrationPolicyTests: XCTestCase {

    func testDefaults_matchApprovedV1Contract() {
        let policy = MacOSIntegrationPolicy.default
        XCTAssertFalse(policy.masterEnabled)
        XCTAssertTrue(policy.judgeEnabled)
        XCTAssertEqual(policy.judgeRestrictionLevel, .standard)
        XCTAssertNil(policy.judgeOverride)
        XCTAssertFalse(policy.hasAnyActiveIntegration)
        XCTAssertFalse(policy.isJudgeActive)

        for kind in [MacOSIntegrationKind.calendar, .reminders] {
            let rule = policy.rule(for: kind)
            XCTAssertFalse(rule.enabled)
            XCTAssertEqual(rule.read, .allow)
            XCTAssertEqual(rule.create, .ask)
            XCTAssertEqual(rule.modify, .ask)
            XCTAssertEqual(rule.delete, .off)
            XCTAssertEqual(rule.execute, .off)
            XCTAssertEqual(rule.allowlistScope, .all)
            XCTAssertEqual(rule.allowedNames, [])
            XCTAssertEqual(rule.containerGrants, [])
            XCTAssertEqual(kind.supportedAxes, [.read, .create, .modify, .delete])
            XCTAssertTrue(kind.supportsAllowlist)
        }

        let contacts = policy.contacts
        XCTAssertFalse(contacts.enabled)
        XCTAssertEqual(contacts.read, .allow)
        XCTAssertEqual(contacts.create, .off)
        XCTAssertEqual(contacts.modify, .off)
        XCTAssertEqual(contacts.delete, .off)
        XCTAssertEqual(contacts.execute, .off)
        XCTAssertEqual(MacOSIntegrationKind.contacts.supportedAxes, [.read])
        XCTAssertFalse(MacOSIntegrationKind.contacts.supportsAllowlist)
    }

    func testFiveActionAxes_andNamedAllowlistAccessors() {
        XCTAssertEqual(MacOSActionKind.allCases, [.read, .create, .modify, .delete, .execute])
        XCTAssertEqual(MacOSApprovalMode.allCases, [.off, .ask, .allow, .autoJudge])
        XCTAssertEqual(MacOSJudgeRestrictionLevel.allCases, [.permissive, .standard, .strict])

        var policy = MacOSIntegrationPolicy.default
        policy.calendarNames = ["  Work ", "personal", "work", ""]
        policy.reminderListNames = ["Inbox", "  inbox ", "Errands"]
        XCTAssertEqual(policy.calendarNames, ["personal", "Work"])
        XCTAssertEqual(policy.reminderListNames, ["Errands", "Inbox"])
    }

    func testCodable_tolerantDecodeAndRoundTrip() throws {
        // Empty JSON object decodes cleanly with fresh-install defaults.
        let empty = try JSONDecoder().decode(MacOSIntegrationPolicy.self, from: Data("{}".utf8))
        XCTAssertEqual(empty, .default)

        var policy = MacOSIntegrationPolicy.default
        policy.masterEnabled = true
        policy.judgeEnabled = false
        policy.judgeRestrictionLevel = .strict
        policy.calendar.enabled = true
        policy.calendar.delete = .autoJudge
        policy.calendar.allowlistScope = .selectedOnly
        policy.calendarNames = ["Work", "Family"]
        policy.calendar.recordStandingGrant(actionKind: .create, containerName: "Work")
        policy.calendar.recordStandingGrant(actionKind: .create, containerName: "work") // deduped
        policy.judgeOverride = LLMOverride(baseURLString: "http://127.0.0.1:11434", modelName: "qwen", provider: .ollama)

        let data = try JSONEncoder().encode(policy)
        let decoded = try JSONDecoder().decode(MacOSIntegrationPolicy.self, from: data)
        XCTAssertEqual(decoded, policy)
        XCTAssertEqual(decoded.calendar.containerGrants.count, 1)
        XCTAssertTrue(decoded.calendar.hasStandingGrant(actionKind: .create, containerName: "WORK"))
        XCTAssertFalse(decoded.calendar.hasStandingGrant(actionKind: .delete, containerName: "Work"))

        let stripped = policy.withoutJudgeOverride()
        XCTAssertNil(stripped.judgeOverride)
        XCTAssertTrue(stripped.masterEnabled)
    }

    func testIsJudgeActive_requiresMasterJudgeAndEnabledAxis() {
        var policy = MacOSIntegrationPolicy.default
        XCTAssertFalse(policy.isJudgeActive)
        policy.masterEnabled = true
        XCTAssertFalse(policy.isJudgeActive)
        policy.calendar.enabled = true
        XCTAssertTrue(policy.isJudgeActive)
        policy.judgeEnabled = false
        XCTAssertFalse(policy.isJudgeActive)
        policy.judgeEnabled = true
        policy.calendar.read = .off
        policy.calendar.create = .off
        policy.calendar.modify = .off
        policy.calendar.delete = .off
        XCTAssertFalse(policy.isJudgeActive)
    }

    func testAutovisorClockContext_formatsAndPrependsIdempotently() throws {
        let tz = try XCTUnwrap(TimeZone(secondsFromGMT: 3 * 3600))
        let fixed = Date(timeIntervalSince1970: 1_777_674_600) // 2026-05-01T22:30:00Z
        let formatted = AutovisorClockContext.format(now: fixed, timeZone: tz)
        XCTAssertTrue(formatted.hasPrefix(AutovisorClockContext.linePrefix))
        XCTAssertTrue(formatted.contains("UTC+03:00"))
        XCTAssertTrue(formatted.contains(tz.identifier))

        let once = AutovisorClockContext.prepending(to: "Check my calendar", now: fixed, timeZone: tz)
        XCTAssertTrue(once.hasPrefix("[\(AutovisorClockContext.linePrefix)"))
        XCTAssertTrue(once.hasSuffix("\nCheck my calendar"))
        let twice = AutovisorClockContext.prepending(to: once, now: fixed, timeZone: tz)
        XCTAssertEqual(once, twice, "prepending must not duplicate an existing clock line")

        let empty = AutovisorClockContext.prepending(to: "   ", now: fixed, timeZone: tz)
        XCTAssertEqual(empty, "[\(formatted)]")
    }

    func testQuickCaptureTarget_andUnavailableReasons_englishNoHuman() {
        XCTAssertEqual(QuickCaptureTarget.tasks.displayName, "Tasks")
        XCTAssertEqual(QuickCaptureTarget.autovisor.displayName, "Autovisor")
        for reason in [
            QuickCaptureAutovisorUnavailableReason.noWorkFolder,
            .disabled,
            .externalAgent,
        ] {
            XCTAssertFalse(reason.title.isEmpty)
            XCTAssertFalse(reason.message.isEmpty)
            XCTAssertFalse(reason.message.lowercased().contains("human"))
        }
    }

    func testApprovalPresence_autovisorInteractiveVsBackground() {
        XCTAssertFalse(ApprovalPresence.humanPresent(
            supervisorMode: .autonomous, underAutovisor: false, isAutovisorInteractivePass: false))
        XCTAssertTrue(ApprovalPresence.humanPresent(
            supervisorMode: .autonomous, underAutovisor: false, isAutovisorInteractivePass: true))

        // Step with no human signal → background
        let bgStep = StepExecution(id: "manager", role: .autovisor, title: "Manager", expectedArtifacts: [])
        XCTAssertFalse(ApprovalPresence.isAutovisorInteractiveStep(step: bgStep, hasQueuedSupervisorMessage: false))
        XCTAssertTrue(ApprovalPresence.isAutovisorInteractiveStep(step: bgStep, hasQueuedSupervisorMessage: true))

        // Step with non-automated supervisor message in conversation → interactive
        var humanMessageStep = bgStep
        humanMessageStep.llmConversation.append(LLMMessage(
            role: .user,
            content: "What is on my schedule?",
            sourceRole: .supervisor,
            sourceContext: .supervisorMessage,
            authorLabel: nil,
            isFromAutomatedSupervisor: false
        ))
        XCTAssertTrue(ApprovalPresence.isAutovisorInteractiveStep(step: humanMessageStep, hasQueuedSupervisorMessage: false))

        // Automated supervisor message does NOT mark pass interactive
        var autoMessageStep = bgStep
        autoMessageStep.llmConversation.append(LLMMessage(
            role: .user,
            content: "Automated event notice",
            sourceRole: .supervisor,
            sourceContext: .supervisorMessage,
            authorLabel: nil,
            isFromAutomatedSupervisor: true
        ))
        XCTAssertFalse(ApprovalPresence.isAutovisorInteractiveStep(step: autoMessageStep, hasQueuedSupervisorMessage: false))
    }

    func testProjectSettings_legacyAutovisorPersonalMemoryKey_ignoredOnDecode() throws {
        // Legacy settings.json files written when `autovisorPersonalMemory` existed must still
        // decode cleanly and ignore the removed key without dropping standing `autovisorMemory`.
        var updated = ProjectSettings.defaults
        updated.autovisorMemory = "Dentist on Fridays"
        let baseData = try JSONEncoder().encode(updated)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: baseData) as? [String: Any])
        XCTAssertNil(json["autovisorPersonalMemory"], "removed field must no longer be encoded")
        json["autovisorPersonalMemory"] = "Legacy private note"
        let legacyWithRemovedKey = try JSONSerialization.data(withJSONObject: json)
        let decoded = try JSONDecoder().decode(ProjectSettings.self, from: legacyWithRemovedKey)
        XCTAssertEqual(decoded.autovisorMemory, "Dentist on Fridays")
    }

    func testPolicyMetadata_ruleMutationsAndLegacyAutomatedTurn() throws {
        for kind in MacOSIntegrationKind.allCases {
            XCTAssertEqual(kind.id, kind.rawValue)
            XCTAssertFalse(kind.toolName.isEmpty)
            XCTAssertFalse(kind.icon.isEmpty)
            XCTAssertFalse(kind.subtitle.isEmpty)
            XCTAssertEqual(MacOSIntegrationKind.from(toolName: kind.toolName), kind)
        }
        XCTAssertNil(MacOSIntegrationKind.from(toolName: "other"))

        for axis in MacOSActionKind.allCases {
            XCTAssertEqual(axis.id, axis.rawValue)
            XCTAssertFalse(axis.displayName.isEmpty)
        }
        for mode in MacOSApprovalMode.allCases {
            XCTAssertEqual(mode.id, mode.rawValue)
            XCTAssertFalse(mode.displayName.isEmpty)
        }
        for scope in MacOSAllowlistScope.allCases {
            XCTAssertEqual(scope.id, scope.rawValue)
            XCTAssertFalse(scope.displayName.isEmpty)
        }
        for level in MacOSJudgeRestrictionLevel.allCases {
            XCTAssertFalse(level.displayName.isEmpty)
            XCTAssertFalse(level.settingDescription.isEmpty)
            XCTAssertFalse(level.judgeGuidance.isEmpty)
        }

        // Empty JSON object decodes MacOSIntegrationRule using tolerant defaults.
        let emptyRule = try JSONDecoder().decode(MacOSIntegrationRule.self, from: Data("{}".utf8))
        XCTAssertFalse(emptyRule.enabled)
        XCTAssertEqual(emptyRule.read, .allow)
        XCTAssertEqual(emptyRule.delete, .off)

        var rule = emptyRule
        for axis in MacOSActionKind.allCases {
            rule.setMode(.allow, for: axis)
            XCTAssertEqual(rule.mode(for: axis), .allow)
        }
        rule.recordStandingGrant(actionKind: .modify, containerName: "Work")
        rule.recordStandingGrant(actionKind: .create, containerName: "Beta")
        rule.recordStandingGrant(actionKind: .create, containerName: "Alpha")
        rule.recordStandingGrant(actionKind: .create, containerName: "   ")
        XCTAssertEqual(rule.containerGrants.map(\.containerName), ["Alpha", "Beta", "Work"])
        XCTAssertEqual(rule.firstUngrantedContainer(in: ["Alpha", "Gamma"], actionKind: .create), "Gamma")
        XCTAssertEqual(rule.firstUngrantedContainer(in: ["Alpha", "Beta"], actionKind: .create), "Alpha")
        XCTAssertNil(rule.firstUngrantedContainer(in: [], actionKind: .create))
        XCTAssertFalse(rule.hasStandingGrant(actionKind: .create, containerName: "  "))

        rule.allowlistScope = .selectedOnly
        rule.allowedNames = ["Beta"]
        XCTAssertFalse(rule.allowsContainer("   "))
        XCTAssertTrue(rule.hasAnyUsableStandingGrant(for: .create, supportsAllowlist: true))
        XCTAssertFalse(rule.hasAnyUsableStandingGrant(for: .modify, supportsAllowlist: true))
        XCTAssertTrue(rule.hasAnyUsableStandingGrant(for: .modify, supportsAllowlist: false))

        var policy = MacOSIntegrationPolicy.default
        policy.setRule(rule, for: .calendar)
        policy.setRule(rule, for: .reminders)
        policy.setRule(rule, for: .contacts)
        XCTAssertEqual(policy.calendar, rule)
        XCTAssertEqual(policy.reminders, rule)
        XCTAssertEqual(policy.contacts, rule)

        // Legacy automated `.supervisorAnswer` (isFromAutomatedSupervisor == nil,
        // supervisorAnswerWasAuto == true) must NOT classify as an interactive pass.
        var legacyAutoStep = StepExecution(
            id: "manager", role: .autovisor, title: "Manager", expectedArtifacts: [],
            supervisorAnswerWasAuto: true
        )
        legacyAutoStep.llmConversation.append(LLMMessage(
            role: .user,
            content: "Auto-answered message",
            sourceRole: .supervisor,
            sourceContext: .supervisorAnswer,
            authorLabel: nil,
            isFromAutomatedSupervisor: nil
        ))
        XCTAssertFalse(ApprovalPresence.isAutovisorInteractiveStep(
            step: legacyAutoStep, hasQueuedSupervisorMessage: false))
        XCTAssertFalse(ApprovalPresence.isAutovisorInteractiveStep(
            step: nil, hasQueuedSupervisorMessage: false))

        // Direct non-automated parked answer DOES classify as interactive.
        var humanAnswerStep = StepExecution(
            id: "manager", role: .autovisor, title: "Manager", expectedArtifacts: [],
            supervisorAnswer: "Book 22:00", supervisorAnswerWasAuto: false
        )
        XCTAssertTrue(ApprovalPresence.isAutovisorInteractiveStep(
            step: humanAnswerStep, hasQueuedSupervisorMessage: false))
        humanAnswerStep.supervisorAnswerWasAuto = true
        XCTAssertFalse(ApprovalPresence.isAutovisorInteractiveStep(
            step: humanAnswerStep, hasQueuedSupervisorMessage: false))
    }

    // MARK: - Simplified Quick Access & Privacy Settings URLs

    func testPrivacySettingsURLs_targetExpectedSystemSettingsAnchors() {
        XCTAssertEqual(
            MacOSIntegrationKind.calendar.privacySettingsURL.absoluteString,
            "x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars"
        )
        XCTAssertEqual(
            MacOSIntegrationKind.reminders.privacySettingsURL.absoluteString,
            "x-apple.systempreferences:com.apple.preference.security?Privacy_Reminders"
        )
        XCTAssertEqual(
            MacOSIntegrationKind.contacts.privacySettingsURL.absoluteString,
            "x-apple.systempreferences:com.apple.preference.security?Privacy_Contacts"
        )
    }

    func testQuickAccess_classifiesOffReadOnlyReadAndAskWriteAndCustom() {
        XCTAssertFalse(MacOSIntegrationQuickAccess.off.isEnabled)
        XCTAssertTrue(MacOSIntegrationQuickAccess.readOnly.isEnabled)
        XCTAssertTrue(MacOSIntegrationQuickAccess.readAndAskWrite.isEnabled)
        XCTAssertTrue(MacOSIntegrationQuickAccess.custom.isEnabled)
        for level in MacOSIntegrationQuickAccess.allCases {
            XCTAssertEqual(level.id, level.rawValue)
        }

        // Master off reports .off even if underlying rule.enabled is true.
        var paused = MacOSIntegrationPolicy.default
        paused.masterEnabled = false
        paused.calendar.enabled = true
        paused.contacts.enabled = true
        XCTAssertEqual(paused.quickAccess(for: .calendar), .off)
        XCTAssertEqual(paused.quickAccess(for: .contacts), .off)

        // Default rules once active: Calendar/Reminders -> .readAndAskWrite, Contacts -> .readOnly.
        var policy = MacOSIntegrationPolicy.default
        policy.masterEnabled = true
        policy.calendar.enabled = true
        policy.reminders.enabled = true
        policy.contacts.enabled = true
        XCTAssertEqual(policy.quickAccess(for: .calendar), .readAndAskWrite)
        XCTAssertEqual(policy.quickAccess(for: .reminders), .readAndAskWrite)
        XCTAssertEqual(policy.quickAccess(for: .contacts), .readOnly)

        // Read-only Calendar/Reminders.
        policy.calendar.create = .off
        policy.calendar.modify = .off
        XCTAssertEqual(policy.quickAccess(for: .calendar), .readOnly)

        // All axes off -> inactive -> .off.
        policy.reminders.read = .off
        policy.reminders.create = .off
        policy.reminders.modify = .off
        policy.reminders.delete = .off
        XCTAssertEqual(policy.quickAccess(for: .reminders), .off)

        // Custom combinations on Calendar/Reminders & Contacts.
        var calCustom = policy
        calCustom.calendar.delete = .ask
        XCTAssertEqual(calCustom.quickAccess(for: .calendar), .custom)

        var calMixedWrite = policy
        calMixedWrite.calendar.create = .ask
        calMixedWrite.calendar.modify = .off
        XCTAssertEqual(calMixedWrite.quickAccess(for: .calendar), .custom)

        var calAutoJudge = policy
        calAutoJudge.calendar.create = .autoJudge
        calAutoJudge.calendar.modify = .autoJudge
        XCTAssertEqual(calAutoJudge.quickAccess(for: .calendar), .custom)

        var calAskRead = policy
        calAskRead.calendar.read = .ask
        XCTAssertEqual(calAskRead.quickAccess(for: .calendar), .custom)

        var contactsAsk = policy
        contactsAsk.contacts.read = .ask
        XCTAssertEqual(contactsAsk.quickAccess(for: .contacts), .custom)

        var contactsJudge = policy
        contactsJudge.contacts.read = .autoJudge
        XCTAssertEqual(contactsJudge.quickAccess(for: .contacts), .custom)
    }

    func testTogglingQuickAccess_handlesFreshToggleStaleSiblingsAndLosslessOff() {
        // Fresh toggle ON enables master + kind; default rules give read-allowed out of the box.
        let calOn = MacOSIntegrationPolicy.default.togglingQuickAccess(for: .calendar, enabled: true)
        XCTAssertTrue(calOn.masterEnabled)
        XCTAssertTrue(calOn.calendar.enabled)
        XCTAssertEqual(calOn.quickAccess(for: .calendar), .readAndAskWrite)
        XCTAssertEqual(calOn.quickAccess(for: .reminders), .off)
        XCTAssertEqual(calOn.quickAccess(for: .contacts), .off)

        let withContacts = calOn.togglingQuickAccess(for: .contacts, enabled: true)
        XCTAssertEqual(withContacts.quickAccess(for: .contacts), .readOnly)

        // Toggling OFF one while another stays active keeps masterEnabled true.
        let calOff = withContacts.togglingQuickAccess(for: .calendar, enabled: false)
        XCTAssertTrue(calOff.masterEnabled)
        XCTAssertFalse(calOff.calendar.enabled)
        XCTAssertTrue(calOff.contacts.enabled)

        // Toggling OFF the last active integration flips masterEnabled false and preserves settings.
        var rich = calOff
        rich.contacts.read = .autoJudge
        rich.calendar.allowlistScope = .selectedOnly
        rich.calendarNames = ["Work"]
        rich.calendar.recordStandingGrant(actionKind: .create, containerName: "Work")
        let allOff = rich.togglingQuickAccess(for: .contacts, enabled: false)
        XCTAssertFalse(allOff.masterEnabled)
        XCTAssertFalse(allOff.contacts.enabled)
        XCTAssertEqual(allOff.contacts.read, .autoJudge)
        XCTAssertEqual(allOff.calendar.allowlistScope, .selectedOnly)
        XCTAssertEqual(allOff.calendarNames, ["Work"])
        XCTAssertEqual(allOff.calendar.containerGrants.count, 1)

        // Toggling OFF when masterEnabled is already false is a lossless no-op.
        var paused = MacOSIntegrationPolicy.default
        paused.masterEnabled = false
        paused.reminders.enabled = true
        paused.reminderListNames = ["Inbox"]
        XCTAssertEqual(paused.togglingQuickAccess(for: .reminders, enabled: false), paused)

        // Stale-sibling guard: turning Calendar ON from masterEnabled == false clears Reminders.enabled
        // without clobbering Reminders' allowlist or axes.
        let staleGuarded = paused.togglingQuickAccess(for: .calendar, enabled: true)
        XCTAssertTrue(staleGuarded.masterEnabled)
        XCTAssertTrue(staleGuarded.isActive(.calendar))
        XCTAssertFalse(staleGuarded.isActive(.reminders))
        XCTAssertFalse(staleGuarded.reminders.enabled)
        XCTAssertEqual(staleGuarded.reminderListNames, ["Inbox"])
    }

    func testTogglingQuickAccess_upgradesLegacyUntouchedDefault_preservesCustom_andRecoversDeadRule() {
        // Legacy untouched default (saved before read moved from .ask to .allow) upgrades on toggle ON.
        var legacy = MacOSIntegrationPolicy.default
        legacy.calendar = MacOSIntegrationRule(
            enabled: false, read: .ask, create: .ask, modify: .ask, delete: .off, execute: .off)
        legacy.contacts = MacOSIntegrationRule(
            enabled: false, read: .ask, create: .off, modify: .off, delete: .off, execute: .off)

        let upgradedCal = legacy.togglingQuickAccess(for: .calendar, enabled: true)
        XCTAssertEqual(upgradedCal.calendar.read, .allow)
        XCTAssertEqual(upgradedCal.quickAccess(for: .calendar), .readAndAskWrite)

        let upgradedBoth = upgradedCal.togglingQuickAccess(for: .contacts, enabled: true)
        XCTAssertEqual(upgradedBoth.contacts.read, .allow)
        XCTAssertEqual(upgradedBoth.quickAccess(for: .contacts), .readOnly)

        // Already-active legacy .ask rule is NOT mutated on redundant toggle(enabled: true).
        var alreadyActiveAsk = MacOSIntegrationPolicy.default
        alreadyActiveAsk.masterEnabled = true
        alreadyActiveAsk.calendar = MacOSIntegrationRule(
            enabled: true, read: .ask, create: .ask, modify: .ask, delete: .off)
        XCTAssertEqual(alreadyActiveAsk.togglingQuickAccess(for: .calendar, enabled: true), alreadyActiveAsk)

        // Customized disabled rule (e.g. allowlist, grants, or custom axis) is preserved losslessly.
        var customDisabled = MacOSIntegrationPolicy.default
        customDisabled.calendar = MacOSIntegrationRule(
            enabled: false, read: .ask, create: .ask, modify: .ask, delete: .off,
            allowlistScope: .selectedOnly, allowedNames: ["Work"])
        customDisabled.reminders = MacOSIntegrationRule(
            enabled: false, read: .ask, create: .off, modify: .off, delete: .off)
        customDisabled.contacts = MacOSIntegrationRule(
            enabled: false, read: .ask, create: .off, modify: .off, delete: .off,
            containerGrants: [MacOSContainerGrant(actionKind: .read, containerName: "Contacts")])

        let reEnabled = customDisabled
            .togglingQuickAccess(for: .calendar, enabled: true)
            .togglingQuickAccess(for: .reminders, enabled: true)
            .togglingQuickAccess(for: .contacts, enabled: true)
        XCTAssertEqual(reEnabled.calendar.read, .ask)
        XCTAssertEqual(reEnabled.quickAccess(for: .calendar), .custom)
        XCTAssertEqual(reEnabled.reminders.read, .ask)
        XCTAssertEqual(reEnabled.quickAccess(for: .reminders), .custom)
        XCTAssertEqual(reEnabled.contacts.read, .ask)
        XCTAssertEqual(reEnabled.quickAccess(for: .contacts), .custom)

        // Dead-toggle recovery: enabled or disabled rule with all supported axes .off gets read = .allow.
        var dead = MacOSIntegrationPolicy.default
        dead.masterEnabled = true
        dead.calendar = MacOSIntegrationRule(
            enabled: true, read: .off, create: .off, modify: .off, delete: .off)
        XCTAssertFalse(dead.isActive(.calendar))
        let recovered = dead.togglingQuickAccess(for: .calendar, enabled: true)
        XCTAssertTrue(recovered.isActive(.calendar))
        XCTAssertEqual(recovered.calendar.read, .allow)
        XCTAssertEqual(recovered.quickAccess(for: .calendar), .readOnly)
    }

    func testApplyingQuickAccess_preservesAdvancedSettings_clampsContacts_andGuardsStaleSiblings() {
        var policy = MacOSIntegrationPolicy.default
        policy.masterEnabled = false
        policy.judgeEnabled = false
        policy.judgeRestrictionLevel = .strict
        policy.judgeOverride = LLMOverride(baseURLString: "http://127.0.0.1:11434", modelName: "qwen", provider: .ollama)
        policy.reminders.enabled = true // stale sibling under masterEnabled == false
        policy.calendar.allowlistScope = .selectedOnly
        policy.calendarNames = ["Work"]
        policy.calendar.execute = .ask
        policy.calendar.recordStandingGrant(actionKind: .create, containerName: "Work")

        // .custom is a strict no-op.
        XCTAssertEqual(policy.applyingQuickAccess(.custom, for: .calendar), policy)

        // Applying .readOnly activates master, clears stale sibling, sets read = .allow & writes = .off,
        // and preserves allowlist, grants, execute, and judge configuration.
        let calReadOnly = policy.applyingQuickAccess(.readOnly, for: .calendar)
        XCTAssertTrue(calReadOnly.masterEnabled)
        XCTAssertFalse(calReadOnly.reminders.enabled)
        XCTAssertEqual(calReadOnly.quickAccess(for: .calendar), .readOnly)
        XCTAssertEqual(calReadOnly.calendar.read, .allow)
        XCTAssertEqual(calReadOnly.calendar.create, .off)
        XCTAssertEqual(calReadOnly.calendar.modify, .off)
        XCTAssertEqual(calReadOnly.calendar.delete, .off)
        XCTAssertEqual(calReadOnly.calendar.execute, .ask)
        XCTAssertEqual(calReadOnly.calendar.allowlistScope, .selectedOnly)
        XCTAssertEqual(calReadOnly.calendarNames, ["Work"])
        XCTAssertEqual(calReadOnly.calendar.containerGrants.count, 1)
        XCTAssertFalse(calReadOnly.judgeEnabled)
        XCTAssertEqual(calReadOnly.judgeRestrictionLevel, .strict)
        XCTAssertEqual(calReadOnly.judgeOverride, policy.judgeOverride)

        // Switching to .readAndAskWrite enables .ask create/modify while keeping delete .off & advanced fields.
        let calReadWrite = calReadOnly.applyingQuickAccess(.readAndAskWrite, for: .calendar)
        XCTAssertEqual(calReadWrite.quickAccess(for: .calendar), .readAndAskWrite)
        XCTAssertEqual(calReadWrite.calendar.read, .allow)
        XCTAssertEqual(calReadWrite.calendar.create, .ask)
        XCTAssertEqual(calReadWrite.calendar.modify, .ask)
        XCTAssertEqual(calReadWrite.calendar.delete, .off)
        XCTAssertEqual(calReadWrite.calendarNames, ["Work"])

        // Applying .readAndAskWrite to Contacts clamps to .readOnly (write axes remain .off).
        let withContacts = calReadWrite.applyingQuickAccess(.readAndAskWrite, for: .contacts)
        XCTAssertEqual(withContacts.quickAccess(for: .contacts), .readOnly)
        XCTAssertEqual(withContacts.contacts.read, .allow)
        XCTAssertEqual(withContacts.contacts.create, .off)
        XCTAssertEqual(withContacts.contacts.modify, .off)
        XCTAssertEqual(withContacts.contacts.delete, .off)

        // Applying .off disables cleanly and turns masterEnabled off once no active integrations remain.
        let backOff = withContacts
            .applyingQuickAccess(.off, for: .calendar)
            .applyingQuickAccess(.off, for: .contacts)
        XCTAssertFalse(backOff.masterEnabled)
        XCTAssertEqual(backOff.calendarNames, ["Work"])
    }
}
