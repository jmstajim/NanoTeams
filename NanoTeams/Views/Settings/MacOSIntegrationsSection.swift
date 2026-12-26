import SwiftUI

/// App-level settings for native macOS integrations (`Calendar`, `Reminders`, `Contacts`),
/// exposed exclusively to Autovisor. Hosted inside `AutovisorSettingsView` ABOVE the
/// work-folder gate so permissions, allowlists, and the LLM judge can be configured at any time.
struct MacOSIntegrationsSection: View {
    @Environment(NTMSOrchestrator.self) private var store

    @State private var statuses: [MacOSIntegrationKind: MacOSPermissionStatus] = [:]
    @State private var discoveredCalendars: [String] = []
    @State private var discoveredReminderLists: [String] = []
    @State private var manualCalendarName = ""
    @State private var manualReminderListName = ""
    @State private var showJudgeAdvanced = false
    @State private var isLoadingContainers = false

    private var policy: MacOSIntegrationPolicy {
        store.configuration.macOSIntegrationsPolicy
    }

    var body: some View {
        VStack(spacing: Spacing.small) {
            SettingsCard(header: "macOS Integrations") {
                VStack(alignment: .leading, spacing: Spacing.small) {
                    SettingsToggleRow(
                        title: "Enable macOS integrations",
                        icon: "macwindow.badge.plus",
                        isOn: Binding(
                            get: { policy.masterEnabled },
                            set: { newValue in
                                var copy = policy
                                copy.masterEnabled = newValue
                                store.configuration.macOSIntegrationsPolicy = copy
                            }
                        ),
                        info: "Exposes Calendar, Reminders, and read-only Contacts tools exclusively to Autovisor. Worker roles and External Agents never receive them."
                    )

                    if policy.masterEnabled {
                        ForEach(MacOSIntegrationKind.allCases) { kind in
                            TerminalDivider()
                            integrationBlock(for: kind)
                        }

                        TerminalDivider()
                        judgeBlock
                    }
                }
            }
        }
        .onAppear {
            refreshStatuses()
            Task { await refreshAuthorizedContainers() }
        }
    }

    // MARK: - Per-Integration Block

    private func integrationBlock(for kind: MacOSIntegrationKind) -> some View {
        let rule = policy.rule(for: kind)
        let status = statuses[kind] ?? currentStatus(for: kind)

        return VStack(alignment: .leading, spacing: Spacing.small) {
            HStack(spacing: Spacing.small) {
                SettingsToggleRow(
                    title: kind.displayName,
                    icon: kind.icon,
                    isOn: Binding(
                        get: { rule.enabled },
                        set: { enabled in
                            updateRule(for: kind) { $0.enabled = enabled }
                        }
                    ),
                    info: kind.subtitle
                )

                permissionBadge(status)

                if status == .notDetermined || status == .writeOnly {
                    SettingsPillButton(
                        title: status == .writeOnly ? "Full Access" : "Grant Access",
                        icon: "lock.open"
                    ) {
                        Task { await requestAccess(for: kind) }
                    }
                } else {
                    SettingsPillButton(title: "Refresh", icon: "arrow.clockwise") {
                        refreshStatuses()
                        Task { await refreshAuthorizedContainers() }
                    }
                }
            }

            if rule.enabled {
                VStack(alignment: .leading, spacing: Spacing.xs) {
                    ForEach(kind.supportedAxes) { axis in
                        HStack(spacing: Spacing.medium) {
                            Text(axis.displayName)
                                .font(Typography.subheadline)
                                .foregroundStyle(axis == .delete ? Colors.error : Colors.textPrimary)
                                .frame(width: 72, alignment: .leading)
                                .lineLimit(1)

                            TerminalSegmentedPicker(
                                selection: Binding(
                                    get: { rule.mode(for: axis) },
                                    set: { newMode in
                                        updateRule(for: kind) { $0.setMode(newMode, for: axis) }
                                    }
                                ),
                                options: MacOSApprovalMode.allCases.map { ($0, $0.displayName) }
                            )
                        }
                    }
                }
                .padding(.top, Spacing.xs)

                if kind.supportsAllowlist {
                    allowlistEditor(for: kind, rule: rule, status: status)
                        .padding(.top, Spacing.small)
                }

                if !rule.containerGrants.isEmpty {
                    standingGrantsBlock(for: kind, grants: rule.containerGrants)
                        .padding(.top, Spacing.xs)
                }
            }
        }
    }

