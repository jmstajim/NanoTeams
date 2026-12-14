import XCTest

@testable import NanoTeams

/// `ServedModel` — what a server that chooses its own model says it serves — and the two ways
/// it is read: off the provider client's listing (`SplashClient.ModelsResponse.servedModel`) and
/// off a reachability probe's body (`LLMProvider.servedModel(fromProbeBody:)`). The Splash body
/// is Splash 1.7.4's `GET /v1/models`, recorded from the live server 2026-11-30 (identical to
/// the one `SplashClientSurfaceTests` recorded the day before).
final class ServedModelTests: XCTestCase {

    private static let recordedSplashModels = #"{"object":"list","data":[{"id":"unsloth/Qwen3.6-35B-A3B-GGUF:UD-Q4_K_M","object":"model","created":0,"owned_by":"splash","max_model_len":131072,"context_length":131072,"vision":true,"input_modalities":["text","image","pdf"],"limits":{"request_bytes":134217728,"images":64,"image_bytes":33554432,"image_aspect":200,"pdf_bytes":67108864,"pdf_pages":64},"reasoning":{"thinks":true,"efforts":[],"default":null}}],"models":[{"name":"unsloth/Qwen3.6-35B-A3B-GGUF:UD-Q4_K_M","description":"Splash resident model","release_date":""}]}"#
    private static let recordedName = "unsloth/Qwen3.6-35B-A3B-GGUF:UD-Q4_K_M"

    /// Splash's alias shape (`--served-model-name`): the alias is listed FIRST and carries `root`.
    private static let aliasedListing = #"{"object":"list","data":[{"id":"local","owned_by":"splash","root":"org/model:Q4","context_length":65536},{"id":"org/model:Q4","owned_by":"splash","context_length":65536}]}"#

    private func served(_ names: [String], context: Int? = nil) throws -> ServedModel {
        try XCTUnwrap(ServedModel(names: names, contextLength: context))
    }

    // MARK: - The value

    func testInit_dropsBlankNames_andIsNilWhenNothingIsLeft() throws {
        XCTAssertNil(ServedModel(names: [], contextLength: 1))
        XCTAssertNil(ServedModel(names: ["", "  "], contextLength: 1))
        XCTAssertEqual(try served([" a ", "", "b"]).names, ["a", "b"])
    }

    /// A non-positive window is "not stated", never a window of zero tokens.
    func testInit_nonPositiveContext_isNotStated() throws {
        XCTAssertNil(try served(["a"], context: 0).contextLength)
        XCTAssertNil(try served(["a"], context: -5).contextLength)
        XCTAssertEqual(try served(["a"], context: 8192).contextLength, 8192)
    }

    /// Exactly as the request will send it: the wire carries the configured name untrimmed, and
    /// Splash 1.7.4 answers `' local '` with `404 model_not_found` (measured 2026-11-30).
    /// RED: trim before comparing → the check passes a name the server then refuses, and no row
    /// offers the fix.
    func testAnswers_theOwnName_andAnAlias_exactlyAsSent() throws {
        let model = try served(["org/model:Q4", "local"])
        XCTAssertTrue(model.answers(to: "org/model:Q4"))
        XCTAssertTrue(model.answers(to: "local"))
        XCTAssertFalse(model.answers(to: "  local\n"), "the request sends the whitespace too")
        XCTAssertFalse(model.answers(to: "LOCAL"), "the server matches names exactly")
        XCTAssertFalse(model.answers(to: "org/model"))
    }

    /// The server would accept a blank name as "the served model"; this never does.
    func testAnswers_aBlankName_isAnsweredByNone() throws {
        let model = try served(["m"])
        XCTAssertFalse(model.answers(to: ""))
        XCTAssertFalse(model.answers(to: "   "))
    }

    /// RED: suggest the last name → an alias is offered over the model's own name.
    func testSuggestedName_isTheFirstName() throws {
        XCTAssertEqual(try served(["own-a", "own-b", "alias"]).suggestedName, "own-a")
    }

    func testMismatch_isNilForAServedName_andNamesEverythingServedOtherwise() throws {
        let model = try served(["org/model:Q4", "local"])
        let config = LLMConfig(provider: .splash, baseURLString: "http://h:8000", modelName: "org/old:Q4")
        XCTAssertNil(model.mismatch(for: LLMConfig(provider: .splash, baseURLString: "http://h:8000", modelName: "local")))
        XCTAssertEqual(model.mismatch(for: config), ModelNotServed(
            provider: .splash, baseURLString: "http://h:8000", requested: "org/old:Q4",
            served: ["org/model:Q4", "local"]))
    }

    // MARK: - Off Splash's listing

    func testRecordedSplashListing_isOneModel_underItsName_withItsWindow() throws {
        let model = try XCTUnwrap(LLMProvider.splash.servedModel(fromProbeBody: Data(Self.recordedSplashModels.utf8)))
        XCTAssertEqual(model.names, [Self.recordedName])
        XCTAssertEqual(model.contextLength, 131_072)
    }

