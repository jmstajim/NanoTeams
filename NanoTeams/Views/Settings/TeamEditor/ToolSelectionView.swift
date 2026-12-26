import SwiftUI

// MARK: - Tool Selection Logic (pure, testable)

/// Live availability state of one native macOS integration tool on Autovisor,
/// computed directly from `MacOSPermissionService.allowedActions(for:policy:humanPresent:)`.
nonisolated enum MacOSIntegrationToolStatus: Equatable, Sendable {
    /// At least one action can execute on unattended/background passes as well as interactive chats.
    case activeAllPasses
    /// Actions exist only when a human is present to approve (e.g. default `.ask` with no standing grant).
    case interactiveOnly
    /// Master switch off, integration switch off, or every supported axis `.off`.
    case disabled

    var badgeLabel: String {
        switch self {
        case .activeAllPasses: "Auto"
        case .interactiveOnly: "Ask"
        case .disabled: "Off"
        }
    }

    var hint: String {
        switch self {
        case .activeAllPasses: "Enabled in Settings → Autovisor"
        case .interactiveOnly: "Interactive chats only (Ask in Settings → Autovisor)"
        case .disabled: "Off in Settings → Autovisor → macOS Integrations"
        }
    }
}

/// One read-only native macOS integration row rendered in Autovisor's `MACOS INTEGRATIONS` section.
nonisolated struct MacOSIntegrationToolRow: Identifiable, Equatable, Sendable {
    let kind: MacOSIntegrationKind
    let toolName: String
    let status: MacOSIntegrationToolStatus
    let description: String

    var id: String { toolName }
    var hint: String { status.hint }
}

/// Pure set logic behind `ToolSelectionView`'s editable-tools filtering,
/// Select-All / Clear-All, auto-injected deduplication, and Autovisor macOS integration status.
/// Extracted so every invariant is unit-tested without rendering a view.
/// See `ToolSelectionLogicTests`.
nonisolated enum ToolSelectionLogic {

    static let macOSIntegrationsSectionTitle = "macOS Integrations"

    /// Tools the user may toggle: all category tools minus `locked`, narrowed to
    /// `restrictTo` when non-nil. Order preserved.
    static func editableTools(allCategoryTools: [String], locked: [String], restrictTo: Set<String>?) -> [String] {
        let lockedSet = Set(locked)
        return allCategoryTools.filter { tool in
            if lockedSet.contains(tool) { return false }
            if let restrict = restrictTo { return restrict.contains(tool) }
            return true
        }
    }

    /// True when every editable tool is already selected (drives the Clear/Select label).
    static func isAllEditableSelected(selected: Set<String>, editable: [String]) -> Bool {
        Set(editable).isSubset(of: selected)
    }

    /// Toggle Select-All: if all editable are selected, clear them; otherwise select them.
    /// Either way, tools NOT in `editable` (locked/mandatory) are left untouched.
    static func toggledSelectAll(selected: Set<String>, editable: [String]) -> Set<String> {
        let editableSet = Set(editable)
        return editableSet.isSubset(of: selected)
            ? selected.subtracting(editableSet)
            : selected.union(editableSet)
    }

    /// Live status of one macOS integration derived from `MacOSPermissionService.allowedActions`.
    static func macOSIntegrationStatus(
        for kind: MacOSIntegrationKind,
        policy: MacOSIntegrationPolicy
    ) -> MacOSIntegrationToolStatus {
        let unattended = MacOSPermissionService.allowedActions(
            for: kind, policy: policy, humanPresent: false)
        if !unattended.isEmpty { return .activeAllPasses }
        let interactive = MacOSPermissionService.allowedActions(
            for: kind, policy: policy, humanPresent: true)
        if !interactive.isEmpty { return .interactiveOnly }
        return .disabled
    }

    /// Read-only rows for Autovisor's `MACOS INTEGRATIONS` section, filtered by `searchText`
    /// across tool name, section title, display name, and description. Always empty for regular
    /// (non-Autovisor) roles.
    static func macOSIntegrationRows(
        isManagedSingletonRole: Bool,
        policy: MacOSIntegrationPolicy,
        searchText: String,
        descriptions: [String: String]
    ) -> [MacOSIntegrationToolRow] {
        guard isManagedSingletonRole else { return [] }
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let sectionMatches = query.isEmpty
            || macOSIntegrationsSectionTitle.lowercased().contains(query)
        return MacOSIntegrationKind.allCases.compactMap { kind in
            let toolName = kind.toolName
            let description = descriptions[toolName] ?? kind.subtitle
            if !sectionMatches {
                let matchesName = toolName.lowercased().contains(query)
                let matchesDisplayName = kind.displayName.lowercased().contains(query)
                let matchesDescription = description.lowercased().contains(query)
                guard matchesName || matchesDisplayName || matchesDescription else { return nil }
            }
            return MacOSIntegrationToolRow(
                kind: kind,
                toolName: toolName,
                status: macOSIntegrationStatus(for: kind, policy: policy),
                description: description
            )
        }
    }

    /// Auto-injected rows after removing `macos_*` tools already shown in the dedicated
    /// `MACOS INTEGRATIONS` section (preventing duplicate rows) and applying `searchText`.
    static func visibleAutoInjectedTools(
        autoInjectedTools: [String],
        excludesMacOSIntegrations: Bool,
        searchText: String
    ) -> [String] {
        let base = excludesMacOSIntegrations
            ? autoInjectedTools.filter { !ToolNames.macOSIntegrationTools.contains($0) }
            : autoInjectedTools
        guard !searchText.isEmpty else { return base }
        let query = searchText.lowercased()
        return base.filter { $0.lowercased().contains(query) }
    }

    private static let staticAutoInjectedHints: [String: String] = [
        ToolNames.askSupervisor: "Role has no output artifacts, or holds \(ToolNames.askSupervisorForm)",
        ToolNames.concludeMeeting: "Meeting coordinator — meeting turns only",
        ToolNames.cancelDelegation: "Pause-and-Decide control plane",
        ToolNames.resumeDelegation: "Pause-and-Decide control plane",
        ToolNames.forwardToTeam: "Pause-and-Decide control plane",
        ToolNames.macOSCalendar: "Enabled in Settings → Autovisor",
        ToolNames.macOSReminders: "Enabled in Settings → Autovisor",
        ToolNames.macOSContacts: "Enabled in Settings → Autovisor",
    ]

    /// Per-tool hint shown inside `AutoInjectedToolsSection`.
    static func autoInjectedHint(
        for toolName: String,
        producedArtifacts: [String],
        delegationHint: String,
        isManagedSingletonRole: Bool
    ) -> String {
        switch toolName {
        case ToolNames.createArtifact:
            return producedArtifacts.isEmpty
                ? "Role produces artifacts"
                : "produces: \(producedArtifacts.joined(separator: ", "))"
        case ToolNames.askSupervisorForm:
            return isManagedSingletonRole
                ? "Interactive chats only"
                : "Role has no output artifacts"
        case ToolNames.delegateToTeam:
            return delegationHint
        default:
            return staticAutoInjectedHints[toolName] ?? ""
        }
    }
}

