import AppKit
import SwiftUI

// MARK: - Preview Fixtures

/// Populated, deterministic SwiftUI `#Preview` fixtures for full-window visual review.
///
/// Mirrors a real macOS session (`NanoTeamsAgentCheck` with long shared-prefix task titles,
/// project context, enabled Autovisor, Splash endpoint, timeline events, and optional inbox
/// notifications) so chrome duplication, wrapping, and truncation show up in Canvas and
/// `./render_preview.sh` renders instead of hiding behind an empty `PreviewStore.make()`.
///
/// Every orchestrator/catalog/configuration is built through `PreviewStore.*` so all outward
/// seams remain inert (`OrchestratorTestConstructionPinTests` & `swiftui_declarations.py --axis v1`).
/// Sample strings stay in English to satisfy `UIStringLanguagePinTests`, preserving full-length
/// shared prefixes to stress-test sidebar and narrow-window truncation.
// periphery:ignore - used in #Preview macros
@MainActor
enum PreviewFixtures {

    enum WindowScenario {
        /// Running workspace with 4 realistic tasks, Autovisor ON (`WORKING`), 0 pending notifications,
        /// and 5+ `RECENT ACTIVITY` timeline events on the active task.
        case watchtowerAllClear
        /// Same workspace with 3 active `NEEDS YOU` notifications:
        /// `INPUT` from Tech Lead, `REVIEW` acceptance from Software Engineer, and `FAILED` build step.
        case watchtowerNeedsYou
        /// Active multi-role `FAANG Team` task open on Team Board with completed artifacts,
        /// active running step, reasoning/thinking blocks, tool calls, role icons, and graph open.
        case teamBoardSplit
    }

    static let workFolderURL = URL(fileURLWithPath: "/Users/dev/Projects/NanoTeamsAgentCheck")
    static let workFolderName = "NanoTeamsAgentCheck"
    static let workFolderContext =
        #"Project: "Castle Against the Dark" — 2D HTML5 Canvas tower-defense game with enemy waves, dynamic lighting, and gold economy."#

    static let autovisorTaskID = 99
    static let autovisorGoal = AutovisorGoalPresets.personalAssistant.goalText
    static let autovisorMemory =
        "v0.4 wave spawner green; next up: combat loop refactor + boss telegraph SFX. Keep canvas 60 fps at 1280×720."

    // MARK: - Store & Dependencies

    static func makeConfiguration() -> StoreConfiguration {
        PreviewStore.configuration([
            StoreConfiguration.Keys.llmProvider: LLMProvider.splash.rawValue,
            StoreConfiguration.Keys.llmBaseURL: "http://127.0.0.1:8000",
            StoreConfiguration.Keys.llmModel: PreviewStore.servedSplashModel.suggestedName,
        ])
    }

    static func makeReadyMonitor() -> LLMStatusMonitor {
        let monitor = LLMStatusMonitor()
        monitor.noteReachable()
        return monitor
    }

    static func makeAppStorage(theme: Theme, graphVisible: Bool = true) -> UserDefaults {
        let suiteName = "com.nanoteams.preview.\(theme.rawValue)"
        let defaults = UserDefaults(suiteName: suiteName) ?? UserDefaults()
        defaults.set(theme.rawValue, forKey: UserDefaultsKeys.activeTheme)
        defaults.set(graphVisible, forKey: UserDefaultsKeys.graphPanelVisible)
        return defaults
    }

    static func applyTheme(_ theme: Theme) {
        #if DEBUG
        Theme._testUseIsolatedStorage(
            PreviewConfigurationStorage([UserDefaultsKeys.activeTheme: theme.rawValue])
        )
        #endif
    }

