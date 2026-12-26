import XCTest

@testable import NanoTeams

/// Pins the predicate that decides whether `analyze_image` stays in role
/// toolsets. Regression: when the user picked "Use global: <model>" in the
/// vision picker (which stores `visionModelName = ""`), `isVisionConfigured`
/// returned `false` and the tool was silently dropped, even though
/// `visionEnabled = true` and the global model was perfectly callable.
@MainActor
final class VisionConfigurationTests: XCTestCase {

    private var storage: InMemoryStorage!
    private var config: StoreConfiguration!

    override func setUp() async throws {
        try await super.setUp()
        storage = InMemoryStorage()
        config = StoreConfiguration(storage: storage)
        config.llmModelName = ""
        config.visionEnabled = false
        config.visionModelName = ""
        config.visionBaseURLString = ""
    }

    override func tearDown() async throws {
        config = nil
        storage = nil
        try await super.tearDown()
    }

    // MARK: - isVisionConfigured

    func testDisabled_overridesEverything() {
        config.visionEnabled = false
        config.visionModelName = "qwen-vl"
        config.llmModelName = "google/gemma-4"
        XCTAssertFalse(config.isVisionConfigured)
        XCTAssertNil(config.visionLLMConfig)
    }

    func testEnabled_butBothModelsEmpty_isNotConfigured() {
        config.visionEnabled = true
        config.visionModelName = ""
        config.llmModelName = ""
        XCTAssertFalse(config.isVisionConfigured)
        XCTAssertNil(config.visionLLMConfig)
    }

    func testEnabled_onSplashWithBlankModel_isConfiguredWheneverURLIsPresent() {
        config.llmProvider = .splash
        config.llmBaseURLString = "http://127.0.0.1:8000"
        config.llmModelName = ""
        config.visionEnabled = true
        config.visionModelName = ""
        XCTAssertTrue(config.isVisionConfigured)
        XCTAssertEqual(config.visionLLMConfig?.provider, .splash)
        XCTAssertEqual(config.visionLLMConfig?.baseURLString, "http://127.0.0.1:8000")
        XCTAssertEqual(config.visionLLMConfig?.modelName, "")

        config.llmBaseURLString = "   "
        XCTAssertFalse(config.isVisionConfigured)
        XCTAssertNil(config.visionLLMConfig)

        config.llmProvider = .lmStudio
        config.llmModelName = ""
        config.visionProvider = .splash
        config.visionBaseURLString = "http://127.0.0.1:8001"
        XCTAssertTrue(config.isVisionConfigured)
        XCTAssertEqual(config.visionLLMConfig?.provider, .splash)
        XCTAssertEqual(config.visionLLMConfig?.baseURLString, "http://127.0.0.1:8001")
    }

    /// Use global model: `visionModelName` is empty, but the global model
    /// is set. Pre-fix this returned `false` and broke vision.
    func testEnabled_visionEmpty_globalSet_isConfigured() {
        config.visionEnabled = true
        config.visionModelName = ""
        config.llmModelName = "google/gemma-4-26b-a4b"
        XCTAssertTrue(config.isVisionConfigured)
        let visionConfig = config.visionLLMConfig
        XCTAssertEqual(visionConfig?.modelName, "google/gemma-4-26b-a4b")
    }

    func testEnabled_visionOverride_takesPrecedence() {
        config.visionEnabled = true
        config.visionModelName = "qwen-vl"
        config.llmModelName = "google/gemma-4"
        XCTAssertTrue(config.isVisionConfigured)
        XCTAssertEqual(config.visionLLMConfig?.modelName, "qwen-vl")
    }

    func testEnabled_visionOverride_globalEmpty_stillConfigured() {
        config.visionEnabled = true
        config.visionModelName = "qwen-vl"
        config.llmModelName = ""
        XCTAssertTrue(config.isVisionConfigured)
        XCTAssertEqual(config.visionLLMConfig?.modelName, "qwen-vl")
    }

    func testEnabled_globalWhitespaceOnly_isNotConfigured() {
        config.visionEnabled = true
        config.visionModelName = ""
        config.llmModelName = "   \n  "
        XCTAssertFalse(config.isVisionConfigured)
        XCTAssertNil(config.visionLLMConfig)
    }