// MARK: - Tool Selection View

/// Tool selector with categories, bulk actions (Select All / Deselect All per category),
/// and a search field for quick filtering.
struct ToolSelectionView: View {
    @Binding var selectedTools: Set<String>
    let producedArtifacts: [String]
    let isVisionConfigured: Bool
    /// What the run could do with `bash` and the computer-use family
    /// (`ToolApprovalAvailability.forTeam`, resolved by the sheet that holds the team) —
    /// drives the per-tool hints for both families with the badge's own wording.
    let approval: ToolApprovalAvailability
    /// Tool names the runtime will add on top of `selectedTools`, resolved by the
    /// SAME chain the wire uses (`RoleToolBadgePolicy` → `EffectiveToolset`).
    ///
    /// This replaced a set of booleans that re-derived the injection rules here —
    /// a second model that could disagree with the runtime, and did: it advertised
    /// the delegation pack whenever any target was configured, while the runtime
    /// withholds it when every whitelisted team has been deleted or turned
    /// chat-mode. The per-row wording below stays local; only the SET is shared.
    let autoInjectedTools: [String]
    /// Human-readable summary of the role's delegation configuration (e.g.
    /// "2 teams + generated" / "1 team" / "generated"). Rendered as the hint
    /// next to the auto-injected `delegate_to_team` row.
    let delegationHint: String
    /// Mandatory tools that can't be removed — rendered in a locked "Required"
    /// section instead of as toggles. Used by the Autovisor manager role.
    var lockedTools: [String] = []
    /// When non-nil, only these tools are offered as toggles; every other tool is
    /// hidden (can't be added). Used by the Autovisor manager role. `lockedTools`
    /// are shown separately and need not appear here.
    var restrictToTools: Set<String>? = nil
    /// Every configured MCP server and what it publishes. Rendered as its own sections after
    /// the built-in categories, and deliberately OUTSIDE `editableToolNames`: the counter and
    /// Select All stay about the tools this app ships, because one click that hands a role a
    /// broker's order-placing tools is not a convenience.
    var mcpGrants: MCPGrantCatalogue = .empty
    /// True when editing the managed singleton's (Autovisor's) Manager role.
    /// Surfaces the read-only `MACOS INTEGRATIONS` section and Autovisor-specific hints.
    var isManagedSingletonRole: Bool = false
    /// Live app-level policy for Calendar, Reminders, and Contacts (`Settings → Autovisor`).
    var macOSPolicy: MacOSIntegrationPolicy = .default
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var searchText: String = ""
    @State private var showDescriptions: Bool = false