    /// The listing order puts the alias first; the model's own name still leads, so the name
    /// offered to a person is the model's, not the alias the server was started with.
    /// RED: take `data` in listing order → `names == ["local", "org/model:Q4"]`.
    func testAliasedListing_putsTheOwnNameFirst() throws {
        let listing = try JSONCoderFactory.makeWireDecoder()
            .decode(SplashClient.ModelsResponse.self, from: Data(Self.aliasedListing.utf8))
        let model = try XCTUnwrap(listing.servedModel)
        XCTAssertEqual(model.names, ["org/model:Q4", "local"])
        XCTAssertEqual(model.suggestedName, "org/model:Q4")
        XCTAssertEqual(model.contextLength, 65_536)
    }

    /// The tie rule, when several own names are listed: the first in the server's order.
    func testSeveralOwnNames_keepTheServersOrder() throws {
        let body = #"{"data":[{"id":"b","owned_by":"splash"},{"id":"alias","owned_by":"splash","root":"b"},{"id":"a","owned_by":"splash","context_length":4096}]}"#
        let listing = try JSONCoderFactory.makeWireDecoder()
            .decode(SplashClient.ModelsResponse.self, from: Data(body.utf8))
        let model = try XCTUnwrap(listing.servedModel)
        XCTAssertEqual(model.names, ["b", "a", "alias"])
        XCTAssertEqual(model.suggestedName, "b")
        XCTAssertEqual(model.contextLength, 4096, "one model, so another entry's window stands in when the first states none")
    }

    /// A listing of aliases only still names a model, and takes its window from an alias.
    func testAliasOnlyListing_isStillTheModel() throws {
        let body = #"{"data":[{"id":"local","owned_by":"splash","root":"org/m","context_length":2048}]}"#
        let listing = try JSONCoderFactory.makeWireDecoder()
            .decode(SplashClient.ModelsResponse.self, from: Data(body.utf8))
        let model = try XCTUnwrap(listing.servedModel)
        XCTAssertEqual(model.names, ["local"])
        XCTAssertEqual(model.contextLength, 2048)
    }

    // MARK: - Off a probe body, per provider

    /// LM Studio and Ollama name the model in the request: their listings are catalogues, and
    /// there is no served model to read — whatever the body. RED: decode Splash's shape for every
    /// provider → an LM Studio slot pointed at a Splash server is shown a "serves" row.
    func testProbeBody_onAProviderThatNamesTheModel_saysNothing() {
        let body = Data(Self.recordedSplashModels.utf8)
        XCTAssertNil(LLMProvider.lmStudio.servedModel(fromProbeBody: body))
        XCTAssertNil(LLMProvider.ollama.servedModel(fromProbeBody: body))
    }

    /// Another server's 2xx on Splash's path, a page, or nothing: never a served model.
    func testProbeBody_notSplashsOwn_saysNothing() {
        let bodies = [
            #"{"object":"list","data":[{"id":"qwen3.5-9b","object":"model","owned_by":"organization_owner"}]}"#,
            #"{"data":[]}"#,
            "<!doctype html><html><title>Splash</title></html>",
            "",
        ]
        for body in bodies {
            XCTAssertNil(LLMProvider.splash.servedModel(fromProbeBody: Data(body.utf8)), body)
        }
    }

    // MARK: - Resolving a configured name

    func testResolvedModelName_keepsOwnNameAndExactAlias_andReplacesBlankPaddedOrStale() throws {
        let model = try served(["org/model:Q4", "local"])
        XCTAssertEqual(model.resolvedModelName(for: "org/model:Q4"), "org/model:Q4")
        XCTAssertEqual(model.resolvedModelName(for: "local"), "local")
        XCTAssertEqual(model.resolvedModelName(for: ""), "org/model:Q4")
        XCTAssertEqual(model.resolvedModelName(for: "   "), "org/model:Q4")
        XCTAssertEqual(model.resolvedModelName(for: " local "), "org/model:Q4")
        XCTAssertEqual(model.resolvedModelName(for: "org/old:Q4"), "org/model:Q4")
    }

    func testClientResolvingServedModel_coversServedAliasForeignUnknownAndNonServerChosen() async throws {
        let client = ResolvingStubClient()
        let base = "http://127.0.0.1:8000"

        // Non-server-chosen provider is untouched with zero probes.
        let lms = LLMConfig(provider: .lmStudio, baseURLString: base, modelName: "qwen")
        client.reading = .served(try served(["other"]))
        let lmsResult = try await client.resolvingServedModel(for: lms)
        XCTAssertEqual(lmsResult.modelName, "qwen")
        XCTAssertEqual(client.probes, 0)

        // Splash + .served: replaces stale/blank, keeps exact alias.
        client.reading = .served(try served(["org/new:Q4", "local"]))
        let stale = try await client.resolvingServedModel(
            for: LLMConfig(provider: .splash, baseURLString: base, modelName: "org/old:Q4"))
        XCTAssertEqual(stale.modelName, "org/new:Q4")
        let blank = try await client.resolvingServedModel(
            for: LLMConfig(provider: .splash, baseURLString: base, modelName: ""))
        XCTAssertEqual(blank.modelName, "org/new:Q4")
        let alias = try await client.resolvingServedModel(
            for: LLMConfig(provider: .splash, baseURLString: base, modelName: "local"))
        XCTAssertEqual(alias.modelName, "local")

        // Splash + .unknown: leaves config unchanged.
        client.reading = .unknown
        let unknown = try await client.resolvingServedModel(
            for: LLMConfig(provider: .splash, baseURLString: base, modelName: "org/old:Q4"))
        XCTAssertEqual(unknown.modelName, "org/old:Q4")

        // Splash + .foreignServer: throws notThisServerMessage.
        client.reading = .foreignServer
        do {
            _ = try await client.resolvingServedModel(
                for: LLMConfig(provider: .splash, baseURLString: base, modelName: "org/old:Q4"))
            XCTFail("expected foreign server error")
        } catch {
            XCTAssertEqual(
                error as? LLMClientError,
                .providerError(LLMProvider.splash.notThisServerMessage(baseURL: base)))
        }
    }

