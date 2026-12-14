import AppKit
import SwiftUI

// MARK: - Settings View

/// Main settings window with sidebar navigation
struct SettingsView: View {
    @AppStorage(UserDefaultsKeys.activeTheme) private var activeThemeRaw: String = Theme.defaultTheme.rawValue

    private var activeTheme: Theme {
        Theme(rawValue: activeThemeRaw) ?? Theme.defaultTheme
    }

    nonisolated enum SettingsTab: String, CaseIterable, Identifiable, Codable {
        case llm = "LLM"
        case workFolder = "Work Folder"
        case autovisor = "Autovisor"
        /// "Agent Access" until 2026-11-08. A cold read of the sidebar took that name for what
        /// this app's OWN roles may reach — 3 of 3 readers, with Agent Tools right below — and
        /// none for the server an outside agent connects to. The name follows Xcode's ("Allow
        /// external agents to use Xcode tools"); the subtitle says which way it points. The raw
        /// value is also the stored `selectedSettingsTab`: a stored "Agent Access" no longer
        /// decodes, so Settings opens once on LLM after the upgrade.
        case externalAgents = "External Agents"
        case general = "General"
        case theme = "Theme"
        case dictation = "Dictation"
        case vision = "Vision"
        case exploratorySearch = "Exploratory Search"
        case benchmark = "Benchmark"
        case toolBehavior = "Tool Behavior"
        case bash = "Bash"
        case computerUse = "Computer Use"
        case debug = "Debug"
        case teams = "Teams"
        case generateTeam = "Generate Team"
        case tools = "Tools"
        case mcpServers = "MCP Servers"
        case help = "Help"
        case updates = "Updates"

        var id: String { rawValue }

        private static let iconMap: [SettingsTab: String] = [
            .llm: "brain", .benchmark: "speedometer", .workFolder: "folder",
            .autovisor: AutovisorConstants.symbolName,
            .externalAgents: HostedMCPConstants.symbolName,
            .general: "gearshape",
            .theme: "paintbrush.pointed",
            .dictation: "mic", .vision: "eye", .exploratorySearch: "binoculars",
            .toolBehavior: "slider.horizontal.3",
            .bash: "terminal",
            .computerUse: "cursorarrow.rays",
            .debug: "ladybug",
            .teams: "rectangle.3.group",
            .generateTeam: "square.grid.2x2",
            .tools: "wrench.and.screwdriver", .mcpServers: "server.rack",
            .help: "questionmark.circle",
            .updates: "arrow.down.to.line",
        ]

        var icon: String { Self.iconMap[self] ?? "questionmark" }

        /// A second line under the tab's name, for a tab whose name alone reads the wrong way
        /// round; `nil` for the rest. External Agents is the one: under its name alone 1 of 3
        /// cold readers got who uses whom, with this line 3 of 3 (2026-11-08). The LLM row's
        /// second line is live state and comes from its own row.
        var subtitle: String? { Self.subtitleMap[self] }

        private static let subtitleMap: [SettingsTab: String] = [
            .externalAgents: "Let Claude Code, Codex… use NanoTeams",
        ]
    }

    nonisolated struct SettingsSection: Identifiable {
        let id: String
        /// `nil` renders the section with no `MonoLabel` header (a pinned, header-less group).
        let title: String?
        let tabs: [SettingsTab]
    }