    private let toolCategories = ToolConstants.displayCategories

    private var toolDescriptions: [String: String] {
        Dictionary(
            uniqueKeysWithValues: ToolHandlerRegistry.allSchemas.map { ($0.name, $0.description) }
        )
    }

    /// Tools the user may toggle. When `restrictToTools` is set, only the allowed
    /// subset is editable; everything else is hidden (`lockedTools` are excluded —
    /// they render in the Required section, never as toggles).
    private var editableToolNames: [String] {
        ToolSelectionLogic.editableTools(
            allCategoryTools: toolCategories.flatMap(\.tools),
            locked: lockedTools,
            restrictTo: restrictToTools
        )
    }

    private var mcpSections: [MCPToolSection] { mcpSections(matching: searchText) }

    /// The MCP sections for `query`, read under the team's own availability (`approval`,
    /// `ToolApprovalAvailability.forTeam`) — the presence a RUN of this team would have, never a
    /// fixed one: the person at the editor is not the run's approver (F46). Not private, and
    /// the query a parameter rather than the `@State`, so a test reads what this view hands the
    /// builder.
    func mcpSections(matching query: String) -> [MCPToolSection] {
        MCPToolSectionBuilder.sections(
            catalogue: mcpGrants, selected: selectedTools, searchText: query, approval: approval)
    }

    private var unplaceableMCPGrants: [String] {
        MCPToolSectionBuilder.unplaceableGrants(
            catalogue: mcpGrants, selected: selectedTools, searchText: searchText)
    }

    private var filteredCategories: [ToolConstants.ToolCategoryDisplay] {
        let editable = Set(editableToolNames)
        let query = searchText.lowercased()
        return toolCategories.compactMap { category in
            var tools = category.tools.filter { editable.contains($0) }
            if !searchText.isEmpty { tools = tools.filter { $0.lowercased().contains(query) } }
            if tools.isEmpty { return nil }
            return ToolConstants.ToolCategoryDisplay(
                id: category.id, name: category.name, icon: category.icon, tools: tools
            )
        }
    }

    /// Auto-injected tools matching the current search. Filtering the resolved set
    /// rather than a hardcoded name list keeps the section honest when the
    /// injection rules change — the old version searched 7 fixed names whether or
    /// not the role actually received them. On Autovisor, `macos_*` tools are excluded
    /// here so they are not duplicated beside the dedicated `MACOS INTEGRATIONS` section.
    private var visibleAutoInjectedTools: [String] {
        ToolSelectionLogic.visibleAutoInjectedTools(
            autoInjectedTools: autoInjectedTools,
            excludesMacOSIntegrations: isManagedSingletonRole,
            searchText: searchText
        )
    }

    /// Read-only `MACOS INTEGRATIONS` rows for `query`, non-private so tests can inspect
    /// what this view hands the pure helper (mirroring `mcpSections(matching:)`).
    func macOSIntegrationRows(matching query: String) -> [MacOSIntegrationToolRow] {
        ToolSelectionLogic.macOSIntegrationRows(
            isManagedSingletonRole: isManagedSingletonRole,
            policy: macOSPolicy,
            searchText: query,
            descriptions: toolDescriptions
        )
    }

    /// Locked tools matching the current search (shown in the Required section).
    private var visibleLockedTools: [String] {
        guard !lockedTools.isEmpty else { return [] }
        if searchText.isEmpty { return lockedTools }
        let query = searchText.lowercased()
        return lockedTools.filter { $0.lowercased().contains(query) }
    }