    /// One-shot services (e.g. VisionAnalysisService, JudgeCall) auto-resolve Splash's served model.
    func testOneShotServices_autoSelectSplashServedModel() async throws {
        let client = ResolvingStubClient()
        client.reading = .served(try served(["org/new:Q4"]))
        let stale = LLMConfig(provider: .splash, baseURLString: "http://127.0.0.1:8000", modelName: "org/old:Q4")

        let visionReply = try await VisionAnalysisService.analyze(
            prompt: "Describe", imageBase64: "AA==", mimeType: "image/png",
            config: stale, client: client)
        XCTAssertEqual(visionReply, "ok")
        XCTAssertEqual(client.lastStreamedModel, "org/new:Q4")

        let judgeOutcome = await JudgeCall.run(
            opening: [ChatMessage(role: .user, content: "allow?")],
            config: stale, override: nil, client: client, logger: nil)
        if case .parsed = judgeOutcome {} else { XCTFail("expected parsed verdict, got \(judgeOutcome)") }
        XCTAssertEqual(client.lastStreamedModel, "org/new:Q4")

        client.reading = .foreignServer
        let foreignOutcome = await JudgeCall.run(
            opening: [ChatMessage(role: .user, content: "allow?")],
            config: stale, override: nil, client: client, logger: nil)
        if case .callFailed = foreignOutcome {} else { XCTFail("expected callFailed, got \(foreignOutcome)") }

        // Remaining one-shot services sharing `LLMClient.resolvingServedModel(for:)`.
        client.reading = .served(try served(["org/new:Q4"]))
        _ = await BashExplainService.explain(
            command: "ls", workingDirectory: nil, policy: BashPolicy(), config: stale, client: client)
        XCTAssertEqual(client.lastStreamedModel, "org/new:Q4")

        _ = await ContextCompactionSummaryService.summarize(
            wire: [ChatMessage(role: .user, content: "hi")],
            client: client, config: stale, tools: [], logger: nil, stepID: nil, roleName: nil,
            onDelta: { _ in })
        XCTAssertEqual(client.lastStreamedModel, "org/new:Q4")

        _ = try await MeetingStreamingService.streamParticipantResponse(
            messages: [ChatMessage(role: .user, content: "discuss")],
            client: client, config: stale, tools: [])
        XCTAssertEqual(client.lastStreamedModel, "org/new:Q4")

        for try await _ in PromptImprovementService.improveStream(prompt: "fix bug", config: stale, client: client) {}
        XCTAssertEqual(client.lastStreamedModel, "org/new:Q4")

        let teamOutcome = await TeamGenerationService.generateWithDiagnostics(
            taskDescription: "Build app", config: stale, client: client)
        _ = teamOutcome
        XCTAssertEqual(client.lastStreamedModel, "org/new:Q4")

        let workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("splash-wfc-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }
        _ = try await WorkFolderContextService(client: client).generate(workFolderRoot: workDir, config: stale)
        XCTAssertEqual(client.lastStreamedModel, "org/new:Q4")
    }
}

private final class ResolvingStubClient: LLMClient, @unchecked Sendable {
    private let lock = NSLock()
    private var _reading: ServedModelReading = .unknown
    private var _probes = 0
    private var _lastStreamedModel: String?

    var reading: ServedModelReading {
        get { lock.withLock { _reading } }
        set { lock.withLock { _reading = newValue } }
    }
    var probes: Int { lock.withLock { _probes } }
    var lastStreamedModel: String? { lock.withLock { _lastStreamedModel } }

    func servedModel(config _: LLMConfig) async -> ServedModelReading {
        lock.withLock {
            _probes += 1
            return _reading
        }
    }

    func fetchModels(config _: LLMConfig, visionOnly _: Bool) async throws -> [LLMModelInfo] { [] }

    func streamChat(
        config: LLMConfig, messages _: [ChatMessage], tools _: [ToolSchema],
        logger _: NetworkLogger?, stepID _: String?, roleName _: String?
    ) -> AsyncThrowingStream<StreamEvent, Error> {
        lock.withLock { _lastStreamedModel = config.modelName }
        return AsyncThrowingStream { continuation in
            continuation.yield(StreamEvent(contentDelta: "ok"))
            continuation.finish()
        }
    }
}

// MARK: - StoreConfiguration & RoleEditorState auto-selection

@MainActor
final class ServedModelAutoSelectionTests: XCTestCase {

    private let splashURL = "http://127.0.0.1:8000"
    private let otherSplashURL = "http://127.0.0.1:8001"
    private var served: ServedModel { ServedModel(names: ["org/new:Q4", "local"], contextLength: 131_072)! }
    private var visionServed: ServedModel {
        ServedModel(names: ["org/new:Q4", "local"], contextLength: 131_072, vision: true)!
    }