    /// Single source of truth for the sidebar grouping (pinned by `SettingsSidebarSectionsTests`).
    /// Membership rules — so sections don't regrow into a grab-bag like the old 7-tab "Advanced":
    /// - (pinned) Updates + LLM: header-less quick-access rows at the very top — the two screens
    ///   reached most often. LLM is also the default tab (`storedTab` below) and the setting the
    ///   whole app hangs off, so it renders as the one hero row (`SettingsLLMHeroRow`) — emphasis
    ///   by weight and live status, not by position. Capped at two tabs by
    ///   `SettingsSidebarSectionsTests` — a pinned group that grows stops being pinned.
    /// - Workspace: who does the work in this folder — the folder itself, its teams, and the
    ///   automation supervising them
    /// - Capabilities: optional add-ons the app can switch on, app-scoped. Three are
    ///   model-powered, each with its own server/model (Vision, Exploratory Search, Generate
    ///   Team — the last is generation defaults + LLM override, capability-shaped rather than
    ///   folder-shaped); External Agents is the fourth — an external agent may drive the app —
    ///   with a port and tokens instead of a model. The app's primary model endpoint is pinned
    ///   at the top, not here. (The tab sat under Application until 2026-11-08, for being
    ///   app-wide; it is no app-shell preference.)
    /// - Agent Tools: governs what agents may execute and how far tools reach (gates → caps → registry)
    /// - Application: personal app-shell preferences (Dictation is input, not a model)
    /// - Support: maintenance and diagnostics — Benchmark lives here because it measures the
    ///   configured endpoint's generation speed and grants no capability
    nonisolated static let sidebarSections: [SettingsSection] = [
        SettingsSection(id: "pinned", title: nil, tabs: [.updates, .llm]),
        SettingsSection(id: "workspace", title: "Workspace", tabs: [.workFolder, .teams, .autovisor]),
        SettingsSection(id: "capabilities", title: "Capabilities",
                        tabs: [.vision, .exploratorySearch, .generateTeam, .externalAgents]),
        SettingsSection(id: "agentTools", title: "Agent Tools",
                        tabs: [.bash, .computerUse, .toolBehavior, .tools, .mcpServers]),
        SettingsSection(id: "application", title: "Application", tabs: [.general, .theme, .dictation]),
        SettingsSection(id: "support", title: "Support", tabs: [.benchmark, .debug, .help]),
    ]

    @AppStorage(UserDefaultsKeys.selectedSettingsTab) private var storedTab: SettingsTab = .llm
    /// External Agents' Add agent / Reissue sheet. Presented HERE, above the tab switch: a button
    /// in the main window retargets `storedTab` while the sheet is up
    /// (`SettingsNavigation.open(tab:)`), and a sheet the tab presented went down with the tab,
    /// taking a token nobody had copied (review 2026-11-08).
    @State private var externalAgentSheet: ExternalAgentSheet.Entry?
    @State private var filterQuery = ""
    @State private var keyMonitor: Any?
    @FocusState private var isFilterFocused: Bool

    var body: some View {
        // Custom flat sidebar + detail (mirrors MainLayoutView) — replaces the
        // native NavigationSplitView, whose draggable divider, collapse control,
        // and vibrancy column don't match the terminal design.
        HStack(spacing: 0) {
            settingsSidebar
                .frame(width: 230)
                .frame(maxHeight: .infinity)
                .overlay(alignment: .trailing) {
                    Rectangle()
                        .fill(Colors.borderSubtle.opacity(0.55))
                        .frame(width: 1)
                        .ignoresSafeArea()
                }

            // Detail in a NavigationStack so per-tab navigationTitle/toolbars still work.
            NavigationStack {
                settingsContent
                    .background(Colors.surfacePrimary)
                    .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 900, minHeight: 700)
        .background(Colors.surfacePrimary)
        .preferredColorScheme(activeTheme.preferredColorScheme)
        .toggleStyle(.terminal)
        .sheet(item: $externalAgentSheet) { entry in
            ExternalAgentSheetHost(entry: entry)
        }
        .onAppear { installFilterKeyMonitor() }
        .onDisappear { removeFilterKeyMonitor() }
    }

    // MARK: - Sidebar

    private static let flatSidebarEntries: [(sectionID: String, title: String?, tab: SettingsTab)] = {
        var entries: [(sectionID: String, title: String?, tab: SettingsTab)] = []
        for section in sidebarSections {
            for tab in section.tabs {
                entries.append((section.id, section.title, tab))
            }
        }
        return entries
    }()

    private var filteredSections: [SettingsSection] {
        let query = filterQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return Self.sidebarSections }
        var sections: [SettingsSection] = []
        var currentID: String?
        var currentTitle: String?
        var currentTabs: [SettingsTab] = []
        for entry in Self.flatSidebarEntries {
            let matches = (entry.title?.localizedCaseInsensitiveContains(query) == true)
                || entry.tab.rawValue.localizedCaseInsensitiveContains(query)
                || (entry.tab.subtitle?.localizedCaseInsensitiveContains(query) == true)
            guard matches else { continue }
            if currentID != entry.sectionID {
                if let currentID, !currentTabs.isEmpty {
                    sections.append(SettingsSection(id: currentID, title: currentTitle, tabs: currentTabs))
                }
                currentID = entry.sectionID
                currentTitle = entry.title
                currentTabs = [entry.tab]
            } else {
                currentTabs.append(entry.tab)
            }
        }
        if let currentID, !currentTabs.isEmpty {
            sections.append(SettingsSection(id: currentID, title: currentTitle, tabs: currentTabs))
        }
        return sections
    }