    /// I3: regression — pre-fix the override branch matched on `!isEmpty`
    /// directly, so a whitespace-only `visionModelName` reported `true`
    /// while the global-fallback branch (which trimmed) reported `false`.
    /// Both branches must trim symmetrically.
    func testEnabled_visionWhitespaceOnly_globalEmpty_isNotConfigured() {
        config.visionEnabled = true
        config.visionModelName = "   \n  "
        config.llmModelName = ""
        XCTAssertFalse(
            config.isVisionConfigured,
            "Whitespace-only vision model name must not be treated as a real value"
        )
        XCTAssertNil(config.visionLLMConfig)
    }

    /// I3: when whitespace-only override falls through, the global model
    /// (if real) wins. Order of trim/fallback must work.
    func testEnabled_visionWhitespace_globalSet_fallsBackToGlobal() {
        config.visionEnabled = true
        config.visionModelName = "   "
        config.llmModelName = "google/gemma-4-26b-a4b"
        config.llmBaseURLString = "http://127.0.0.1:1234"
        XCTAssertTrue(config.isVisionConfigured)
        XCTAssertEqual(config.visionLLMConfig?.modelName, "google/gemma-4-26b-a4b")
    }

    // MARK: - I3: empty baseURLString must filter at schema-time

    /// Pre-fix `visionLLMConfig` returned a `LLMConfig` with empty
    /// `baseURLString` whenever both URL fields were empty — request-time
    /// failure with a generic transport error instead of clean schema-time
    /// filtering.
    func testEnabled_modelSet_butBothURLsEmpty_returnsNil() {
        config.visionEnabled = true
        config.visionModelName = "qwen-vl"
        config.visionBaseURLString = ""
        config.llmBaseURLString = ""
        XCTAssertNil(
            config.visionLLMConfig,
            "Empty base URL on both override and global must return nil so the schema filter drops analyze_image"
        )
    }

    func testEnabled_modelSet_visionURLWhitespaceOnly_globalEmpty_returnsNil() {
        config.visionEnabled = true
        config.visionModelName = "qwen-vl"
        config.visionBaseURLString = "   "
        config.llmBaseURLString = ""
        XCTAssertNil(config.visionLLMConfig)
    }

    func testEnabled_modelSet_visionURLEmpty_globalSet_inheritsGlobalURL() {
        config.visionEnabled = true
        config.visionModelName = "qwen-vl"
        config.visionBaseURLString = ""
        config.llmBaseURLString = "http://10.0.0.1:1234"
        XCTAssertNotNil(config.visionLLMConfig)
        XCTAssertEqual(config.visionLLMConfig?.baseURLString, "http://10.0.0.1:1234")
    }

    // MARK: - visionLLMConfig URL fallback

    func testURL_visionEmpty_inheritsGlobalURL() {
        config.visionEnabled = true
        config.visionModelName = ""
        config.llmModelName = "google/gemma-4"
        config.llmBaseURLString = "http://127.0.0.1:1234"
        config.visionBaseURLString = ""
        XCTAssertEqual(config.visionLLMConfig?.baseURLString, "http://127.0.0.1:1234")
    }

    func testURL_visionOverride_takesPrecedence() {
        config.visionEnabled = true
        config.visionModelName = "qwen-vl"
        config.llmBaseURLString = "http://127.0.0.1:1234"
        config.visionBaseURLString = "http://10.0.0.5:1234"
        XCTAssertEqual(config.visionLLMConfig?.baseURLString, "http://10.0.0.5:1234")
    }

    // MARK: - Schema-filter integration