    private func permissionBadge(_ status: MacOSPermissionStatus) -> some View {
        let color: Color = {
            switch status {
            case .authorized: Colors.success
            case .writeOnly, .notDetermined: Colors.warning
            case .denied, .restricted: Colors.error
            case .unavailable: Colors.textSecondary
            }
        }()
        let glyph: String = {
            switch status {
            case .authorized: TerminalGlyph.done
            case .writeOnly, .notDetermined: TerminalGlyph.review
            case .denied, .restricted: TerminalGlyph.failed
            case .unavailable: TerminalGlyph.paused
            }
        }()
        return TerminalStatusBadge(glyph: glyph, label: status.displayName, color: color)
    }

    // MARK: - Container Allowlist

    private func allowlistEditor(
        for kind: MacOSIntegrationKind,
        rule: MacOSIntegrationRule,
        status: MacOSPermissionStatus
    ) -> some View {
        let discovered = kind == .calendar ? discoveredCalendars : discoveredReminderLists
        let manualText = kind == .calendar ? $manualCalendarName : $manualReminderListName
        let allCandidates = MacOSIntegrationRule.normalizeNames(discovered + rule.allowedNames)

        return VStack(alignment: .leading, spacing: Spacing.xs) {
            HStack(spacing: Spacing.medium) {
                MonoLabel(text: kind.allowlistLabel)
                Spacer(minLength: 0)
                TerminalSegmentedPicker(
                    selection: Binding(
                        get: { rule.allowlistScope },
                        set: { scope in
                            updateRule(for: kind) { $0.allowlistScope = scope }
                        }
                    ),
                    options: MacOSAllowlistScope.allCases.map { ($0, $0.displayName) },
                    fillsWidth: false
                )
            }

            if rule.allowlistScope == .selectedOnly {
                Text("Allowlist applies on top of every mode (Ask, Allow, Auto Judge). Empty selection denies writes and returns empty reads.")
                    .font(Typography.caption)
                    .foregroundStyle(Colors.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)

                if !allCandidates.isEmpty {
                    VStack(alignment: .leading, spacing: Spacing.xxs) {
                        ForEach(allCandidates, id: \.self) { name in
                            let isAllowed = rule.allowsContainer(name)
                            HStack(spacing: Spacing.xs) {
                                Toggle(name, isOn: Binding(
                                    get: { isAllowed },
                                    set: { checked in
                                        updateRule(for: kind) { r in
                                            var names = r.allowedNames.filter {
                                                $0.caseInsensitiveCompare(name) != .orderedSame
                                            }
                                            if checked { names.append(name) }
                                            r.allowedNames = names
                                        }
                                    }
                                ))
                                .toggleStyle(.terminal)
                                Spacer(minLength: 0)
                                if !discovered.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) {
                                    Button("Remove") {
                                        updateRule(for: kind) { r in
                                            r.allowedNames.removeAll {
                                                $0.caseInsensitiveCompare(name) == .orderedSame
                                            }
                                        }
                                    }
                                    .buttonStyle(.terminalGhostCompact)
                                }
                            }
                        }
                    }
                    .padding(Spacing.xs)
                    .background(Colors.surfaceElevatedSubtle)
                } else if status.isUsableForRead, !isLoadingContainers {
                    Text("No \(kind.allowlistLabel.lowercased()) discovered. Add a name manually below.")
                        .font(Typography.caption)
                        .foregroundStyle(Colors.textSecondary)
                }

                HStack(spacing: Spacing.xs) {
                    TextField("Add \(kind.containerNoun) name…", text: manualText)
                        .textFieldStyle(.plain)
                        .font(Typography.termBase)
                        .terminalField()
                        .onSubmit { addManualContainer(for: kind) }

                    Button("Add") { addManualContainer(for: kind) }
                        .buttonStyle(TerminalButtonStyle(variant: .secondary, size: .compact))
                        .disabled(manualText.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }

    private func standingGrantsBlock(for kind: MacOSIntegrationKind, grants: [MacOSContainerGrant]) -> some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            HStack {
                MonoLabel(text: "Standing grants")
                Spacer(minLength: 0)
                Button("Clear all") {
                    updateRule(for: kind) { $0.containerGrants.removeAll() }
                }
                .buttonStyle(.terminalGhostCompact)
            }
            ForEach(grants, id: \.self) { grant in
                HStack(spacing: Spacing.xs) {
                    Text("\(grant.actionKind.displayName) in \(grant.containerName)")
                        .font(Typography.caption)
                        .foregroundStyle(Colors.textSecondary)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    Button("Revoke") {
                        updateRule(for: kind) { r in
                            r.containerGrants.removeAll { $0 == grant }
                        }
                    }
                    .buttonStyle(.terminalGhostCompact)
                }
            }
        }
        .padding(Spacing.xs)
        .background(Colors.surfaceElevatedSubtle)
    }

    // MARK: - LLM Judge Block

    private var judgeBlock: some View {
        VStack(alignment: .leading, spacing: Spacing.small) {
            SettingsToggleRow(
                title: "Enable LLM judge",
                icon: "checkmark.seal",
                isOn: Binding(
                    get: { policy.judgeEnabled },
                    set: { enabled in
                        var copy = policy
                        copy.judgeEnabled = enabled
                        store.configuration.macOSIntegrationsPolicy = copy
                    }
                ),
                info: "Applies to Auto Judge axes; when enabled, strictness and the override model also apply to “Ask AI” on held approval cards."
            )

            if !policy.judgeEnabled {
                Text("When off, Auto Judge actions require Supervisor approval. “Ask AI” on held cards still runs using your global model.")
                    .font(Typography.caption)
                    .foregroundStyle(Colors.warning)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 16 + Spacing.small + Spacing.xs)
            }

            if policy.judgeEnabled {
                VStack(alignment: .leading, spacing: Spacing.xs) {
                    HStack(spacing: Spacing.xs) {
                        Text("Judge strictness")
                            .font(Typography.caption.weight(.medium))
                            .foregroundStyle(Colors.textSecondary)
                        InfoTip(
                            policy.judgeRestrictionLevel.settingDescription,
                            accessibilityLabel: "About judge strictness"
                        )
                        Spacer(minLength: 0)
                    }
                    .infoTipHoverScope()
                    TerminalSegmentedPicker(
                        selection: Binding(
                            get: { policy.judgeRestrictionLevel },
                            set: { level in
                                var copy = policy
                                copy.judgeRestrictionLevel = level
                                store.configuration.macOSIntegrationsPolicy = copy
                            }
                        ),
                        options: MacOSJudgeRestrictionLevel.allCases.map { ($0, $0.displayName) }
                    )
                }

                SettingsDisclosureRow(title: "Judge model override", icon: "gearshape.2", isExpanded: $showJudgeAdvanced) {
                    VStack(alignment: .leading, spacing: Spacing.xs) {
                        HStack(spacing: Spacing.xs) {
                            MonoLabel(text: "Override endpoint")
                            InfoTip(
                                "Optional dedicated endpoint or model for macOS Auto Judge verdicts and “Ask AI” card advice. Empty fields fall back to Autovisor's model for verdicts and the global LLM configuration for “Ask AI”.",
                                accessibilityLabel: "About judge model override"
                            )
                            Spacer(minLength: 0)
                        }
                        .infoTipHoverScope()

                        LLMOverrideEditor(
                            config: store.configuration,
                            keyPath: \.macOSJudgeLLMOverride,
                            onTokenSaveError: { store.lastErrorMessage = $0.localizedDescription },
                            onTokenLoadError: { store.lastErrorMessage = $0.localizedDescription }
                        )
                    }
                    .padding(.top, Spacing.xs)
                }
            }
        }
    }