    static func makeStore(for scenario: WindowScenario) -> NTMSOrchestrator {
        let store = PreviewStore.make()
        let now = Date()
        let faangTeam = TeamTemplateFactory.faang()
        let teams = [faangTeam] + Team.defaultTeams.filter { $0.templateID != faangTeam.templateID }

        var settings = ProjectSettings.defaults
        settings.context = workFolderContext
        settings.contextUpdatedAt = now.addingTimeInterval(-900)
        settings.autovisorEnabled = true
        settings.autovisorDriver = .builtInModel
        settings.autovisorGoal = autovisorGoal
        settings.autovisorMemory = autovisorMemory

        let state = WorkFolderState(
            name: workFolderName,
            activeTeamID: faangTeam.id,
            activeTaskID: 1,
            autovisorTaskID: autovisorTaskID
        )
        let projection = WorkFolderProjection(
            state: state,
            settings: settings,
            teams: teams
        )

        let tasks: [NTMSTask]
        switch scenario {
        case .watchtowerAllClear:
            tasks = makeAllClearTasks(team: faangTeam, now: now)
        case .watchtowerNeedsYou:
            tasks = makeNeedsYouTasks(team: faangTeam, now: now)
        case .teamBoardSplit:
            tasks = makeTeamBoardTasks(team: faangTeam, now: now)
        }

        let activeTask = tasks[0]
        let loaded = Dictionary(uniqueKeysWithValues: tasks.dropFirst().map { ($0.id, $0) })
        let summaries = tasks.map { $0.toSummary() }

        store.workFolderURL = workFolderURL
        store.snapshot = WorkFolderContext(
            projection: projection,
            tasksIndex: TasksIndex(tasks: summaries),
            toolDefinitions: [],
            activeTaskID: activeTask.id,
            activeTask: activeTask,
            loadedTasks: loaded
        )
        store.activeTask = activeTask
        #if DEBUG
        store._setActiveTaskID(activeTask.id)
        #endif
        store.taskFacts.replaceAll(with: summaries)

        // Autovisor + active task running states drive sidebar pulse and status bar telemetry.
        store.engineState[autovisorTaskID] = .running
        switch scenario {
        case .watchtowerAllClear, .teamBoardSplit:
            store.engineState[activeTask.id] = .running
        case .watchtowerNeedsYou:
            store.engineState[activeTask.id] = .needsSupervisorInput
            store.engineState[4] = .failed
        }

        return store
    }

    // MARK: - Task Scenarios