    private func makeConfig(_ values: [String: Any] = [:]) -> StoreConfiguration {
        StoreConfiguration(storage: PreviewConfigurationStorage(values))
    }

    func testAdoptServedModel_updatesGlobalSlot_keepsAlias_andIgnoresOtherProvidersOrBlankURL() {
        let config = makeConfig()
        config.llmProvider = .splash
        config.llmBaseURLString = splashURL
        config.llmModelName = ""

        // Non-server-chosen provider and blank URL are no-ops.
        config.adoptServedModel(served, baseURL: splashURL, provider: .lmStudio)
        config.adoptServedModel(served, baseURL: "   ", provider: .splash)
        XCTAssertEqual(config.llmModelName, "")

        // Different server URL is a no-op.
        config.adoptServedModel(served, baseURL: otherSplashURL, provider: .splash)
        XCTAssertEqual(config.llmModelName, "")

        // Trailing slash / case normalizes to the same server.
        config.adoptServedModel(served, baseURL: "HTTP://127.0.0.1:8000/", provider: .splash)
        XCTAssertEqual(config.llmModelName, "org/new:Q4")

        // Exact alias is preserved; whitespace-padded alias is replaced.
        config.llmModelName = "local"
        config.adoptServedModel(served, baseURL: splashURL, provider: .splash)
        XCTAssertEqual(config.llmModelName, "local")

        config.llmModelName = " local "
        config.adoptServedModel(served, baseURL: splashURL, provider: .splash)
        XCTAssertEqual(config.llmModelName, "org/new:Q4")
    }

    func testAdoptServedModel_visionSlot_preservesInheritance_andUpdatesExplicitOrSeparateServer() {
        let config = makeConfig()
        config.llmProvider = .splash
        config.llmBaseURLString = splashURL
        config.llmModelName = "org/old:Q4"

        // Vision disabled: untouched.
        config.visionEnabled = false
        config.visionModelName = "org/old-vlm:Q4"
        config.adoptServedModel(served, baseURL: splashURL, provider: .splash)
        XCTAssertEqual(config.visionModelName, "org/old-vlm:Q4")
        XCTAssertEqual(config.llmModelName, "org/new:Q4")

        // Vision enabled, text-only or unknown-vision Splash model: NEVER writes to visionModelName.
        config.visionEnabled = true
        config.visionModelName = "org/old-vlm:Q4"
        let textOnly = ServedModel(names: ["org/text:Q4"], contextLength: 131_072, vision: false)!
        config.adoptServedModel(textOnly, baseURL: splashURL, provider: .splash)
        XCTAssertEqual(config.visionModelName, "org/old-vlm:Q4", "vision == false must not overwrite visionModelName")
        config.adoptServedModel(served, baseURL: splashURL, provider: .splash)
        XCTAssertEqual(config.visionModelName, "org/old-vlm:Q4", "vision == nil must not overwrite visionModelName")

        config.llmProvider = .lmStudio
        config.llmModelName = "openai/gpt-oss-20b"
        config.visionProvider = .splash
        config.visionBaseURLString = otherSplashURL
        config.visionModelName = ""
        config.adoptServedModel(textOnly, baseURL: otherSplashURL, provider: .splash)
        XCTAssertEqual(config.visionModelName, "", "vision == false must not fill blank visionModelName")

        // Vision enabled, pure inheritance: stays empty and inherits global.
        config.llmProvider = .splash
        config.llmBaseURLString = splashURL
        config.visionModelName = ""
        config.visionBaseURLString = ""
        config.visionProvider = nil
        config.llmModelName = "org/old:Q4"
        config.adoptServedModel(visionServed, baseURL: splashURL, provider: .splash)
        XCTAssertEqual(config.llmModelName, "org/new:Q4")
        XCTAssertEqual(config.visionModelName, "")

        // Vision enabled with vision == true: explicit stale name updated; valid alias preserved.
        config.visionModelName = "org/old-vlm:Q4"
        config.adoptServedModel(visionServed, baseURL: splashURL, provider: .splash)
        XCTAssertEqual(config.visionModelName, "org/new:Q4")

        config.visionModelName = "local"
        config.adoptServedModel(visionServed, baseURL: splashURL, provider: .splash)
        XCTAssertEqual(config.visionModelName, "local")

        // Vision enabled on a separate Splash server with empty model (global is LM Studio): fills model.
        config.llmProvider = .lmStudio
        config.llmModelName = "openai/gpt-oss-20b"
        config.visionProvider = .splash
        config.visionBaseURLString = otherSplashURL
        config.visionModelName = ""
        config.adoptServedModel(visionServed, baseURL: otherSplashURL, provider: .splash)
        XCTAssertEqual(config.visionModelName, "org/new:Q4")
        XCTAssertEqual(config.llmModelName, "openai/gpt-oss-20b")

        // Vision on a separate Splash server whose model happens to match global's name: still
        // pins its own model so a later global switch never makes Vision show the wrong server's model.
        config.llmProvider = .splash
        config.llmBaseURLString = splashURL
        config.llmModelName = "org/new:Q4"
        config.visionProvider = .splash
        config.visionBaseURLString = otherSplashURL
        config.visionModelName = ""
        config.adoptServedModel(visionServed, baseURL: otherSplashURL, provider: .splash)
        XCTAssertEqual(config.visionModelName, "org/new:Q4")
    }