    /// Per-tool precondition wording. Sourced from `ToolAvailabilityRequirement` so
    /// this list and the role-list badge's tooltip name the same blocker with the
    /// same words — two surfaces describing one runtime filter.
    private var toolHints: [String: String] {
        var hints: [String: String] = [:]
        hints[ToolNames.analyzeImage] = ToolAvailabilityRequirement.visionModel
            .hint(isMet: isVisionConfigured)
        // The two approval-gated families: `governing` names the requirement the way the
        // badge does; a requirement with a met hint (`computerUse`, `bashEnabled`) reads as
        // met exactly when the family is not `.withheld`.
        for tool in ToolHandlerRegistry.computerUseTools.union(ToolHandlerRegistry.shellTools) {
            guard let requirement = ToolAvailabilityRequirement.governing(
                tool, isDefaultStorage: false, approval: approval)
            else { continue }
            let family = ToolHandlerRegistry.shellTools.contains(tool) ? approval.bash : approval.computerUse
            hints[tool] = requirement.hint(isMet: requirement != .humanApprover && !family.isWithheld)
        }
        let gitTools = ToolHandlerRegistry.gitReadTools.union(ToolHandlerRegistry.gitWriteTools)
        for tool in ToolHandlerRegistry.defaultStorageBlocked {
            // Git tools need the work folder to be an actual git repo (not just any
            // folder) — `LLMExecutionService.filterForGitAvailability` strips them
            // at runtime when `.git` is missing. This view doesn't know the repo
            // state, so it states the precondition unconditionally.
            hints[tool] = (gitTools.contains(tool)
                ? ToolAvailabilityRequirement.gitRepository
                : ToolAvailabilityRequirement.workFolder).unmetHint
        }
        return hints
    }

    var body: some View {
        let descriptions = toolDescriptions
        let macOSRows = ToolSelectionLogic.macOSIntegrationRows(
            isManagedSingletonRole: isManagedSingletonRole,
            policy: macOSPolicy,
            searchText: searchText,
            descriptions: descriptions
        )
        let autoInjected = visibleAutoInjectedTools
        VStack(spacing: 0) {
            // Toolbar
            HStack(spacing: Spacing.small) {
                SearchFieldView(placeholder: "Filter tools...", text: $searchText)

                Button {
                    withAnimation(reduceMotion ? nil : Animations.quick) {
                        showDescriptions.toggle()
                    }
                } label: {
                    Image(systemName: showDescriptions ? "info.square.fill" : "info.square")
                        .font(Typography.termBase)
                        .foregroundStyle(showDescriptions ? Colors.accent : Colors.textSecondary)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(showDescriptions ? "Hide descriptions" : "Show descriptions")
                .accessibilityLabel(showDescriptions ? "Hide tool descriptions" : "Show tool descriptions")

                Spacer()

                Text("\(selectedTools.intersection(editableToolNames).count)/\(editableToolNames.count)")
                    .font(Typography.caption)
                    .foregroundStyle(Colors.textSecondary)
                    .monospacedDigit()
                    .fixedSize()

                Button {
                    selectedTools = ToolSelectionLogic.toggledSelectAll(
                        selected: selectedTools, editable: editableToolNames
                    )
                } label: {
                    Text(ToolSelectionLogic.isAllEditableSelected(selected: selectedTools, editable: editableToolNames)
                        ? "Clear All" : "Select All")
                        .font(Typography.caption)
                        .fixedSize()
                }
                .buttonStyle(.plain)
                .foregroundStyle(Colors.accent)
            }
            .padding(.horizontal, Spacing.medium)
            .padding(.vertical, Spacing.small)

            TerminalDivider()

            // Categories
            if filteredCategories.isEmpty && autoInjected.isEmpty
                && visibleLockedTools.isEmpty && macOSRows.isEmpty
                && mcpSections.isEmpty && unplaceableMCPGrants.isEmpty {
                NTMSSearchEmptyState(searchText: searchText)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        if !visibleLockedTools.isEmpty {
                            RequiredToolsSection(tools: visibleLockedTools)
                        }

                        if !autoInjected.isEmpty {
                            AutoInjectedToolsSection(
                                tools: autoInjected,
                                producedArtifacts: producedArtifacts,
                                delegationHint: delegationHint,
                                isManagedSingletonRole: isManagedSingletonRole
                            )
                        }

                        if !macOSRows.isEmpty {
                            MacOSIntegrationsToolsSection(
                                rows: macOSRows,
                                showDescriptions: showDescriptions
                            )
                        }

                        ForEach(filteredCategories) { category in
                            ToolCategorySection(
                                name: category.name,
                                icon: category.icon,
                                tools: category.tools,
                                selectedTools: $selectedTools,
                                toolHints: toolHints,
                                toolDescriptions: descriptions,
                                showDescriptions: showDescriptions
                            )
                        }

                        // After the built-ins, never among them: an MCP tool comes from
                        // somewhere else and the person granting it should see whose it is.
                        ForEach(mcpSections) { section in
                            MCPToolSectionView(
                                section: section,
                                selectedTools: $selectedTools,
                                showDescriptions: showDescriptions
                            )
                        }

                        if !unplaceableMCPGrants.isEmpty {
                            MCPUnplaceableGrantsSection(
                                names: unplaceableMCPGrants,
                                selectedTools: $selectedTools
                            )
                        }
                    }
                    .padding(.horizontal, Spacing.medium)
                    .padding(.bottom, Spacing.medium)
                }
            }
        }
    }
}