    private static func makeAllClearTasks(team: Team, now: Date) -> [NTMSTask] {
        let runningTask = NTMSTask(
            id: 1,
            title: "Castle Against the Dark: full combat system refactor and enemy wave pacing",
            supervisorTask: "Move damage calculation, enemy waves, and tower cooldowns onto a deterministic 60 Hz tick without Canvas FPS drops.",
            status: .running,
            createdAt: now.addingTimeInterval(-1_800),
            updatedAt: now.addingTimeInterval(-120),
            runs: [
                Run(
                    id: 1,
                    createdAt: now.addingTimeInterval(-1_800),
                    updatedAt: now.addingTimeInterval(-120),
                    steps: [
                        makeStep(
                            in: team,
                            systemRoleID: "productManager",
                            status: .done,
                            createdAt: now.addingTimeInterval(-1_680),
                            completedAt: now.addingTimeInterval(-1_260),
                            artifacts: [
                                Artifact(name: "Product Requirements", createdAt: now.addingTimeInterval(-1_260))
                            ]
                        ),
                        makeStep(
                            in: team,
                            systemRoleID: "techLead",
                            status: .done,
                            createdAt: now.addingTimeInterval(-1_200),
                            completedAt: now.addingTimeInterval(-600),
                            artifacts: [
                                Artifact(name: "Implementation Plan", createdAt: now.addingTimeInterval(-600))
                            ]
                        ),
                        makeStep(
                            in: team,
                            systemRoleID: "softwareEngineer",
                            status: .running,
                            createdAt: now.addingTimeInterval(-540),
                            messages: [
                                StepMessage(
                                    role: .softwareEngineer,
                                    content: "Migrating WaveDirector and CombatLoop to a fixed 16.6 ms timestep."
                                )
                            ]
                        ),
                    ],
                    roleStatuses: roleStatuses(in: team, overrides: [
                        "supervisor": .done,
                        "productManager": .done,
                        "techLead": .done,
                        "softwareEngineer": .working,
                    ]),
                    teamID: team.id
                )
            ],
            preferredTeamID: team.id
        )

        let donePolish = makeCompletedTask(
            id: 2,
            title: "Castle Against the Dark: micro-polish for HUD layout and WebAudio SFX",
            brief: "Improve gold counter contrast, add subtle camera shake, and tune tower shot audio cues.",
            team: team,
            finishedAt: now.addingTimeInterval(-10_800)
        )

        let donePrototype = makeCompletedTask(
            id: 3,
            title: #"2D web game "Castle Against the Dark" on Canvas — core loop prototype"#,
            brief: "Build the first playable castle-defense loop with 3 tower types and a fog-of-war map.",
            team: team,
            finishedAt: now.addingTimeInterval(-12_600)
        )

        let scheduledSmoke = NTMSTask(
            id: 4,
            title: "Nightly Canvas build smoke test and FPS benchmark across waves 1–20",
            supervisorTask: "Run headless waves 1–20 at 23:30 and record minimum 1% low FPS.",
            status: .paused,
            createdAt: now.addingTimeInterval(-14_400),
            updatedAt: now.addingTimeInterval(-2_400),
            runs: [],
            preferredTeamID: team.id,
            recurrence: TaskRecurrence(
                rule: .dailyAt(hour: 23, minute: 30, weekdays: []),
                isEnabled: true,
                nextFireAt: now.addingTimeInterval(2_700),
                lastFiredAt: now.addingTimeInterval(-86_400)
            )
        )

        return [runningTask, donePolish, donePrototype, scheduledSmoke]
    }