    // MARK: - Helpers

    private func updateRule(for kind: MacOSIntegrationKind, _ mutate: (inout MacOSIntegrationRule) -> Void) {
        var copy = policy
        var rule = copy.rule(for: kind)
        mutate(&rule)
        copy.setRule(rule, for: kind)
        store.configuration.macOSIntegrationsPolicy = copy
    }

    private func addManualContainer(for kind: MacOSIntegrationKind) {
        let raw = kind == .calendar ? manualCalendarName : manualReminderListName
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        updateRule(for: kind) { r in
            r.allowedNames = r.allowedNames + [trimmed]
        }
        if kind == .calendar {
            manualCalendarName = ""
        } else {
            manualReminderListName = ""
        }
    }

    private func currentStatus(for kind: MacOSIntegrationKind) -> MacOSPermissionStatus {
        store.macOSAdapters.authorizationStatus(for: kind)
    }

    private func refreshStatuses() {
        var updated: [MacOSIntegrationKind: MacOSPermissionStatus] = [:]
        for kind in MacOSIntegrationKind.allCases {
            updated[kind] = currentStatus(for: kind)
        }
        statuses = updated
    }

    private func requestAccess(for kind: MacOSIntegrationKind) async {
        statuses[kind] = await store.macOSAdapters.requestAccess(for: kind)
        await refreshAuthorizedContainers()
    }

    private func refreshAuthorizedContainers() async {
        isLoadingContainers = true
        defer { isLoadingContainers = false }
        if store.macOSAdapters.calendar.authorizationStatus().isUsableForRead {
            if let items = try? await store.macOSAdapters.calendar.listCalendars() {
                discoveredCalendars = MacOSIntegrationRule.normalizeNames(items.map(\.title))
            }
        } else {
            discoveredCalendars = []
        }
        if store.macOSAdapters.reminders.authorizationStatus().isUsableForRead {
            if let items = try? await store.macOSAdapters.reminders.listLists() {
                discoveredReminderLists = MacOSIntegrationRule.normalizeNames(items.map(\.title))
            }
        } else {
            discoveredReminderLists = []
        }
    }
}