    /// Pins the actual filter in `LLMExecutionService+ToolResolution.swift:170`
    /// (`if delegate.visionLLMConfig == nil { remove analyze_image }`). The
    /// table-driven tests above pin the predicate, but a regression here —
    /// e.g. swapping `visionLLMConfig` for a different gate, or reversing
    /// the polarity — would slip past those without this end-to-end test.
    // I7: `async` keeps these tests off the sync-method path that aborted on
    // Xcode 26.3 when constructing `@MainActor` types as locals. CLAUDE.md
    // "Common API pitfalls when writing tests" — sync `@MainActor` tests that
    // re-assign / construct `@MainActor` instances inline race the runtime
    // isolation check.
    func testToolSchemas_analyzeImageDropped_whenVisionLLMConfigIsNil() async throws {
        let service = LLMExecutionService(repository: NTMSRepository())
        let delegate = MockLLMExecutionDelegate()
        delegate.visionLLMConfig = nil
        service.attach(delegate: delegate)

        let role = TeamRoleDefinition(
            id: UUID().uuidString,
            name: "Vision User",
            prompt: "p",
            toolIDs: [ToolNames.readFile, ToolNames.analyzeImage],
            usePlanningPhase: false,
            dependencies: RoleDependencies(requiredArtifacts: [], producesArtifacts: [])
        )
        let team = Team(
            name: "T", roles: [role], artifacts: [],
            settings: TeamSettings(), graphLayout: TeamGraphLayout()
        )

        let schemas = service.toolSchemas(for: .custom(id: "Vision User"), team: team, humanPresent: true)
        XCTAssertFalse(
            schemas.contains(where: { $0.name == ToolNames.analyzeImage }),
            "analyze_image must be filtered out when visionLLMConfig is nil"
        )
    }

    /// "Use global" case: `visionLLMConfig` is non-nil even though
    /// `visionModelName == ""`. The schema filter MUST keep `analyze_image`.
    /// Pre-fix this regressed because `visionLLMConfig` returned nil.
    func testToolSchemas_analyzeImageKept_whenUseGlobal() async throws {
        let service = LLMExecutionService(repository: NTMSRepository())
        let delegate = MockLLMExecutionDelegate()
        delegate.visionLLMConfig = LLMConfig(
            provider: .lmStudio,
            baseURLString: "http://127.0.0.1:1234",
            modelName: "google/gemma-4-26b-a4b",
            temperature: 0.0
        )
        service.attach(delegate: delegate)

        let role = TeamRoleDefinition(
            id: UUID().uuidString,
            name: "Vision User",
            prompt: "p",
            toolIDs: [ToolNames.readFile, ToolNames.analyzeImage],
            usePlanningPhase: false,
            dependencies: RoleDependencies(requiredArtifacts: [], producesArtifacts: [])
        )
        let team = Team(
            name: "T", roles: [role], artifacts: [],
            settings: TeamSettings(), graphLayout: TeamGraphLayout()
        )

        let schemas = service.toolSchemas(for: .custom(id: "Vision User"), team: team, humanPresent: true)
        XCTAssertTrue(
            schemas.contains(where: { $0.name == ToolNames.analyzeImage }),
            "analyze_image must stay in toolset when visionLLMConfig is set "
                + "(this is the regression: \"Use global\" → empty visionModelName "
                + "→ visionLLMConfig was nil → analyze_image silently dropped)"
        )
    }

    // MARK: - Default value (fresh install / reset)

    /// Vision is ON by default: a fresh install (no `visionEnabled` key in
    /// storage, no stored model) must come up enabled. `async` per I7 above —
    /// constructing `@MainActor` types inline in a sync test aborts on
    /// Xcode 26.3.
    func testDefault_freshStorage_visionEnabledIsTrue() async {
        let fresh = StoreConfiguration(storage: InMemoryStorage())
        XCTAssertTrue(fresh.visionEnabled)
    }

    /// An explicitly stored `false` (user toggled Vision off) must survive —
    /// the default only applies while the key is absent.
    func testDefault_storedFalse_wins() async {
        let seeded = InMemoryStorage()
        seeded.set(false, forKey: UserDefaultsKeys.visionEnabled)
        let config = StoreConfiguration(storage: seeded)
        XCTAssertFalse(config.visionEnabled)
    }

    func testDefault_storedTrue_wins() async {
        let seeded = InMemoryStorage()
        seeded.set(true, forKey: UserDefaultsKeys.visionEnabled)
        let config = StoreConfiguration(storage: seeded)
        XCTAssertTrue(config.visionEnabled)
    }

    /// Legacy upgrade path: an install with a configured vision model but no
    /// `visionEnabled` key yet (pre-toggle builds) must stay ON.
    func testDefault_legacyModelConfigured_noKey_staysEnabled() async {
        let seeded = InMemoryStorage()
        seeded.set("qwen-vl", forKey: UserDefaultsKeys.visionModelName)
        let config = StoreConfiguration(storage: seeded)
        XCTAssertTrue(config.visionEnabled)
    }