    private var settingsSidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                TextField("Filter settings", text: $filterQuery)
                    .textFieldStyle(.plain)
                    .font(Typography.termSm)
                    .foregroundStyle(Colors.textPrimary)
                    .focused($isFilterFocused)
                    .onExitCommand {
                        if !filterQuery.isEmpty {
                            filterQuery = ""
                        } else {
                            isFilterFocused = false
                        }
                    }
                    .inputSurface(
                        .field,
                        leading: {
                            Text("/")
                                .font(Typography.termSm)
                                .fontWeight(.semibold)
                                .foregroundStyle(Colors.accent)
                                .padding(.trailing, Spacing.xxs)
                                .accessibilityHidden(true)
                        },
                        trailing: {
                            if !filterQuery.isEmpty {
                                Button {
                                    filterQuery = ""
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(Typography.termXs)
                                        .foregroundStyle(Colors.textSecondary)
                                        .frame(width: 16, height: 16)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Clear settings filter")
                            }
                        }
                    )
            }
            .padding(.horizontal, Spacing.s)
            .padding(.top, Spacing.xs)
            .padding(.bottom, Spacing.xs)
            .background(Colors.surfaceBackground)

            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    let sections = filteredSections
                    if sections.isEmpty {
                        VStack(alignment: .leading, spacing: Spacing.xs) {
                            Text("NO MATCHING SETTINGS")
                                .font(Typography.term2xs)
                                .tracking(Typography.labelTracking)
                                .foregroundStyle(Colors.textSecondary)
                                .lineLimit(1)
                            Button("Clear filter") {
                                filterQuery = ""
                            }
                            .buttonStyle(.terminalSecondary)
                        }
                        .padding(Spacing.m)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        ForEach(sections) { section in
                            settingsSection(section)
                        }
                    }
                }
                .padding(.bottom, Spacing.s)
            }
        }
        .background(Colors.surfaceBackground.ignoresSafeArea())
    }

    private func settingsSection(_ section: SettingsSection) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if let title = section.title {
                Text(title.uppercased())
                    .font(Typography.term2xs.weight(.semibold))
                    .tracking(Typography.labelTracking)
                    .foregroundStyle(Colors.textSecondary)
                    .lineLimit(1)
                    .padding(.horizontal, Spacing.m)
                    .padding(.top, Spacing.xsPlus)
                    .padding(.bottom, Spacing.xxs)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityAddTraits(.isHeader)
            }

            VStack(alignment: .leading, spacing: 0) {
                ForEach(section.tabs) { tab in
                    // LLM is THE emphasized tab (see the pinned-group rationale on
                    // `sidebarSections`), so it renders as the hero row wherever the
                    // grouping puts it — the array stays the pure source of truth.
                    if tab == .llm {
                        SettingsLLMHeroRow(isSelected: storedTab == tab) {
                            storedTab = tab
                        }
                    } else {
                        SettingsRowView(tab: tab, isSelected: storedTab == tab) {
                            storedTab = tab
                        }
                    }
                }
            }
            .padding(.top, 0)
            .padding(.bottom, section.title == nil ? Spacing.xxs : 0)
        }
    }

    private func installFilterKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard !isFilterFocused,
                  event.charactersIgnoringModifiers == "/",
                  event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
                  let keyWindow = NSApp.keyWindow,
                  keyWindow.identifier?.rawValue == SettingsNavigation.settingsWindowID,
                  keyWindow.attachedSheet == nil,
                  !(keyWindow.firstResponder is NSTextView),
                  !(keyWindow.firstResponder is NSTextField)
            else {
                return event
            }
            Task { @MainActor in
                isFilterFocused = true
            }
            return nil
        }
    }

    private func removeFilterKeyMonitor() {
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
    }

    // MARK: - Content

    @ViewBuilder
    private var settingsContent: some View {
        // Pin the window title to "Settings" regardless of selected tab —
        // the sidebar already shows the current tab in the highlight cell,
        // so duplicating it in the title bar (`General` / `LLM` / etc.)
        // reads as redundant. Title applied once via `Group` so the chrome
        // stays stable across tab switches.
        Group {
            switch storedTab {
            case .llm:
                LLMSettingsView()
            case .workFolder:
                WorkFolderSettingsView()
            case .autovisor:
                AutovisorSettingsView()
            case .externalAgents:
                // Wrapped at the DISPATCH, not inside the tab: one place decides that a beta
                // surface is gated, and no future entry point into the tab can skip it.
                BetaGate(feature: .externalAgents) {
                    ExternalAgentsSettingsView(agentSheet: $externalAgentSheet)
                }
            case .general:
                GeneralSettingsView()
            case .theme:
                ThemeSettingsView()
            case .dictation:
                DictationSettingsView()
            case .vision:
                VisionSettingsView()
            case .exploratorySearch:
                ExploratorySearchSettingsView()
            case .benchmark:
                BenchmarkSettingsView()
            case .toolBehavior:
                ToolBehaviorSettingsView()
            case .bash:
                BashSettingsView()
            case .computerUse:
                ComputerUseSettingsView()
            case .debug:
                DebugSettingsView()
            case .teams:
                TeamEditorView()
            case .generateTeam:
                GenerateTeamSettingsView()
            case .tools:
                ToolDefinitionEditorView()
            case .mcpServers:
                BetaGate(feature: .mcpServers) {
                    MCPServersSettingsView()
                }
            case .help:
                HelpSettingsView()
            case .updates:
                UpdatesSettingsView()
            }
        }
        .navigationTitle("")
    }

}