    private static func makeNeedsYouTasks(team: Team, now: Date) -> [NTMSTask] {
        let activeNeedsYou = NTMSTask(
            id: 1,
            title: "Castle Against the Dark: full combat system refactor and enemy wave pacing",
            supervisorTask: "Move damage calculation, enemy waves, and tower cooldowns onto a deterministic 60 Hz tick.",
            status: .needsSupervisorInput,
            createdAt: now.addingTimeInterval(-1_900),
            updatedAt: now.addingTimeInterval(-90),
            runs: [
                Run(
                    id: 1,
                    createdAt: now.addingTimeInterval(-1_900),
                    updatedAt: now.addingTimeInterval(-90),
                    steps: [
                        makeStep(
                            in: team,
                            systemRoleID: "productManager",
                            status: .done,
                            createdAt: now.addingTimeInterval(-1_800),
                            completedAt: now.addingTimeInterval(-1_400),
                            artifacts: [
                                Artifact(name: "Product Requirements", createdAt: now.addingTimeInterval(-1_400))
                            ]
                        ),
                        makeStep(
                            in: team,
                            systemRoleID: "techLead",
                            status: .needsSupervisorInput,
                            createdAt: now.addingTimeInterval(-1_200),
                            updatedAt: now.addingTimeInterval(-180),
                            supervisorQuestion:
                            "Keep a fixed 60 Hz physics timestep with an accumulator, or switch to clamped deltaTime (50 ms max) for lower-power laptops?"
                        ),
                        makeStep(
                            in: team,
                            systemRoleID: "softwareEngineer",
                            status: .needsApproval,
                            createdAt: now.addingTimeInterval(-900),
                            updatedAt: now.addingTimeInterval(-90),
                            artifacts: [
                                Artifact(name: "Engineering Notes", createdAt: now.addingTimeInterval(-90))
                            ],
                            messages: [
                                StepMessage(
                                    role: .softwareEngineer,
                                    content: "Implemented spatial hash grid and projectile pools — ready for acceptance."
                                )
                            ]
                        ),
                    ],
                    roleStatuses: roleStatuses(in: team, overrides: [
                        "supervisor": .done,
                        "productManager": .done,
                        "techLead": .working,
                        "softwareEngineer": .needsAcceptance,
                    ]),
                    teamID: team.id
                )
            ],
            preferredTeamID: team.id
        )

        let donePolish = makeCompletedTask(
            id: 2,
            title: "Castle Against the Dark: micro-polish for HUD layout and WebAudio SFX",
            brief: "Improve gold counter contrast and tune WebAudio shot effects.",
            team: team,
            finishedAt: now.addingTimeInterval(-10_800)
        )

        let donePrototype = makeCompletedTask(
            id: 3,
            title: #"2D web game "Castle Against the Dark" on Canvas — core loop prototype"#,
            brief: "First playable castle-defense loop with 3 tower types.",
            team: team,
            finishedAt: now.addingTimeInterval(-12_600)
        )

        let failedNightly = NTMSTask(
            id: 4,
            title: "Nightly Canvas build smoke test and FPS benchmark across waves 1–20",
            supervisorTask: "Run headless waves 1–20 at 23:30 and verify the bundle build.",
            status: .failed,
            createdAt: now.addingTimeInterval(-3_600),
            updatedAt: now.addingTimeInterval(-300),
            runs: [
                Run(
                    id: 1,
                    createdAt: now.addingTimeInterval(-600),
                    updatedAt: now.addingTimeInterval(-300),
                    steps: [
                        makeStep(
                            in: team,
                            systemRoleID: "sre",
                            status: .failed,
                            createdAt: now.addingTimeInterval(-540),
                            completedAt: now.addingTimeInterval(-300),
                            messages: [
                                StepMessage(
                                    role: .sre,
                                    content: "npm run build exited with status 1: missing asset manifest."
                                )
                            ]
                        )
                    ],
                    roleStatuses: roleStatuses(in: team, overrides: [
                        "supervisor": .done,
                        "sre": .failed,
                    ]),
                    teamID: team.id
                )
            ],
            preferredTeamID: team.id,
            recurrence: TaskRecurrence(
                rule: .dailyAt(hour: 23, minute: 30, weekdays: []),
                isEnabled: true,
                nextFireAt: now.addingTimeInterval(2_700),
                lastFiredAt: now.addingTimeInterval(-600)
            )
        )

        return [activeNeedsYou, donePolish, donePrototype, failedNightly]
    }