// MARK: - Auto-Injected Tools Section

private struct AutoInjectedToolsSection: View {
    /// Already resolved AND already search-filtered by the parent. Only active
    /// injections reach here — an inactive row was confusing because it looked
    /// identical to a tool the user could toggle on. Auto-injection semantics are:
    /// either the system adds it, or it does not apply to this role.
    let tools: [String]
    let producedArtifacts: [String]
    let delegationHint: String
    var isManagedSingletonRole: Bool = false

    /// Per-tool wording. Deliberately local: the SET of injected tools is the rule
    /// (owned by the resolver), the copy explaining each one is presentation.
    private func hint(for toolName: String) -> String {
        ToolSelectionLogic.autoInjectedHint(
            for: toolName,
            producedArtifacts: producedArtifacts,
            delegationHint: delegationHint,
            isManagedSingletonRole: isManagedSingletonRole
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Header
            HStack(spacing: Spacing.xs) {
                Image(systemName: "bolt")
                    .font(Typography.term2xs)
                    .foregroundStyle(Colors.warning)
                MonoLabel(text: "Auto-injected", accent: true)
            }
            .padding(.horizontal, Spacing.small)
            .padding(.top, Spacing.medium)
            .padding(.bottom, Spacing.xs)

            ForEach(tools, id: \.self) { toolName in
                autoInjectedRow(toolName: toolName, hint: hint(for: toolName))
            }
        }
    }

    private func autoInjectedRow(toolName: String, hint: String) -> some View {
        HStack(spacing: Spacing.small) {
            StatusGlyph(glyph: TerminalGlyph.done, color: Colors.success)
                .frame(width: 16)

            Text(toolName)
                .font(Typography.termBase)

            Text("Auto")
                .font(Typography.termXs.weight(.semibold))
                .lineLimit(1)
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(Colors.successTint)
                .overlay(
                    Rectangle()
                        .strokeBorder(Colors.success.opacity(DynamicTintOpacity.stroke), lineWidth: Spacing.hairline)
                )
                .foregroundStyle(Colors.success)

            Spacer()

            Text(hint)
                .font(Typography.term2xs)
                .foregroundStyle(Colors.textSecondary)
                .lineLimit(1)
        }
        .padding(.horizontal, Spacing.small)
        .padding(.vertical, Spacing.xs)
    }
}

// MARK: - Required Tools Section

/// Mandatory, non-removable tools (e.g. the Autovisor manager's management toolset).
/// Rendered as locked rows so the user sees them but can't toggle them off.
private struct RequiredToolsSection: View {
    let tools: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: Spacing.xs) {
                Image(systemName: "lock")
                    .font(Typography.term2xs)
                    .foregroundStyle(Colors.textSecondary)
                MonoLabel(text: "Required")
            }
            .padding(.horizontal, Spacing.small)
            .padding(.top, Spacing.medium)
            .padding(.bottom, Spacing.xs)

            VStack(spacing: 0) {
                ForEach(tools, id: \.self) { tool in
                    HStack(spacing: Spacing.small) {
                        StatusGlyph(glyph: TerminalGlyph.done, color: Colors.textTertiary)
                            .frame(width: 16)

                        Text(tool)
                            .font(Typography.termBase)
                            .foregroundStyle(Colors.textSecondary)

                        Spacer(minLength: 0)

                        Text("Required")
                            .font(Typography.termXs.weight(.semibold))
                            .lineLimit(1)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(Colors.neutralTint)
                            .overlay(
                                Rectangle()
                                    .strokeBorder(Colors.borderSubtle, lineWidth: Spacing.hairline)
                            )
                            .foregroundStyle(Colors.textSecondary)
                    }
                    .padding(.horizontal, Spacing.small)
                    .padding(.vertical, 5)
                }
            }
            .background(Colors.surfaceCard)
            .overlay(
                Rectangle()
                    .strokeBorder(Colors.borderSubtle, lineWidth: Spacing.hairline)
            )
        }
    }
}

// MARK: - macOS Integrations Section

/// Read-only section shown exclusively for Autovisor listing the three native macOS
/// integration tools (`macos_calendar`, `macos_reminders`, `macos_contacts`) with live
/// status derived from `MacOSIntegrationPolicy` (single source of truth in Settings → Autovisor).
private struct MacOSIntegrationsToolsSection: View {
    let rows: [MacOSIntegrationToolRow]
    var showDescriptions: Bool = false