// MARK: - LLM Hero Row

/// The one emphasized sidebar row: LLM is the setting the whole app hangs off, so its
/// row carries live state — the configured model (or the provider, before a model is
/// picked) and the reachability dot — instead of the plain icon+label the other tabs get.
/// Internal rather than `private` so `subtitle(modelName:provider:)` stays pinned from
/// `SettingsSidebarSectionsTests`.
struct SettingsLLMHeroRow: View {
    let isSelected: Bool
    let onSelect: () -> Void

    // Observed HERE, not on the sidebar (CLAUDE.md View Conventions #11): the monitor's
    // poll tick and LLM-config edits re-render only this leaf, not the whole section list.
    @Environment(LLMStatusMonitor.self) private var monitor
    @Environment(StoreConfiguration.self) private var configuration

    @State private var isHovered = false
    private static let iconWidth: CGFloat = 18

    private static let tab = SettingsView.SettingsTab.llm

    var body: some View {
        let isReachable = monitor.isReachable
        Button(action: onSelect) {
            HStack(alignment: .firstTextBaseline, spacing: Spacing.s) {
                Image(systemName: Self.tab.icon)
                    .font(Typography.termSm.weight(.regular))
                    .foregroundStyle(Colors.accent)
                    .frame(width: Self.iconWidth)

                VStack(alignment: .leading, spacing: Spacing.xxs) {
                    Text(Self.tab.rawValue)
                        .font(Typography.termRow)
                        .foregroundStyle(Colors.textPrimary)
                        .lineLimit(1)
                    Text(Self.subtitle(modelName: configuration.llmModelName, provider: configuration.llmProvider))
                        .font(Typography.termXs)
                        .foregroundStyle(Colors.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Spacer()

                Rectangle()
                    .fill(isReachable ? Colors.success : Colors.error)
                    .frame(width: 6, height: 6)
            }
            .padding(.horizontal, Spacing.m)
            .padding(.vertical, Spacing.xxs)
            .frame(maxWidth: .infinity, minHeight: 24, alignment: .leading)
            .contentShape(Rectangle())
            .background(
                isSelected ? Colors.accentTint : (isHovered ? Colors.surfaceHover : Color.clear),
                ignoresSafeAreaEdges: []
            )
            .overlay(alignment: .leading) {
                Rectangle()
                    .fill(isSelected ? Colors.accent : .clear)
                    .frame(width: 2)
            }
        }
        .buttonStyle(.plain)
        .trackHover($isHovered)
        .animationWithReduceMotion(Animations.quick, value: isHovered)
        .animationWithReduceMotion(Animations.quick, value: isSelected)
        .help(LLMStatusIndicator.tooltip(isReachable: isReachable, lastCheckedAt: monitor.lastCheckedAt))
        .accessibilityLabel("LLM settings — \(isReachable ? "online" : "offline")")
        .accessibilityHint("Configure llm settings")
        // Opening Settings is an explicit user gesture, same as opening the status-bar
        // model picker — the case `checkNow()`'s doc names; without it the dot is up to
        // one poll interval stale exactly when the user came to look at it. Coalescing
        // against an in-flight probe is built into the monitor.
        .task { await monitor.checkNow() }
    }

    /// What the second line shows: the configured model, or the provider before any
    /// model is picked. Trims because a whitespace-only model name would render as a
    /// blank line — which reads as a layout bug rather than "not configured".
    nonisolated static func subtitle(modelName: String, provider: LLMProvider) -> String {
        let trimmed = modelName.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? provider.displayName : trimmed
    }
}

// MARK: - Settings Row

private struct SettingsRowView: View {
    let tab: SettingsView.SettingsTab
    let isSelected: Bool
    let onSelect: () -> Void

    @State private var isHovered = false
    private static let iconWidth: CGFloat = 18

    var body: some View {
        Button(action: onSelect) {
            // A subtitled row keeps its icon on the NAME's line: centred, the icon would float
            // beside the subtitle's wrap. A plain row stays centred, as it always was.
            HStack(alignment: tab.subtitle == nil ? .center : .firstTextBaseline, spacing: Spacing.s) {
                Image(systemName: tab.icon)
                    .font(Typography.termSm.weight(.regular))
                    .foregroundStyle(isSelected ? Colors.accent : Colors.textSecondary)
                    .frame(width: Self.iconWidth)

                VStack(alignment: .leading, spacing: Spacing.xxs) {
                    Text(tab.rawValue)
                        // Fixed weight across selected / unselected so the cell
                        // height + glyph metrics don't reflow on selection — DS
                        // signals selection through the accentTint fill + left bar, not
                        // through type-weight emphasis.
                        .font(Typography.termRow)
                        .foregroundStyle(Colors.textPrimary)
                        .lineLimit(1)
                    if let subtitle = tab.subtitle {
                        Text(subtitle)
                            .font(Typography.termXs)
                            // textSecondary, like the LLM row's second line: this line carries
                            // the meaning, and textTertiary measures 2.5–3.8:1 on the sidebar
                            // in the light themes.
                            .foregroundStyle(Colors.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                Spacer()
            }
            .padding(.horizontal, Spacing.m)
            .padding(.vertical, Spacing.xxs)
            .frame(maxWidth: .infinity, minHeight: 24, alignment: .leading)
            .contentShape(Rectangle())
            .background(
                isSelected ? Colors.accentTint : (isHovered ? Colors.surfaceHover : Color.clear),
                ignoresSafeAreaEdges: []
            )
            .overlay(alignment: .leading) {
                Rectangle()
                    .fill(isSelected ? Colors.accent : .clear)
                    .frame(width: 2)
            }
        }
        .buttonStyle(.plain)
        .trackHover($isHovered)
        .animationWithReduceMotion(Animations.quick, value: isHovered)
        .animationWithReduceMotion(Animations.quick, value: isSelected)
        .accessibilityHint("Configure \(tab.rawValue.lowercased()) settings")
    }
}

// MARK: - Preview

#Preview {
    @Previewable @State var store = PreviewStore.make()
    @Previewable @State var modelCatalog = PreviewStore.catalog()
    @Previewable @State var embeddingCatalog = PreviewStore.embeddingCatalog()
    @Previewable @State var dictation = DictationService()
    @Previewable @State var llmStatusMonitor = LLMStatusMonitor()
    @Previewable @State var contextEditor = WorkFolderContextEditor(save: { _, _ in .noFolder }, openFolder: { nil })
    @Previewable @State var previewDefaults: UserDefaults = {
        let suiteName = "com.nanoteams.preview.settings"
        let storage = UserDefaults(suiteName: suiteName) ?? UserDefaults()
        storage.removePersistentDomain(forName: suiteName)
        return storage
    }()
    SettingsView()
        .environment(store)
        .environment(store.engineState)
        .environment(store.configuration)
        .environment(store.streamingPreviewManager)
        .environment(store.contextFill)
        .environment(modelCatalog)
        .environment(embeddingCatalog)
        .environment(dictation)
        .environment(AppUpdateState(config: store.configuration))
        .environment(llmStatusMonitor)
        .environment(PreviewStore.benchmarkSweepRunner(store: store))
        .environment(contextEditor)
        .defaultAppStorage(previewDefaults)
        .fontDesign(.monospaced)
        .tint(Colors.accent)
        .frame(width: 900, height: 700)
}