    private static func makeTeamBoardTasks(team: Team, now: Date) -> [NTMSTask] {
        let richTask = NTMSTask(
            id: 1,
            title: "Castle Against the Dark: full combat system refactor and enemy wave pacing",
            supervisorTask:
            "Move damage calculation, enemy waves, and tower cooldowns onto a deterministic 60 Hz tick, eliminate per-frame allocations, and document the engine architecture.",
            status: .running,
            createdAt: now.addingTimeInterval(-2_400),
            updatedAt: now.addingTimeInterval(-45),
            runs: [
                Run(
                    id: 1,
                    createdAt: now.addingTimeInterval(-2_400),
                    updatedAt: now.addingTimeInterval(-45),
                    steps: [
                        makeStep(
                            in: team,
                            systemRoleID: "productManager",
                            status: .done,
                            createdAt: now.addingTimeInterval(-2_340),
                            completedAt: now.addingTimeInterval(-1_920),
                            artifacts: [
                                Artifact(name: "Product Requirements", createdAt: now.addingTimeInterval(-1_920))
                            ],
                            llmConversation: [
                                LLMMessage(
                                    createdAt: now.addingTimeInterval(-2_040),
                                    role: .assistant,
                                    content:
                                    "Prepared the combat specification: steady 60 fps across waves 1–20, deterministic boss spawning, and predictable splash-damage falloff.",
                                    thinking:
                                    "Lock down measurable acceptance criteria:\n1. 1% low FPS >= 55 with 250 active enemies\n2. Zero GC spikes from projectile pooling\n3. Preserve balance across waves 1–5"
                                )
                            ]
                        ),
                        makeStep(
                            in: team,
                            systemRoleID: "techLead",
                            status: .done,
                            createdAt: now.addingTimeInterval(-1_860),
                            completedAt: now.addingTimeInterval(-1_140),
                            artifacts: [
                                Artifact(name: "Implementation Plan", createdAt: now.addingTimeInterval(-1_140))
                            ],
                            toolCalls: [
                                StepToolCall(
                                    createdAt: now.addingTimeInterval(-1_740),
                                    name: "list_files",
                                    argumentsJSON: #"{"path": "src/engine"}"#,
                                    resultJSON: #"{"files": ["GameLoop.js", "WaveDirector.js", "TowerSystem.js", "SpatialGrid.js"]}"#
                                ),
                                StepToolCall(
                                    createdAt: now.addingTimeInterval(-1_620),
                                    name: "read_file",
                                    argumentsJSON: #"{"path": "src/engine/GameLoop.js"}"#,
                                    resultJSON: #"{"lines": 148, "status": "ok"}"#
                                ),
                            ],
                            llmConversation: [
                                LLMMessage(
                                    createdAt: now.addingTimeInterval(-1_260),
                                    role: .assistant,
                                    content:
                                    "Split the refactor into three stages: a fixed 16.6 ms accumulator in `GameLoop.js`, a reusable `ProjectilePool`, and a 64×64 spatial grid for tower targeting.",
                                    thinking:
                                    "Current `TowerSystem.js` scans every enemy in O(N*M) per frame. Switching to SpatialGrid with 64 px cells cuts distance checks by roughly 8x."
                                )
                            ]
                        ),
                        makeStep(
                            in: team,
                            systemRoleID: "softwareEngineer",
                            status: .running,
                            createdAt: now.addingTimeInterval(-1_020),
                            updatedAt: now.addingTimeInterval(-45),
                            artifacts: [
                                Artifact(name: "Engineering Notes", createdAt: now.addingTimeInterval(-180))
                            ],
                            toolCalls: [
                                StepToolCall(
                                    createdAt: now.addingTimeInterval(-600),
                                    name: "read_file",
                                    argumentsJSON: #"{"path": "src/engine/TowerSystem.js"}"#,
                                    resultJSON: #"{"lines": 212, "status": "ok"}"#
                                ),
                                StepToolCall(
                                    createdAt: now.addingTimeInterval(-320),
                                    name: "edit_file",
                                    argumentsJSON: #"{"path": "src/engine/WaveDirector.js", "summary": "switch spawn timers to fixed ticks"}"#,
                                    resultJSON: #"{"applied": true}"#
                                ),
                                StepToolCall(
                                    createdAt: now.addingTimeInterval(-110),
                                    name: "bash",
                                    argumentsJSON: #"{"command": "npm test -- --run combat"}"#,
                                    resultJSON: #"{"exitCode": 0, "passed": 18}"#
                                ),
                            ],
                            llmConversation: [
                                LLMMessage(
                                    createdAt: now.addingTimeInterval(-80),
                                    role: .assistant,
                                    content:
                                    "Moved `WaveDirector.js` and `ProjectilePool` onto fixed ticks; all 18 combat tests pass. Wiring `SpatialGrid` into mortar splash damage and verifying map-edge boundaries now.",
                                    thinking:
                                    "Ensure mortar splash cannot double-hit an enemy straddling two grid cells by stamping a `queryToken` on each entity instead of allocating a temporary `Set`."
                                )
                            ]
                        ),
                    ],
                    roleStatuses: roleStatuses(in: team, overrides: [
                        "supervisor": .done,
                        "productManager": .done,
                        "uxResearcher": .done,
                        "uxDesigner": .done,
                        "techLead": .done,
                        "softwareEngineer": .working,
                        "codeReviewer": .idle,
                        "sre": .idle,
                        "tpm": .idle,
                    ]),
                    teamID: team.id
                )
            ],
            preferredTeamID: team.id
        )

        var siblingTasks = Array(makeAllClearTasks(team: team, now: now).dropFirst())
        siblingTasks.insert(richTask, at: 0)
        return siblingTasks
    }