    /// `resetToDefaults()` must land on the same ON default. The `didSet`
    /// re-persists the assigned default immediately, so assert the RELOADED
    /// value — never key absence (see Грабли 2026-06-27).
    func testResetToDefaults_visionEnabledIsTrue() async {
        config.visionEnabled = false
        config.resetToDefaults()
        XCTAssertTrue(config.visionEnabled)
        let reloaded = StoreConfiguration(storage: storage)
        XCTAssertTrue(reloaded.visionEnabled)
    }

    // MARK: - Native main-model vision availability (`isVisionAvailable`)

    func testIsVisionAvailable_splashServedVisionTrue_keepsVisionConfiguredFalse_andAvailableTrue() throws {
        config.llmProvider = .splash
        config.llmBaseURLString = "http://127.0.0.1:8000"
        config.llmModelName = ""
        config.visionEnabled = false

        let visionServed = try XCTUnwrap(
            ServedModel(names: ["org/vlm:Q4", "local"], contextLength: 65_536, vision: true))
        config.adoptServedModel(visionServed, baseURL: "http://127.0.0.1:8000/", provider: .splash)

        XCTAssertFalse(config.isVisionConfigured, "separate Vision override remains off")
        XCTAssertNil(config.visionLLMConfig)
        XCTAssertTrue(config.isVisionAvailable, "native Splash vision satisfies availability")

        // Alias works too.
        config.llmModelName = "local"
        XCTAssertTrue(config.isVisionAvailable)

        // Restart onto a text-only model flips availability back off.
        let textServed = try XCTUnwrap(
            ServedModel(names: ["org/text:Q4"], contextLength: 65_536, vision: false))
        config.adoptServedModel(textServed, baseURL: "http://127.0.0.1:8000", provider: .splash)
        XCTAssertFalse(config.isVisionAvailable)

        // Switching to a different provider does not leak Splash's verdict.
        config.adoptServedModel(visionServed, baseURL: "http://127.0.0.1:8000", provider: .splash)
        XCTAssertTrue(config.isVisionAvailable)
        config.llmProvider = .lmStudio
        config.llmBaseURLString = "http://127.0.0.1:1234"
        config.llmModelName = "org/vlm:Q4"
        XCTAssertFalse(config.isVisionAvailable)
    }

    func testIsVisionAvailable_respectsRoleOverrides_andResetsOnResetToDefaults() throws {
        config.llmProvider = .lmStudio
        config.llmBaseURLString = "http://127.0.0.1:1234"
        config.llmModelName = "text-only"
        config.visionEnabled = false

        let roleVisionConfig = LLMConfig(
            provider: .lmStudio, baseURLString: "http://127.0.0.1:1234", modelName: "Qwen-VL")
        config.noteModelVisionSupport(true, for: roleVisionConfig)

        XCTAssertFalse(config.isVisionAvailable)
        XCTAssertTrue(config.isVisionAvailable(for: LLMOverride(modelName: "qwen-vl")))

        // Endpoint-only Splash role override reads the served model's vision flag for that server.
        let splashVision = try XCTUnwrap(
            ServedModel(names: ["org/vlm:Q4"], contextLength: 65_536, vision: true))
        config.noteServedModelVision(splashVision, baseURL: "http://127.0.0.1:8001", provider: .splash)
        XCTAssertTrue(config.isVisionAvailable(
            for: LLMOverride(baseURLString: "http://127.0.0.1:8001", provider: .splash)))

        // Reset clears transient observed verdicts.
        config.resetToDefaults()
        config.visionEnabled = false
        XCTAssertFalse(config.isVisionAvailable(for: LLMOverride(modelName: "qwen-vl")))
    }