    private var enabledCount: Int {
        rows.count { $0.status != .disabled }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: Spacing.xs) {
                Image(systemName: "macwindow")
                    .font(Typography.term2xs)
                    .foregroundStyle(Colors.textSecondary)
                    .frame(width: 14)

                MonoLabel(text: ToolSelectionLogic.macOSIntegrationsSectionTitle)

                Spacer()

                Text("\(enabledCount)/\(rows.count)")
                    .font(Typography.term2xs)
                    .foregroundStyle(Colors.textSecondary)
                    .monospacedDigit()
                    .lineLimit(1)
                    .fixedSize()
            }
            .padding(.horizontal, Spacing.small)
            .padding(.top, Spacing.medium)
            .padding(.bottom, Spacing.xs)

            VStack(spacing: 0) {
                ForEach(rows) { row in
                    MacOSIntegrationToolRowView(
                        row: row,
                        description: showDescriptions ? row.description : nil
                    )
                }
            }
            .background(Colors.surfaceCard)
            .overlay(
                Rectangle()
                    .strokeBorder(Colors.borderSubtle, lineWidth: Spacing.hairline)
            )
        }
    }
}

private struct MacOSIntegrationToolRowView: View {
    let row: MacOSIntegrationToolRow
    let description: String?

    private struct StatusStyle {
        let glyph: String
        let color: Color
        let badgeForeground: Color
        let badgeBackground: Color
        let badgeBorder: Color
    }

    private var style: StatusStyle {
        switch row.status {
        case .activeAllPasses:
            StatusStyle(
                glyph: TerminalGlyph.done,
                color: Colors.success,
                badgeForeground: Colors.success,
                badgeBackground: Colors.successTint,
                badgeBorder: Colors.borderStrong
            )
        case .interactiveOnly:
            StatusStyle(
                glyph: TerminalGlyph.review,
                color: Colors.warning,
                badgeForeground: Colors.warning,
                badgeBackground: Colors.warningTint,
                badgeBorder: Colors.borderStrong
            )
        case .disabled:
            StatusStyle(
                glyph: TerminalGlyph.skipped,
                color: Colors.textTertiary,
                badgeForeground: Colors.textSecondary,
                badgeBackground: Colors.neutralTint,
                badgeBorder: Colors.borderSubtle
            )
        }
    }

    private var statusGlyph: String { style.glyph }
    private var statusColor: Color { style.color }
    private var badgeForeground: Color { style.badgeForeground }
    private var badgeBackground: Color { style.badgeBackground }
    private var badgeBorder: Color { style.badgeBorder }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.small) {
            StatusGlyph(glyph: statusGlyph, color: statusColor)
                .frame(width: 16)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: Spacing.small) {
                    Text(row.toolName)
                        .font(Typography.termBase)
                        .foregroundStyle(row.status == .disabled ? Colors.textSecondary : Colors.textPrimary)
                        .lineLimit(1)

                    Text(row.status.badgeLabel)
                        .font(Typography.termXs.weight(.semibold))
                        .lineLimit(1)
                        .fixedSize()
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(badgeBackground)
                        .overlay(
                            Rectangle()
                                .strokeBorder(badgeBorder, lineWidth: Spacing.hairline)
                        )
                        .foregroundStyle(badgeForeground)

                    Spacer(minLength: Spacing.small)

                    Text(row.hint)
                        .font(Typography.term2xs)
                        .foregroundStyle(Colors.textSecondary)
                        .lineLimit(1)
                }

                if let description, !description.isEmpty {
                    Text(description)
                        .font(Typography.term2xs)
                        .foregroundStyle(Colors.textSecondary)
                        .lineLimit(1)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, Spacing.small)
        .padding(.vertical, 5)
        .contentShape(Rectangle())
        .help(row.hint)
    }
}

// MARK: - Tool Category Section

private struct ToolCategorySection: View {
    let name: String
    let icon: String
    let tools: [String]
    @Binding var selectedTools: Set<String>
    var toolHints: [String: String] = [:]
    var toolDescriptions: [String: String] = [:]
    var showDescriptions: Bool = false

    private var selectedInCategory: Int {
        tools.count { selectedTools.contains($0) }
    }

    private var allSelected: Bool {
        tools.allSatisfy { selectedTools.contains($0) }
    }