    // MARK: - Helpers

    private static func makeCompletedTask(
        id: Int,
        title: String,
        brief: String,
        team: Team,
        finishedAt: Date
    ) -> NTMSTask {
        NTMSTask(
            id: id,
            title: title,
            supervisorTask: brief,
            status: .done,
            createdAt: finishedAt.addingTimeInterval(-1_800),
            updatedAt: finishedAt,
            runs: [
                Run(
                    id: 1,
                    createdAt: finishedAt.addingTimeInterval(-1_800),
                    updatedAt: finishedAt,
                    steps: [
                        makeStep(
                            in: team,
                            systemRoleID: "softwareEngineer",
                            status: .done,
                            createdAt: finishedAt.addingTimeInterval(-1_200),
                            completedAt: finishedAt
                        )
                    ],
                    roleStatuses: roleStatuses(in: team, base: .done),
                    teamID: team.id
                )
            ],
            closedAt: finishedAt,
            preferredTeamID: team.id
        )
    }

    private static func roleID(in team: Team, systemRoleID: String) -> String {
        team.roles.first { $0.systemRoleID == systemRoleID }?.id ?? systemRoleID
    }

    private static func roleStatuses(
        in team: Team,
        base: RoleExecutionStatus = .idle,
        overrides: [String: RoleExecutionStatus] = [:]
    ) -> [String: RoleExecutionStatus] {
        var result: [String: RoleExecutionStatus] = [:]
        for role in team.roles {
            result[role.id] = base
        }
        for (systemRoleID, status) in overrides {
            result[roleID(in: team, systemRoleID: systemRoleID)] = status
        }
        return result
    }

    /// Constructs `StepExecution` directly via its memberwise initializer so `toolCalls` is passed
    /// at construction rather than mutated post-init (`AskCallIndexTests.testToolCallsWriterSet_isClosed`).
    private static func makeStep(
        in team: Team,
        systemRoleID: String,
        status: StepStatus,
        createdAt: Date,
        updatedAt: Date? = nil,
        completedAt: Date? = nil,
        artifacts: [Artifact] = [],
        messages: [StepMessage] = [],
        toolCalls: [StepToolCall] = [],
        llmConversation: [LLMMessage] = [],
        supervisorQuestion: String? = nil
    ) -> StepExecution {
        let roleDef = team.roles.first { $0.systemRoleID == systemRoleID } ?? team.roles[0]
        let deps = roleDef.dependencies
        let title = deps.producesArtifacts.isEmpty
            ? "work"
            : deps.producesArtifacts.joined(separator: ", ")
        return StepExecution(
            id: roleDef.id,
            role: Role.fromDefinition(roleDef),
            title: title,
            expectedArtifacts: deps.producesArtifacts,
            status: status,
            createdAt: createdAt,
            updatedAt: updatedAt ?? completedAt ?? createdAt,
            completedAt: completedAt,
            messages: messages,
            artifacts: artifacts,
            toolCalls: toolCalls,
            needsSupervisorInput: supervisorQuestion != nil,
            supervisorQuestion: supervisorQuestion,
            llmConversation: llmConversation
        )
    }
}

// MARK: - Main Window Preview Host