    func testToolSchemas_keepsAnalyzeImageWhenCachedMainModelSupportsVision_andRespectsRoleOverride() async throws {
        let service = LLMExecutionService(repository: NTMSRepository())
        let delegate = MockLLMExecutionDelegate()
        delegate.visionLLMConfig = nil
        delegate.globalLLMConfig = LLMConfig(
            provider: .splash, baseURLString: "http://127.0.0.1:8000", modelName: "org/vlm:Q4")
        service.attach(delegate: delegate)
        service.noteServedModel(
            try XCTUnwrap(ServedModel(names: ["org/vlm:Q4"], contextLength: 65_536, vision: true)),
            baseURLString: "http://127.0.0.1:8000")

        let globalRole = TeamRoleDefinition(
            id: UUID().uuidString,
            name: "Global Role",
            prompt: "p",
            toolIDs: [ToolNames.readFile, ToolNames.analyzeImage],
            usePlanningPhase: false,
            dependencies: RoleDependencies(requiredArtifacts: [], producesArtifacts: [])
        )
        let textOverrideRole = TeamRoleDefinition(
            id: UUID().uuidString,
            name: "Text Override Role",
            prompt: "p",
            toolIDs: [ToolNames.readFile, ToolNames.analyzeImage],
            usePlanningPhase: false,
            dependencies: RoleDependencies(requiredArtifacts: [], producesArtifacts: []),
            llmOverride: LLMOverride(
                baseURLString: "http://127.0.0.1:1234", modelName: "text-only", provider: .lmStudio)
        )
        let team = Team(
            name: "T", roles: [globalRole, textOverrideRole], artifacts: [],
            settings: TeamSettings(), graphLayout: TeamGraphLayout()
        )

        let globalSchemas = service.toolSchemas(
            forDefinition: globalRole, team: team, humanPresent: true)
        XCTAssertTrue(globalSchemas.contains { $0.name == ToolNames.analyzeImage })

        let overrideSchemas = service.toolSchemas(
            forDefinition: textOverrideRole, team: team, humanPresent: true)
        XCTAssertFalse(overrideSchemas.contains { $0.name == ToolNames.analyzeImage })
    }

    func testOrchestrator_mirrorsVisionProbeToConfiguration_andExposesResolveAndCachedAvailability() async {
        let client = ServedModelStubClient()
        client.visionAnswer = true
        let service = LLMExecutionService(repository: NTMSRepository(), clientFactory: { client })
        config.llmProvider = .lmStudio
        config.llmBaseURLString = "http://127.0.0.1:1234"
        config.llmModelName = "qwen-vl"
        config.visionEnabled = false

        let store = TestOrchestrator.make(llmExecutionService: service, configuration: config)
        XCTAssertFalse(store.configuration.isVisionAvailable)
        XCTAssertFalse(store.cachedVisionAvailable(for: nil))

        let resolved = await store.resolveVisionAvailability(for: store.globalLLMConfig)
        XCTAssertTrue(resolved)
        XCTAssertTrue(store.configuration.isVisionAvailable, "onModelVisionObserved must update StoreConfiguration")
        XCTAssertTrue(store.cachedVisionAvailable(for: nil))
        XCTAssertEqual(client.visionProbes, 1)
    }