    private func toolBinding(for tool: String) -> Binding<Bool> {
        Binding(
            get: { selectedTools.contains(tool) },
            set: { isSelected in
                if isSelected { selectedTools.insert(tool) }
                else { selectedTools.remove(tool) }
            }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Category header
            HStack(spacing: Spacing.xs) {
                Image(systemName: icon)
                    .font(Typography.term2xs)
                    .foregroundStyle(Colors.textSecondary)
                    .frame(width: 14)

                MonoLabel(text: name)

                Spacer()

                if !tools.isEmpty {
                    Button {
                        if allSelected {
                            for tool in tools { selectedTools.remove(tool) }
                        } else {
                            for tool in tools { selectedTools.insert(tool) }
                        }
                    } label: {
                        Text(allSelected ? "Clear" : "All")
                            .font(Typography.term2xs)
                            .lineLimit(1)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Colors.accent)
                }

                Text("\(selectedInCategory)/\(tools.count)")
                    .font(Typography.term2xs)
                    .foregroundStyle(Colors.textSecondary)
                    .monospacedDigit()
                    .lineLimit(1)
                    .fixedSize()
            }
            .padding(.horizontal, Spacing.small)
            .padding(.top, Spacing.medium)
            .padding(.bottom, Spacing.xs)

            // Tool rows
            VStack(spacing: 0) {
                ForEach(tools, id: \.self) { tool in
                    ToolRow(
                        name: tool,
                        isSelected: toolBinding(for: tool),
                        hint: toolHints[tool],
                        description: showDescriptions ? toolDescriptions[tool] : nil
                    )
                }
            }
            .background(Colors.surfaceCard)
            .overlay(
                Rectangle()
                    .strokeBorder(Colors.borderSubtle, lineWidth: Spacing.hairline)
            )
        }
    }
}

// MARK: - Tool Row

struct ToolSelectionRowContent: View {
    let name: String
    let isOn: Bool
    let description: String?
    let trailingText: String?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.small) {
            Image(systemName: isOn ? "checkmark.square" : "square")
                .font(Typography.termBase)
                .foregroundStyle(isOn ? Colors.accent : Colors.textTertiary)
                .frame(width: 16, alignment: .center)

            VStack(alignment: .leading, spacing: 2) {
                Text(name)
                    .font(Typography.termBase)
                    .foregroundStyle(isOn ? Colors.textPrimary : Colors.textSecondary)

                if let description {
                    Text(description)
                        .font(Typography.term2xs)
                        .foregroundStyle(Colors.textSecondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 0)

            if let trailingText {
                Text(trailingText)
                    .font(Typography.term2xs)
                    .foregroundStyle(Colors.textSecondary)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, Spacing.small)
        .padding(.vertical, 5)
        .contentShape(Rectangle())
    }
}

private struct ToolRow: View {
    let name: String
    @Binding var isSelected: Bool
    let hint: String?
    let description: String?
    @State private var isHovered = false

    var body: some View {
        Button {
            isSelected.toggle()
        } label: {
            ToolSelectionRowContent(
                name: name,
                isOn: isSelected,
                description: description,
                trailingText: hint
            )
        }
        .buttonStyle(.plain)
        .background(isHovered ? Colors.surfaceHover : .clear)
        .trackHover($isHovered)
    }
}

#Preview("Tool Selector") {
    @Previewable @State var selected: Set<String> = [
        "read_file", "write_file", "edit_file", "list_files", "search",
        "git_status", "git_add", "git_commit", "git_diff",
        "run_xcodebuild",
        "ask_teammate", "request_team_meeting",
        "update_scratchpad",
        "ask_supervisor",
    ]
    ToolSelectionView(
        selectedTools: $selected,
        producedArtifacts: ["Engineering Notes"],
        isVisionConfigured: true,
        approval: .available,
        autoInjectedTools: [ToolNames.createArtifact, ToolNames.concludeMeeting],
        delegationHint: ""
    )
    .frame(width: 460, height: 600)
    .background(Colors.surfacePrimary)
}
#Preview("Empty Selection") {
    @Previewable @State var selected: Set<String> = []
    ToolSelectionView(
        selectedTools: $selected,
        producedArtifacts: [],
        isVisionConfigured: false,
        approval: ToolApprovalAvailability(bash: .withheld(.switchedOff), computerUse: .withheld(.switchedOff), humanPresent: true),
        autoInjectedTools: [ToolNames.askSupervisor, ToolNames.askSupervisorForm],
        delegationHint: ""
    )
    .frame(width: 460, height: 600)
    .background(Colors.surfacePrimary)
}