    func testAdoptServedModel_overrideSlots_andBenchmarkTarget() {
        let config = makeConfig()
        config.llmProvider = .splash
        config.llmBaseURLString = splashURL
        config.llmModelName = "org/old:Q4"

        // Nil override stays nil (inheritance preserved).
        config.bashJudgeLLMOverride = nil
        // Explicit stale model is replaced; provider & URL preserved.
        config.teamGenLLMOverride = LLMOverride(
            baseURLString: otherSplashURL, modelName: "org/stale:Q4", provider: .splash)
        // Explicit valid alias stays intact.
        config.mcpJudgeLLMOverride = LLMOverride(modelName: "local")
        // Endpoint-only override pointing to a different Splash server with non-matching global fills model.
        config.computerUseJudgeLLMOverride = LLMOverride(baseURLString: otherSplashURL, provider: .splash)
        // Benchmark target on same Splash server updates.
        config.benchmarkTarget = BenchmarkTarget(provider: .splash, baseURLString: splashURL, modelName: "")

        let otherServed = ServedModel(names: ["org/other:Q4"], contextLength: nil)!
        config.adoptServedModel(served, baseURL: splashURL, provider: .splash)
        config.adoptServedModel(otherServed, baseURL: otherSplashURL, provider: .splash)

        XCTAssertNil(config.bashJudgeLLMOverride)
        XCTAssertEqual(
            config.teamGenLLMOverride,
            LLMOverride(baseURLString: otherSplashURL, modelName: "org/other:Q4", provider: .splash))
        XCTAssertEqual(config.mcpJudgeLLMOverride, LLMOverride(modelName: "local"))
        XCTAssertEqual(
            config.computerUseJudgeLLMOverride,
            LLMOverride(baseURLString: otherSplashURL, modelName: "org/other:Q4", provider: .splash))
        XCTAssertEqual(config.benchmarkTarget?.modelName, "org/new:Q4")

        // Whitespace-only explicit modelName (preserved verbatim by `buildEffectiveConfig`) is replaced
        // even when the global slot already matches `served`.
        config.teamGenLLMOverride = LLMOverride(modelName: "   ")
        // Endpoint-only override on a DIFFERENT Splash server currently serving the same model name
        // as global fills its own model so later global restarts don't skew its label.
        config.computerUseJudgeLLMOverride = LLMOverride(baseURLString: otherSplashURL, provider: .splash)
        // Endpoint-only override on the SAME Splash server as global stays nil (inherits global).
        config.bashJudgeLLMOverride = LLMOverride(baseURLString: splashURL, provider: .splash)
        config.adoptServedModel(served, baseURL: splashURL, provider: .splash)
        config.adoptServedModel(served, baseURL: otherSplashURL, provider: .splash)
        XCTAssertEqual(config.teamGenLLMOverride?.modelName, "org/new:Q4")
        XCTAssertEqual(config.computerUseJudgeLLMOverride?.modelName, "org/new:Q4")
        XCTAssertNil(config.bashJudgeLLMOverride?.modelName)
    }