    func testAdoptServedModel_syncsRestartVisionFlipIntoOrchestratorExecutionServiceAndCachedAvailability() async throws {
        let base = "http://127.0.0.1:8000"
        let client = ServedModelStubClient()
        let service = LLMExecutionService(repository: NTMSRepository(), clientFactory: { client })
        config.llmProvider = .splash
        config.llmBaseURLString = base
        config.llmModelName = "org/vlm:Q4"
        config.visionEnabled = false

        let store = TestOrchestrator.make(llmExecutionService: service, configuration: config)
        let role = TeamRoleDefinition(
            id: UUID().uuidString, name: "Worker", prompt: "p",
            toolIDs: [ToolNames.readFile, ToolNames.analyzeImage],
            usePlanningPhase: false, dependencies: RoleDependencies())

        let visionServed = try XCTUnwrap(
            ServedModel(names: ["org/vlm:Q4"], contextLength: 65_536, vision: true))
        store.configuration.adoptServedModel(visionServed, baseURL: base, provider: .splash)
        XCTAssertTrue(store.configuration.isVisionAvailable)
        XCTAssertTrue(store.cachedVisionAvailable(for: nil))
        XCTAssertEqual(service.mainModelVisionCache["\(base)|org/vlm:Q4"], true)
        XCTAssertTrue(service.toolSchemas(forDefinition: role, humanPresent: true)
            .contains { $0.name == ToolNames.analyzeImage })

        // Simulate Settings-card refresh after Splash restarts under the SAME name with vision: false.
        let textRestart = try XCTUnwrap(
            ServedModel(names: ["org/vlm:Q4"], contextLength: 65_536, vision: false))
        store.configuration.adoptServedModel(textRestart, baseURL: base, provider: .splash)
        XCTAssertFalse(store.configuration.isVisionAvailable)
        XCTAssertFalse(store.cachedVisionAvailable(for: nil), "stale true must not outlive fresh false")
        XCTAssertEqual(service.mainModelVisionCache["\(base)|org/vlm:Q4"], false)
        XCTAssertFalse(service.toolSchemas(forDefinition: role, humanPresent: true)
            .contains { $0.name == ToolNames.analyzeImage })

        // Direct execution-service update to false must also beat a stale true in configuration.
        store.configuration.noteServedModelVision(visionServed, baseURL: base, provider: .splash)
        service.noteServedModel(textRestart, baseURLString: base)
        XCTAssertFalse(store.cachedVisionAvailable(for: nil),
                       "explicit false in execution cache must not be masked by || with configuration")

        // Standalone orchestrator `resolveServedModel` (without AppDependencyWiring.wire) updates config.
        client.served = visionServed
        _ = try await store.resolveServedModel(for: store.globalLLMConfig)
        XCTAssertTrue(store.configuration.isVisionAvailable)
        XCTAssertTrue(store.cachedVisionAvailable(for: nil))
    }

    func testNoteModelVisionSupport_replacesPriorSplashServerEntry_andSameModelCasingEntry() {
        let splashBase = "http://127.0.0.1:8000"
        config.llmProvider = .splash
        config.llmBaseURLString = splashBase
        config.llmModelName = ""
        config.visionEnabled = false

        config.noteModelVisionSupport(
            true,
            for: LLMConfig(provider: .splash, baseURLString: splashBase, modelName: "org/old-vlm:Q4"))
        config.noteModelVisionSupport(
            false,
            for: LLMConfig(provider: .splash, baseURLString: splashBase, modelName: "org/new-text:Q4"))
        let splashEntries = config.observedModelVisionSupport.filter {
            $0.key.provider == .splash && $0.key.normalizedBase == splashBase
        }
        XCTAssertEqual(splashEntries.count, 1, "single-model Splash server must not retain conflicting entries")
        XCTAssertFalse(config.isVisionAvailable)

        let lmsBase = "http://127.0.0.1:1234"
        config.llmProvider = .lmStudio
        config.llmBaseURLString = lmsBase
        config.llmModelName = "QWEN-VL"
        config.noteModelVisionSupport(
            true,
            for: LLMConfig(provider: .lmStudio, baseURLString: lmsBase, modelName: "Qwen-VL"))
        config.noteModelVisionSupport(
            false,
            for: LLMConfig(provider: .lmStudio, baseURLString: lmsBase, modelName: "qwen-vl"))
        let lmsEntries = config.observedModelVisionSupport.filter {
            $0.key.provider == .lmStudio && $0.key.normalizedBase == lmsBase
        }
        XCTAssertEqual(lmsEntries.count, 1, "casing-equivalent entries must replace rather than conflict")
        XCTAssertFalse(config.isVisionAvailable)
    }