#Preview("All Selected") {
    @Previewable @State var selected = Set(
        ToolConstants.displayCategories.flatMap(\.tools)
    )
    ToolSelectionView(
        selectedTools: $selected,
        producedArtifacts: ["Product Requirements", "Design Spec"],
        isVisionConfigured: true,
        approval: .available,
        autoInjectedTools: [ToolNames.createArtifact],
        delegationHint: ""
    )
    .frame(width: 460, height: 600)
    .background(Colors.surfacePrimary)
}

#Preview("Read-Only Tools") {
    @Previewable @State var selected: Set<String> = [
        "read_file", "read_lines", "list_files", "search",
        "git_status", "git_log", "git_diff", "git_branch_list",
    ]
    ToolSelectionView(
        selectedTools: $selected,
        producedArtifacts: [],
        isVisionConfigured: false,
        approval: ToolApprovalAvailability(bash: .withheld(.switchedOff), computerUse: .withheld(.switchedOff), humanPresent: true),
        autoInjectedTools: [ToolNames.askSupervisor, ToolNames.askSupervisorForm],
        delegationHint: ""
    )
    .frame(width: 460, height: 600)
    .background(Colors.surfacePrimary)
}

#Preview("Autovisor — macOS Integrations (Blush)") {
    @Previewable @State var selected = Set(AutovisorConstants.managerDefaultToolIDs)
    let _ = PreviewFixtures.applyTheme(.blush)
    let policy: MacOSIntegrationPolicy = {
        var p = MacOSIntegrationPolicy.default
        p.masterEnabled = true
        p.calendar.enabled = true
        p.calendar.read = .allow
        p.reminders.enabled = true
        p.reminders.read = .ask
        p.contacts.enabled = false
        return p
    }()
    ToolSelectionView(
        selectedTools: $selected,
        producedArtifacts: [],
        isVisionConfigured: true,
        approval: ToolApprovalAvailability(
            bashMode: .semiAutomatic,
            computerUseMode: .semiAutomatic,
            humanPresent: false
        ),
        autoInjectedTools: [ToolNames.askSupervisorForm, ToolNames.macOSCalendar],
        delegationHint: "",
        lockedTools: AutovisorConstants.managerMandatoryToolIDs,
        restrictToTools: Set(AutovisorConstants.managerDefaultToolIDs),
        isManagedSingletonRole: true,
        macOSPolicy: policy
    )
    .fontDesign(.monospaced)
    .tint(Colors.accent)
    .preferredColorScheme(.light)
    .frame(width: 740, height: 680)
    .background(Colors.surfacePrimary)
}

#Preview("Autovisor — macOS Off (Blush)") {
    @Previewable @State var selected = Set(AutovisorConstants.managerDefaultToolIDs)
    let _ = PreviewFixtures.applyTheme(.blush)
    ToolSelectionView(
        selectedTools: $selected,
        producedArtifacts: [],
        isVisionConfigured: true,
        approval: ToolApprovalAvailability(
            bashMode: .semiAutomatic,
            computerUseMode: .semiAutomatic,
            humanPresent: false
        ),
        autoInjectedTools: [ToolNames.askSupervisorForm],
        delegationHint: "",
        lockedTools: AutovisorConstants.managerMandatoryToolIDs,
        restrictToTools: Set(AutovisorConstants.managerDefaultToolIDs),
        isManagedSingletonRole: true,
        macOSPolicy: .default
    )
    .fontDesign(.monospaced)
    .tint(Colors.accent)
    .preferredColorScheme(.light)
    .frame(width: 740, height: 680)
    .background(Colors.surfacePrimary)
}

#Preview("Autovisor — macOS Descriptions (Blush)") {
    let _ = PreviewFixtures.applyTheme(.blush)
    let policy: MacOSIntegrationPolicy = {
        var p = MacOSIntegrationPolicy.default
        p.masterEnabled = true
        p.calendar.enabled = true
        p.calendar.read = .allow
        p.reminders.enabled = true
        p.reminders.read = .ask
        p.contacts.enabled = false
        return p
    }()
    let descriptions = Dictionary(
        uniqueKeysWithValues: ToolHandlerRegistry.allSchemas.map { ($0.name, $0.description) }
    )
    let rows = ToolSelectionLogic.macOSIntegrationRows(
        isManagedSingletonRole: true,
        policy: policy,
        searchText: "",
        descriptions: descriptions
    )
    VStack(spacing: 0) {
        MacOSIntegrationsToolsSection(rows: rows, showDescriptions: true)
            .padding(Spacing.medium)
        Spacer()
    }
    .fontDesign(.monospaced)
    .tint(Colors.accent)
    .preferredColorScheme(.light)
    .frame(width: 740, height: 260)
    .background(Colors.surfacePrimary)
}