    func testAdoptServedModel_neverOverwritesKeptNewerBuildSettings() throws {
        let keptTargetBytes = Data(#"{"provider":"mlx-server","baseURLString":"http://127.0.0.1:8000","modelName":"mb"}"#.utf8)
        let config = makeConfig([
            StoreConfiguration.Keys.llmProvider: "mlx-server",
            StoreConfiguration.Keys.llmBaseURL: splashURL,
            StoreConfiguration.Keys.llmModel: "m",
            StoreConfiguration.Keys.visionEnabled: true,
            StoreConfiguration.Keys.visionProvider: "mlx-server",
            StoreConfiguration.Keys.visionBaseURL: splashURL,
            StoreConfiguration.Keys.visionModelName: "mv",
            StoreConfiguration.Keys.benchmarkTarget: keptTargetBytes,
        ])
        let keptOverride = try JSONDecoder().decode(
            LLMOverride.self,
            from: Data(#"{"provider":"mlx-server","baseURLString":"http://127.0.0.1:8000","modelName":"mo"}"#.utf8))
        config.teamGenLLMOverride = keptOverride
        config.seedBenchmarkTargetIfNeeded()

        config.adoptServedModel(served, baseURL: splashURL, provider: .splash)

        XCTAssertNotNil(config.unreadableGlobalSlot)
        XCTAssertNotNil(config.unreadableVisionSlot)
        XCTAssertEqual(config.teamGenLLMOverride?.unreadable?.provider, "mlx-server")
        XCTAssertEqual(config.unreadableStoredBenchmarkTarget, keptTargetBytes)

        // Newer-build benchmark JSON without a string `provider` (`unreadableBenchmarkTarget == nil`,
        // `unreadableStoredBenchmarkTarget != nil`) must also stay intact on disk after in-memory seeding.
        let opaqueTargetBytes = Data(#"{"engine":"mlx-next","baseURLString":"http://127.0.0.1:8000"}"#.utf8)
        let storage = PreviewConfigurationStorage([
            StoreConfiguration.Keys.llmProvider: LLMProvider.splash.rawValue,
            StoreConfiguration.Keys.llmBaseURL: splashURL,
            StoreConfiguration.Keys.llmModel: "",
            StoreConfiguration.Keys.benchmarkTarget: opaqueTargetBytes,
        ])
        let opaqueConfig = StoreConfiguration(storage: storage)
        XCTAssertNil(opaqueConfig.unreadableBenchmarkTarget)
        XCTAssertEqual(opaqueConfig.unreadableStoredBenchmarkTarget, opaqueTargetBytes)
        opaqueConfig.seedBenchmarkTargetIfNeeded()
        opaqueConfig.adoptServedModel(served, baseURL: splashURL, provider: .splash)
        XCTAssertEqual(opaqueConfig.unreadableStoredBenchmarkTarget, opaqueTargetBytes)
        XCTAssertEqual(storage.data(forKey: StoreConfiguration.Keys.benchmarkTarget), opaqueTargetBytes)
        XCTAssertEqual(opaqueConfig.llmModelName, "org/new:Q4")
    }

    func testRoleEditorState_adoptServedModel_respectsInheritanceAliasesAndKeptSettings() throws {
        // Pure inheritance: never creates an override.
        var inherited = RoleEditorState()
        inherited.adoptServedModel(
            served, baseURL: splashURL, provider: .splash,
            globalProvider: .splash, globalBaseURL: splashURL, globalModel: "org/old:Q4")
        XCTAssertEqual(inherited.llmModelName, "")

        // Explicit stale model: replaced.
        var explicit = RoleEditorState()
        explicit.llmProviderOverride = .splash
        explicit.llmBaseURL = splashURL
        explicit.llmModelName = "org/old:Q4"
        explicit.adoptServedModel(
            served, baseURL: splashURL, provider: .splash,
            globalProvider: .lmStudio, globalBaseURL: "http://127.0.0.1:1234", globalModel: "qwen")
        XCTAssertEqual(explicit.llmModelName, "org/new:Q4")

        // Valid alias preserved; padded alias replaced.
        explicit.llmModelName = "local"
        explicit.adoptServedModel(
            served, baseURL: splashURL, provider: .splash,
            globalProvider: .lmStudio, globalBaseURL: "http://127.0.0.1:1234", globalModel: "qwen")
        XCTAssertEqual(explicit.llmModelName, "local")

        explicit.llmModelName = " local "
        explicit.adoptServedModel(
            served, baseURL: splashURL, provider: .splash,
            globalProvider: .lmStudio, globalBaseURL: "http://127.0.0.1:1234", globalModel: "qwen")
        XCTAssertEqual(explicit.llmModelName, "org/new:Q4")

        // Endpoint-only override with non-matching global fills model; same server matching global stays empty.
        var endpointOnly = RoleEditorState()
        endpointOnly.llmProviderOverride = .splash
        endpointOnly.llmBaseURL = splashURL
        endpointOnly.adoptServedModel(
            served, baseURL: splashURL, provider: .splash,
            globalProvider: .splash, globalBaseURL: splashURL, globalModel: "org/new:Q4")
        XCTAssertEqual(endpointOnly.llmModelName, "")

        endpointOnly.adoptServedModel(
            served, baseURL: splashURL, provider: .splash,
            globalProvider: .lmStudio, globalBaseURL: "http://127.0.0.1:1234", globalModel: "qwen")
        XCTAssertEqual(endpointOnly.llmModelName, "org/new:Q4")

        // Separate Splash server serving the same model name as global fills its own model.
        var separateServer = RoleEditorState()
        separateServer.llmProviderOverride = .splash
        separateServer.llmBaseURL = otherSplashURL
        separateServer.adoptServedModel(
            served, baseURL: otherSplashURL, provider: .splash,
            globalProvider: .splash, globalBaseURL: splashURL, globalModel: "org/new:Q4")
        XCTAssertEqual(separateServer.llmModelName, "org/new:Q4")

        // Whitespace-only draft modelName (persisted verbatim by `draftLLMOverride`) is replaced.
        var whitespaceDraft = RoleEditorState()
        whitespaceDraft.llmModelName = "   "
        whitespaceDraft.adoptServedModel(
            served, baseURL: splashURL, provider: .splash,
            globalProvider: .splash, globalBaseURL: splashURL, globalModel: "org/new:Q4")
        XCTAssertEqual(whitespaceDraft.llmModelName, "org/new:Q4")

        // Kept newer-build override is untouched.
        var role = TeamRoleDefinition(
            id: "r", name: "Engineer", prompt: "", toolIDs: [],
            usePlanningPhase: false, dependencies: RoleDependencies())
        role.llmOverride = try JSONDecoder().decode(
            LLMOverride.self,
            from: Data(#"{"provider":"mlx-server","baseURLString":"http://127.0.0.1:8000","modelName":"m"}"#.utf8))
        var kept = RoleEditorState.loaded(from: role)
        kept.adoptServedModel(
            served, baseURL: splashURL, provider: .splash,
            globalProvider: .splash, globalBaseURL: splashURL, globalModel: "org/old:Q4")
        XCTAssertEqual(kept.llmModelName, "")
        XCTAssertEqual(kept.draftLLMOverride?.unreadable?.provider, "mlx-server")
    }

    func testCrossProviderAndCrossEndpointSplashInheritance_returnsEmptyModelInsteadOfForeignName() {
        let lmBase = LLMConfig(
            provider: .lmStudio, baseURLString: "http://127.0.0.1:1234",
            modelName: "openai/gpt-oss-20b", allowsServedModelFallback: false)
        let splashBase = LLMConfig(
            provider: .splash, baseURLString: splashURL, modelName: "org/global:Q4")

        // LLMExecutionService.resolveEffectiveConfig
        let crossProviderRole = LLMExecutionService.resolveEffectiveConfig(
            globalConfig: lmBase, roleOverride: LLMOverride(baseURLString: splashURL, provider: .splash))
        XCTAssertEqual(crossProviderRole.config.provider, .splash)
        XCTAssertEqual(crossProviderRole.config.modelName, "")
        XCTAssertFalse(crossProviderRole.config.allowsServedModelFallback)

        let crossURLRole = LLMExecutionService.resolveEffectiveConfig(
            globalConfig: splashBase, roleOverride: LLMOverride(baseURLString: otherSplashURL))
        XCTAssertEqual(crossURLRole.config.modelName, "")

        let sameServerRole = LLMExecutionService.resolveEffectiveConfig(
            globalConfig: splashBase, roleOverride: LLMOverride(baseURLString: splashURL + "/"))
        XCTAssertEqual(sameServerRole.config.modelName, "org/global:Q4")

        let explicitModelRole = LLMExecutionService.resolveEffectiveConfig(
            globalConfig: lmBase,
            roleOverride: LLMOverride(baseURLString: splashURL, modelName: "local", provider: .splash))
        XCTAssertEqual(explicitModelRole.config.modelName, "local")

        // JudgeConfig.applying
        let crossProviderJudge = JudgeConfig.applying(
            LLMOverride(baseURLString: splashURL, provider: .splash), to: lmBase)
        XCTAssertEqual(crossProviderJudge.modelName, "")

        let crossURLJudge = JudgeConfig.applying(
            LLMOverride(baseURLString: otherSplashURL), to: splashBase)
        XCTAssertEqual(crossURLJudge.modelName, "")

        let sameServerJudge = JudgeConfig.applying(
            LLMOverride(baseURLString: splashURL + "/"), to: splashBase)
        XCTAssertEqual(sameServerJudge.modelName, "org/global:Q4")

        // StoreConfiguration.resolvedVisionModel & referencedModelSlots
        let config = makeConfig()
        config.llmProvider = .lmStudio
        config.llmBaseURLString = "http://127.0.0.1:1234"
        config.llmModelName = "openai/gpt-oss-20b"
        config.visionEnabled = true
        config.visionProvider = .splash
        config.visionBaseURLString = splashURL
        config.visionModelName = ""
        XCTAssertEqual(config.resolvedVisionModel(for: ""), "")
        XCTAssertEqual(config.visionLLMConfig?.modelName, "")
        XCTAssertEqual(config.resolvedVisionModel(for: "local"), "local")

        // Same Splash server inherits global model.
        config.llmProvider = .splash
        config.llmBaseURLString = splashURL
        config.llmModelName = "org/global:Q4"
        config.visionProvider = nil
        config.visionBaseURLString = ""
        XCTAssertEqual(config.resolvedVisionModel(for: ""), "org/global:Q4")

        // Different Splash URL does not inherit global Splash model.
        config.visionBaseURLString = otherSplashURL
        XCTAssertEqual(config.resolvedVisionModel(for: ""), "")

        // Cross-provider judge override with blank model does not claim LM Studio's global model,
        // and cross-provider Vision override with empty model does not insert a blank slot.
        config.llmProvider = .lmStudio
        config.llmBaseURLString = "http://127.0.0.1:1234"
        config.llmModelName = "openai/gpt-oss-20b"
        config.visionEnabled = true
        config.visionProvider = .splash
        config.visionBaseURLString = splashURL
        config.visionModelName = ""
        config.teamGenLLMOverride = LLMOverride(baseURLString: splashURL, provider: .splash)
        let slots = config.referencedModelSlots(mcpJudgeIsActive: false)
        XCTAssertFalse(slots.contains { $0.provider == .splash && $0.modelName == "openai/gpt-oss-20b" })
        XCTAssertFalse(slots.contains { $0.provider == .splash && $0.modelName.isEmpty })

        // Same-provider override pointing at a different Splash URL does not claim global model.
        config.llmProvider = .splash
        config.llmBaseURLString = splashURL
        config.llmModelName = "org/global:Q4"
        config.teamGenLLMOverride = LLMOverride(baseURLString: otherSplashURL)
        let crossURLSlots = config.referencedModelSlots(mcpJudgeIsActive: false)
        XCTAssertFalse(crossURLSlots.contains { $0.normalizedBase == otherSplashURL.normalizedBaseURL })
    }

    func testOverrideEmptyModelLabel_showsServedForSeparateSplashEndpoint_andUseGlobalOtherwise() {
        XCTAssertEqual(
            LLMOverrideEditor.emptyModelLabel(
                effectiveProvider: .splash, effectiveURL: splashURL,
                globalProvider: .lmStudio, globalURL: "http://127.0.0.1:1234",
                globalModel: "openai/gpt-oss-20b", availableModels: ["org/new:Q4"]),
            "Served: org/new:Q4")

        XCTAssertEqual(
            LLMOverrideEditor.emptyModelLabel(
                effectiveProvider: .splash, effectiveURL: splashURL,
                globalProvider: .lmStudio, globalURL: "http://127.0.0.1:1234",
                globalModel: "openai/gpt-oss-20b", availableModels: []),
            "Served by Splash")

        XCTAssertEqual(
            LLMOverrideEditor.emptyModelLabel(
                effectiveProvider: .splash, effectiveURL: otherSplashURL,
                globalProvider: .splash, globalURL: splashURL,
                globalModel: "org/a:Q4", availableModels: ["org/b:Q4"]),
            "Served: org/b:Q4")

        XCTAssertEqual(
            LLMOverrideEditor.emptyModelLabel(
                effectiveProvider: .splash, effectiveURL: splashURL + "/",
                globalProvider: .splash, globalURL: splashURL,
                globalModel: "org/a:Q4", availableModels: ["org/a:Q4"]),
            "Use global: org/a:Q4")

        XCTAssertEqual(
            LLMOverrideEditor.emptyModelLabel(
                effectiveProvider: .lmStudio, effectiveURL: "http://127.0.0.1:1235",
                globalProvider: .lmStudio, globalURL: "http://127.0.0.1:1234",
                globalModel: "", availableModels: []),
            "Use global model")
    }

    func testModelPickerOptions_alwaysShowsEmptyInheritanceFirstWhenAllowsClearIsTrue() {
        let withExplicitSelection = LLMModelPickerSection.buildModelOptions(
            modelName: "org/a:Q4",
            availableModels: ["org/a:Q4", "org/b:Q4"],
            emptyLabel: "Use global: org/a:Q4",
            allowsClear: true)
        XCTAssertEqual(withExplicitSelection.map(\.value), ["", "org/a:Q4", "org/b:Q4"])
        XCTAssertEqual(withExplicitSelection.first?.label, "Use global: org/a:Q4")

        let withUnlistedSelection = LLMModelPickerSection.buildModelOptions(
            modelName: "org/custom:Q4",
            availableModels: ["org/a:Q4"],
            emptyLabel: "Use global: org/a:Q4",
            allowsClear: true)
        XCTAssertEqual(withUnlistedSelection.map(\.value), ["", "org/custom:Q4", "org/a:Q4"])
        XCTAssertEqual(withUnlistedSelection.first?.label, "Use global: org/a:Q4")

        let withEmptyInAvailable = LLMModelPickerSection.buildModelOptions(
            modelName: "org/a:Q4",
            availableModels: ["", "org/a:Q4"],
            emptyLabel: "Use global: org/a:Q4",
            allowsClear: true)
        XCTAssertEqual(withEmptyInAvailable.map(\.value), ["", "org/a:Q4"])

        // When `allowsClear == false` (root Splash endpoint), empty placeholder hides once set
        // and still shows while empty so the picker has a matching row.
        let nonClearableSelected = LLMModelPickerSection.buildModelOptions(
            modelName: "org/a:Q4",
            availableModels: ["org/a:Q4"],
            emptyLabel: "Choose a model",
            allowsClear: false)
        XCTAssertEqual(nonClearableSelected.map(\.value), ["org/a:Q4"])

        let nonClearableEmpty = LLMModelPickerSection.buildModelOptions(
            modelName: "",
            availableModels: ["org/a:Q4"],
            emptyLabel: "Choose a model",
            allowsClear: false)
        XCTAssertEqual(nonClearableEmpty.map(\.value), ["", "org/a:Q4"])
        XCTAssertEqual(nonClearableEmpty.first?.label, "Choose a model")
    }

    func testAdoptBenchmarkServedModel_updatesOnlyBenchmarkTarget_andRespectsUnreadableBlob() {
        let config = makeConfig()
        config.llmProvider = .splash
        config.llmBaseURLString = splashURL
        config.llmModelName = "org/old-global:Q4"
        config.benchmarkTarget = BenchmarkTarget(provider: .splash, baseURLString: splashURL, modelName: "org/old:Q4")

        config.adoptBenchmarkServedModel(served, baseURL: splashURL, provider: .splash)
        XCTAssertEqual(config.benchmarkTarget?.modelName, "org/new:Q4")
        XCTAssertEqual(config.llmModelName, "org/old-global:Q4", "benchmark adoption must not touch app LLM settings")

        // StreamEvent.isEmpty accounts for resolvedModelName.
        XCTAssertTrue(StreamEvent().isEmpty)
        XCTAssertFalse(StreamEvent(resolvedModelName: "org/new:Q4").isEmpty)
        XCTAssertFalse(
            BenchmarkTarget(provider: .splash, baseURLString: splashURL, modelName: "m")
                .llmConfig(requestTimeoutSeconds: 30, keepAliveSeconds: nil)
                .allowsServedModelFallback)

        // Vision card clears a foreign model name whenever the EFFECTIVE provider transitions from
        // another provider onto Splash (either via `visionProvider` override or a global flip while
        // Vision inherits global).
        XCTAssertTrue(LLMVisionCard.shouldClearModelOnProviderChange(from: .lmStudio, to: .splash))
        XCTAssertTrue(LLMVisionCard.shouldClearModelOnProviderChange(from: .ollama, to: .splash))
        XCTAssertFalse(LLMVisionCard.shouldClearModelOnProviderChange(from: .splash, to: .splash))
        XCTAssertFalse(LLMVisionCard.shouldClearModelOnProviderChange(from: .splash, to: .lmStudio))
        XCTAssertFalse(LLMVisionCard.shouldClearModelOnProviderChange(from: .lmStudio, to: .ollama))
    }
}