    func testStaleSplashRoleOverride_readsCurrentServedVisionInConfigurationAndToolSchemas() throws {
        let base = "http://127.0.0.1:8000"
        config.llmProvider = .splash
        config.llmBaseURLString = base
        config.llmModelName = "org/new-vlm:Q4"
        config.visionEnabled = false

        let staleOverride = LLMOverride(modelName: "org/old-vlm:Q4")
        let visionServed = try XCTUnwrap(
            ServedModel(names: ["org/new-vlm:Q4"], contextLength: 65_536, vision: true))
        config.adoptServedModel(visionServed, baseURL: base, provider: .splash)
        XCTAssertTrue(config.isVisionAvailable(for: staleOverride),
                      "stale Splash role override auto-resolves to current served model")

        let service = LLMExecutionService(repository: NTMSRepository())
        let delegate = MockLLMExecutionDelegate()
        delegate.visionLLMConfig = nil
        delegate.globalLLMConfig = LLMConfig(
            provider: .splash, baseURLString: base, modelName: "org/new-vlm:Q4")
        service.attach(delegate: delegate)
        service.noteServedModel(visionServed, baseURLString: base)

        let staleConfig = LLMConfig(
            provider: .splash, baseURLString: base, modelName: "org/old-vlm:Q4",
            allowsServedModelFallback: true)
        let strictConfig = LLMConfig(
            provider: .splash, baseURLString: base, modelName: "org/old-vlm:Q4",
            allowsServedModelFallback: false)
        XCTAssertEqual(service.cachedMainModelSeesImages(config: staleConfig), true)
        XCTAssertNil(service.cachedMainModelSeesImages(config: strictConfig))

        let staleRole = TeamRoleDefinition(
            id: UUID().uuidString, name: "Stale Role", prompt: "p",
            toolIDs: [ToolNames.readFile, ToolNames.analyzeImage],
            usePlanningPhase: false, dependencies: RoleDependencies(),
            llmOverride: staleOverride)
        XCTAssertTrue(service.toolSchemas(forDefinition: staleRole, humanPresent: true)
            .contains { $0.name == ToolNames.analyzeImage })

        let textServed = try XCTUnwrap(
            ServedModel(names: ["org/new-text:Q4"], contextLength: 65_536, vision: false))
        config.adoptServedModel(textServed, baseURL: base, provider: .splash)
        service.noteServedModel(textServed, baseURLString: base)
        XCTAssertFalse(config.isVisionAvailable(for: staleOverride))
        XCTAssertEqual(service.cachedMainModelSeesImages(config: staleConfig), false)
        XCTAssertFalse(service.toolSchemas(forDefinition: staleRole, humanPresent: true)
            .contains { $0.name == ToolNames.analyzeImage })
    }

    func testCachedMainModelSeesImages_lmStudioMatchesCaseAndWhitespace() {
        let base = "http://127.0.0.1:1234"
        let service = LLMExecutionService(repository: NTMSRepository())
        let delegate = MockLLMExecutionDelegate()
        delegate.visionLLMConfig = nil
        delegate.globalLLMConfig = LLMConfig(
            provider: .lmStudio, baseURLString: base, modelName: "text-only")
        service.attach(delegate: delegate)
        service.mainModelVisionCache["\(base)|Qwen-VL"] = true

        XCTAssertEqual(
            service.cachedMainModelSeesImages(
                config: LLMConfig(provider: .lmStudio, baseURLString: base, modelName: "qwen-vl")),
            true)
        XCTAssertEqual(
            service.cachedMainModelSeesImages(
                config: LLMConfig(provider: .lmStudio, baseURLString: base + "/", modelName: " Qwen-VL ")),
            true)
        XCTAssertNil(
            service.cachedMainModelSeesImages(
                config: LLMConfig(provider: .lmStudio, baseURLString: base, modelName: "")))
        XCTAssertNil(
            service.cachedMainModelSeesImages(
                config: LLMConfig(provider: .lmStudio, baseURLString: base, modelName: "other")))

        let role = TeamRoleDefinition(
            id: UUID().uuidString, name: "Case Role", prompt: "p",
            toolIDs: [ToolNames.readFile, ToolNames.analyzeImage],
            usePlanningPhase: false, dependencies: RoleDependencies(),
            llmOverride: LLMOverride(modelName: "qwen-vl"))
        XCTAssertTrue(service.toolSchemas(forDefinition: role, humanPresent: true)
            .contains { $0.name == ToolNames.analyzeImage })
    }
}

// MARK: - Test Helpers

private final class InMemoryStorage: ConfigurationStorage {
    private var store: [String: Any] = [:]

    func string(forKey key: String) -> String? { store[key] as? String }
    func bool(forKey key: String) -> Bool { store[key] as? Bool ?? false }
    func data(forKey key: String) -> Data? { store[key] as? Data }
    func object(forKey key: String) -> Any? { store[key] }
    func set(_ value: Any?, forKey key: String) { store[key] = value }
    func removeObject(forKey key: String) { store.removeValue(forKey: key) }
}