/// Reusable full-window preview container that wires an isolated `PreviewStore`, theme storage,
/// AppKit appearance (so light themes like `.blush` render pink even when macOS runs Dark Mode),
/// and optional active-task navigation without modifying production view bodies.
// periphery:ignore - used in #Preview macros
struct PreviewMainWindowHost: View {
    let theme: Theme
    let selectsActiveTask: Bool
    let width: CGFloat
    let height: CGFloat

    @State private var store: NTMSOrchestrator
    @State private var config: StoreConfiguration
    @State private var catalog: ModelCatalog
    @State private var embeddingCatalog: EmbeddingModelCatalog
    @State private var llmMonitor: LLMStatusMonitor
    @State private var folderAccess = FolderAccessManager()
    @State private var updateState: AppUpdateState
    @State private var dictation = DictationService()
    private let appStorage: UserDefaults

    init(
        scenario: PreviewFixtures.WindowScenario,
        theme: Theme,
        selectsActiveTask: Bool = false,
        width: CGFloat,
        height: CGFloat
    ) {
        PreviewFixtures.applyTheme(theme)
        let config = PreviewFixtures.makeConfiguration()
        self.theme = theme
        self.selectsActiveTask = selectsActiveTask
        self.width = width
        self.height = height
        self.appStorage = PreviewFixtures.makeAppStorage(theme: theme, graphVisible: true)
        _store = State(initialValue: PreviewFixtures.makeStore(for: scenario))
        _config = State(initialValue: config)
        _catalog = State(initialValue: PreviewStore.catalog(serving: PreviewStore.servedSplashModel))
        _embeddingCatalog = State(initialValue: PreviewStore.embeddingCatalog())
        _llmMonitor = State(initialValue: PreviewFixtures.makeReadyMonitor())
        _updateState = State(initialValue: AppUpdateState(config: config))
    }

    private var effectiveColorScheme: ColorScheme {
        theme.preferredColorScheme ?? .dark
    }

    var body: some View {
        let _ = PreviewFixtures.applyTheme(theme)
        MainLayoutView()
            .id(theme.rawValue)
            .environment(store)
            .environment(store.contextFill)
            .environment(store.engineState)
            .environment(config)
            .environment(store.streamingPreviewManager)
            .environment(folderAccess)
            .environment(updateState)
            .environment(llmMonitor)
            .environment(catalog)
            .environment(embeddingCatalog)
            .environment(dictation)
            .defaultAppStorage(appStorage)
            .fontDesign(.monospaced)
            .tint(Colors.accent)
            .environment(\.colorScheme, effectiveColorScheme)
            .preferredColorScheme(effectiveColorScheme)
            .transaction { transaction in
                transaction.disablesAnimations = true
                transaction.animation = nil
            }
            .background(PreviewAppearanceAnchor(isDark: effectiveColorScheme == .dark))
            .frame(width: width, height: height)
            .onAppear {
                if selectsActiveTask {
                    NotificationCenter.default.post(name: .navigateToActiveTask, object: nil)
                }
            }
    }
}

/// Pins the hosting preview window's `NSAppearance` locally so `Colors.nsThemed`'s dynamic
/// `NSColor` provider resolves `.aqua` for light palettes (e.g. `.blush`) regardless of the
/// host Mac's system appearance.
private struct PreviewAppearanceAnchor: NSViewRepresentable {
    let isDark: Bool

    func makeNSView(context: Context) -> AppearancePinView {
        let view = AppearancePinView()
        view.isDark = isDark
        return view
    }

    func updateNSView(_ nsView: AppearancePinView, context: Context) {
        nsView.isDark = isDark
        nsView.applyIfNeeded()
    }

    final class AppearancePinView: NSView {
        var isDark: Bool = true

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            applyIfNeeded()
        }

        func applyIfNeeded() {
            let targetName: NSAppearance.Name = isDark ? .darkAqua : .aqua
            if window?.appearance?.name != targetName {
                window?.appearance = NSAppearance(named: targetName)
            }
        }
    }
}
