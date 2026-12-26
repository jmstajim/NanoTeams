import XCTest

@testable import NanoTeams

/// Discriminating-stub dispatch pins for `LLMClientRouter`. The error-signature
/// routing tests in `LLMClientRouterTests` cannot distinguish WHICH client was
/// hit (both throw the byte-identical `invalidBaseURL("")`), so a regression
/// collapsing `client(for:)` to always-native would stay green there. These
/// tests inject two recording clients and assert the call landed on the right
/// one — the model-lifecycle surface included, which is where the router used
/// to be always-native by omission rather than by decision.
final class LLMClientRouterDispatchTests: XCTestCase {

    private final class MarkerClient: LLMClient, @unchecked Sendable {
        let marker: String
        private(set) var calls: [String] = []

        init(marker: String) { self.marker = marker }

        func streamChat(
            config: LLMConfig, messages: [ChatMessage], tools: [ToolSchema],
            logger: NetworkLogger?, stepID: String?,
            roleName: String?
        ) -> AsyncThrowingStream<StreamEvent, Error> {
            calls.append("streamChat")
            let marker = marker
            return AsyncThrowingStream { continuation in
                continuation.yield(StreamEvent(contentDelta: marker))
                continuation.finish()
            }
        }

        func fetchModels(config: LLMConfig, visionOnly: Bool) async throws -> [LLMModelInfo] {
            calls.append("fetchModels")
            return [LLMModelInfo(name: marker)]
        }

        func fetchEmbeddingModels(config: LLMConfig) async throws -> [String] {
            calls.append("fetchEmbeddingModels")
            return [marker]
        }

        func loadModel(
            provider: LLMProvider, modelName: String, baseURLString: String
        ) async throws -> String {
            calls.append("loadModel")
            return marker
        }

        func unloadModel(
            provider: LLMProvider, instanceID: String, baseURLString: String
        ) async throws {
            calls.append("unloadModel")
        }

        func listLoadedInstances(
            provider: LLMProvider, baseURLString: String
        ) async throws -> LoadedInstanceListing {
            calls.append("listLoadedInstances")
            return .listed([LoadedModelInstance(modelName: marker, instanceID: marker)])
        }

        func modelSupportsVision(config: LLMConfig) async -> Bool? {
            calls.append("modelSupportsVision")
            return marker == "native"
        }

        func modelContextLength(config: LLMConfig) async -> Int? {
            calls.append("modelContextLength")
            return marker == "native" ? 1234 : 11434
        }

        func modelLoadDetails(config: LLMConfig) async -> ModelLoadDetails? {
            calls.append("modelLoadDetails")
            return ModelLoadDetails(fields: [.init(label: "marker", value: marker)])
        }

        func toolCallingSupport(config: LLMConfig) async -> Bool? {
            calls.append("toolCallingSupport")
            return marker == "native"
        }

        func servedModel(config: LLMConfig) async -> ServedModelReading {
            calls.append("servedModel")
            return ServedModel(names: [marker], contextLength: nil).map(ServedModelReading.served) ?? .unknown
        }
    }

    private var native: MarkerClient!
    private var ollama: MarkerClient!
    private var splash: MarkerClient!
    private var compat: MarkerClient!
    private var router: LLMClientRouter!

    override func setUp() {
        super.setUp()
        native = MarkerClient(marker: "native")
        ollama = MarkerClient(marker: "ollama")
        splash = MarkerClient(marker: "splash")
        compat = MarkerClient(marker: "compat")
        router = LLMClientRouter(
            nativeClient: native, ollamaClient: ollama, splashClient: splash, openAICompatClient: compat)
    }

    override func tearDown() {
        native = nil
        ollama = nil
        splash = nil
        compat = nil
        router = nil
        super.tearDown()
    }

    private func config(_ provider: LLMProvider, mode: ToolCallingMode) -> LLMConfig {
        var config = config(provider)
        config.toolCallingMode = mode
        return config
    }

    private var readFile: ToolSchema {
        ToolSchema(name: ToolNames.readFile, description: "Read", parameters: .object(properties: [:]))
    }

    private var wireWithACall: [ChatMessage] {
        [
            ChatMessage(role: .assistant, content: nil,
                        toolCalls: [ChatToolCall(id: "c1", name: ToolNames.readFile, argumentsJSON: "{}")]),
            ChatMessage(role: .tool, content: "{}", toolCallID: "c1"),
        ]
    }

    private func config(_ provider: LLMProvider) -> LLMConfig {
        LLMConfig(provider: provider, baseURLString: "http://x:1", modelName: "m")
    }

    private func firstContent(_ stream: AsyncThrowingStream<StreamEvent, Error>) async -> String {
        var out = ""
        do {
            for try await event in stream { out += event.contentDelta }
        } catch {}
        return out
    }

    // MARK: - Config-carrying methods dispatch on provider

    func testStreamChat_dispatchesPerProvider() async {
        let fromNative = await firstContent(router.streamChat(
            config: config(.lmStudio), messages: [], tools: [],
            logger: nil, stepID: nil))
        let fromOllama = await firstContent(router.streamChat(
            config: config(.ollama), messages: [], tools: [],
            logger: nil, stepID: nil))
        XCTAssertEqual(fromNative, "native")
        XCTAssertEqual(fromOllama, "ollama")
    }

    func testFetchModels_dispatchesPerProvider() async throws {
        let fromNative = try await router.fetchModels(config: config(.lmStudio), visionOnly: false)
        let fromOllama = try await router.fetchModels(config: config(.ollama), visionOnly: false)
        XCTAssertEqual(fromNative.map(\.name), ["native"])
        XCTAssertEqual(fromOllama.map(\.name), ["ollama"])
    }

    func testFetchEmbeddingModels_dispatchesPerProvider() async throws {
        let fromOllama = try await router.fetchEmbeddingModels(config: config(.ollama))
        let fromNative = try await router.fetchEmbeddingModels(config: config(.lmStudio))
        XCTAssertEqual(fromOllama, ["ollama"])
        XCTAssertEqual(fromNative, ["native"])
    }

    func testModelProbes_dispatchPerProvider() async {
        let nativeVision = await router.modelSupportsVision(config: config(.lmStudio))
        let ollamaVision = await router.modelSupportsVision(config: config(.ollama))
        let nativeContext = await router.modelContextLength(config: config(.lmStudio))
        let ollamaContext = await router.modelContextLength(config: config(.ollama))
        let ollamaDetails = await router.modelLoadDetails(config: config(.ollama))
        XCTAssertEqual(nativeVision, true)
        XCTAssertEqual(ollamaVision, false)
        XCTAssertEqual(nativeContext, 1234)
        XCTAssertEqual(ollamaContext, 11434)
        XCTAssertEqual(ollamaDetails?.fields.first?.value, "ollama")
    }

    // MARK: - Lifecycle surface dispatches like everything else

    func testLifecycle_withAnLMStudioProvider_routesToTheNativeClient() async throws {
        _ = try await router.loadModel(
            provider: .lmStudio, modelName: "m", baseURLString: "http://x:1")
        try await router.unloadModel(
            provider: .lmStudio, instanceID: "i", baseURLString: "http://x:1")
        _ = try await router.listLoadedInstances(
            provider: .lmStudio, baseURLString: "http://x:1")

        XCTAssertEqual(native.calls, ["loadModel", "unloadModel", "listLoadedInstances"])
        XCTAssertTrue(ollama.calls.isEmpty)
    }

    /// The defect this parameter exists to fix, and the reason this file's previous assertion —
    /// "lifecycle ALWAYS routes to the native client" — was pinning a bug as a design.
    ///
    /// With a bare base URL the router had nothing to dispatch on, so an Ollama server was asked
    /// for `/api/v0/models`; Ollama answers `404 page not found` (measured against 0.32.14), and
    /// the native client's 404 branch — which means "an older LM Studio without v0" — returns an
    /// empty list. `BenchmarkResidencyPreparer` then set `couldInspect = true` and every Ollama
    /// benchmark row recorded `Residency: already alone` about a machine nobody had asked. The
    /// Ollama client had implemented both calls for exactly this consumer and neither was
    /// reachable.
    ///
    /// RED: route the lifecycle surface to `nativeClient` again → `ollama.calls` is empty and
    /// residency provenance goes back to being fiction on that provider.
    func testLifecycle_withAnOllamaProvider_routesToTheOllamaClient() async throws {
        try await router.unloadModel(
            provider: .ollama, instanceID: "i", baseURLString: "http://x:11434")
        _ = try await router.listLoadedInstances(
            provider: .ollama, baseURLString: "http://x:11434")

        XCTAssertEqual(ollama.calls, ["unloadModel", "listLoadedInstances"])
        XCTAssertTrue(native.calls.isEmpty, "the LM Studio client must not be asked about Ollama")
    }

    /// `loadModel` is the one that stays LM-Studio-only in EFFECT — Ollama loads on first use and
    /// exposes no load endpoint — but it is the provider's client that says so now, not the
    /// router. Here the double answers, which only proves dispatch; the real `OllamaClient`
    /// inherits the throwing protocol default.
    func testLoadModel_withAnOllamaProvider_reachesTheOllamaClientRatherThanBeingRerouted()
        async throws
    {
        _ = try await router.loadModel(
            provider: .ollama, modelName: "m", baseURLString: "http://x:11434")
        XCTAssertEqual(ollama.calls, ["loadModel"])
        XCTAssertTrue(native.calls.isEmpty)
    }


    // MARK: - Three clients, two providers (2026-09-13)

    /// The predicate is explicit on purpose; this is its whole truth table.
    func testUsesOpenAICompatEndpoint_truthTable() {
        let lmsNative = config(.lmStudio, mode: .native)
        XCTAssertTrue(LLMClientRouter.usesOpenAICompatEndpoint(config: lmsNative, tools: [readFile], messages: []))
        XCTAssertTrue(LLMClientRouter.usesOpenAICompatEndpoint(config: lmsNative, tools: [], messages: wireWithACall),
                      "a compaction summary of a native step passes the wire's calls even with no tools")
        XCTAssertFalse(LLMClientRouter.usesOpenAICompatEndpoint(config: lmsNative, tools: [], messages: []),
                       "a tool-less call stays on the native endpoint that reports prompt_processing.*")
        XCTAssertFalse(LLMClientRouter.usesOpenAICompatEndpoint(
            config: lmsNative, tools: [],
            messages: [ChatMessage(role: .assistant, content: "prose", toolCalls: [])]),
        "an empty toolCalls array is no call")
        XCTAssertFalse(LLMClientRouter.usesOpenAICompatEndpoint(
            config: config(.lmStudio, mode: .promptTaught), tools: [readFile], messages: wireWithACall))
        XCTAssertFalse(LLMClientRouter.usesOpenAICompatEndpoint(
            config: config(.ollama, mode: .native), tools: [readFile], messages: wireWithACall),
        "Ollama's own endpoint carries `tools`")
    }

    func testStreamChat_lmStudioNativeWithTools_goesToTheOpenAICompatClient() async {
        let out = await firstContent(router.streamChat(
            config: config(.lmStudio, mode: .native), messages: [], tools: [readFile],
            logger: nil, stepID: nil))
        XCTAssertEqual(out, "compat")
        XCTAssertEqual(native.calls, [])
        XCTAssertEqual(ollama.calls, [])
    }

    func testStreamChat_lmStudioNativeWireCarryingCalls_goesToTheOpenAICompatClient() async {
        let out = await firstContent(router.streamChat(
            config: config(.lmStudio, mode: .native), messages: wireWithACall, tools: [],
            logger: nil, stepID: nil))
        XCTAssertEqual(out, "compat")
    }

    func testStreamChat_everyOtherShape_neverReachesTheOpenAICompatClient() async {
        let toolless = await firstContent(router.streamChat(
            config: config(.lmStudio, mode: .native), messages: [], tools: [], logger: nil, stepID: nil))
        let taught = await firstContent(router.streamChat(
            config: config(.lmStudio, mode: .promptTaught), messages: wireWithACall, tools: [readFile],
            logger: nil, stepID: nil))
        let ollamaNative = await firstContent(router.streamChat(
            config: config(.ollama, mode: .native), messages: wireWithACall, tools: [readFile],
            logger: nil, stepID: nil))
        XCTAssertEqual(toolless, "native")
        XCTAssertEqual(taught, "native")
        XCTAssertEqual(ollamaNative, "ollama")
        XCTAssertEqual(compat.calls, [])
    }

    /// One LM Studio answer for the probe and the lifecycle: the native client's.
    func testToolCallingSupport_dispatchesPerProvider_neverToTheCompatClient() async {
        let lms = await router.toolCallingSupport(config: config(.lmStudio, mode: .native))
        let oll = await router.toolCallingSupport(config: config(.ollama, mode: .native))
        XCTAssertEqual(lms, true)
        XCTAssertEqual(oll, false)
        XCTAssertEqual(native.calls, ["toolCallingSupport"])
        XCTAssertEqual(ollama.calls, ["toolCallingSupport"])
        XCTAssertEqual(compat.calls, [])
    }

    /// The served-model question goes to the config's own provider like every other probe.
    /// RED: answer it from the Splash client for every provider → an LM Studio step is told what a
    /// Splash server serves, and the step loop's check reads another server's model as a mismatch.
    func testServedModel_dispatchesOnTheConfigsProvider_neverToTheCompatClient() async {
        let lms = await router.servedModel(config: config(.lmStudio, mode: .native))
        let oll = await router.servedModel(config: config(.ollama, mode: .native))
        let spl = await router.servedModel(config: config(.splash, mode: .native))
        XCTAssertEqual([lms.model?.names, oll.model?.names, spl.model?.names], [["native"], ["ollama"], ["splash"]])
        XCTAssertEqual(native.calls, ["servedModel"])
        XCTAssertEqual(ollama.calls, ["servedModel"])
        XCTAssertEqual(splash.calls, ["servedModel"])
        XCTAssertEqual(compat.calls, [])
    }

    func testLifecycleAndProbes_neverReachTheCompatClient() async throws {
        _ = try await router.loadModel(provider: .lmStudio, modelName: "m", baseURLString: "http://x:1")
        _ = try await router.listLoadedInstances(provider: .lmStudio, baseURLString: "http://x:1")
        _ = await router.modelSupportsVision(config: config(.lmStudio, mode: .native))
        _ = await router.modelContextLength(config: config(.lmStudio, mode: .native))
        _ = try await router.fetchModels(config: config(.lmStudio, mode: .native), visionOnly: false)
        XCTAssertEqual(compat.calls, [])
        XCTAssertEqual(native.calls.count, 5)
    }

    /// The default third client is built around the SAME native client, so the two LM Studio
    /// routes share one ensurer census; a router built without one still routes.
    func testDefaultOpenAICompatClient_isBuiltWhenNoneIsInjected() async {
        let twoClient = LLMClientRouter(nativeClient: native, ollamaClient: ollama, splashClient: splash)
        let out = await firstContent(twoClient.streamChat(
            config: config(.lmStudio, mode: .promptTaught), messages: [], tools: [readFile],
            logger: nil, stepID: nil))
        XCTAssertEqual(out, "native", "prompt-taught never needs the third client")
    }


    /// A router built on DOUBLES never resolves outward: a `.native` LM Studio request with
    /// tools reaches the injected native double, not a real client on `URLSession.shared`
    /// with the process-global ensurer (the #49 seam).
    func testDefaultOpenAICompatClient_onADouble_routesToTheDouble() async {
        let twoClient = LLMClientRouter(nativeClient: native, ollamaClient: ollama, splashClient: splash)
        let out = await firstContent(twoClient.streamChat(
            config: config(.lmStudio, mode: .native), messages: [], tools: [readFile],
            logger: nil, stepID: nil))
        XCTAssertEqual(out, "native")
        XCTAssertEqual(native.calls, ["streamChat"])
    }

    // MARK: - Splash: one client for the whole provider

    /// Splash's one endpoint carries both tool-calling protocols, so NOTHING is routed within
    /// the provider: a native request with tools, a prompt-taught one, a tool-less one-shot and
    /// a replay of native calls all reach its client — and never the LM Studio compat client,
    /// whose first act is an explicit load through LM Studio's API.
    func testSplash_everyChatShape_reachesTheSplashClient() async {
        let nativeTurn = ChatMessage(
            role: .assistant, content: nil,
            toolCalls: [ChatToolCall(id: "c1", name: "read_file", argumentsJSON: "{}")])
        let shapes: [(ToolCallingMode, [ToolSchema], [ChatMessage])] = [
            (.native, [readFile], []), (.promptTaught, [readFile], []),
            (.native, [], []), (.native, [], [nativeTurn]),
        ]
        for (mode, tools, messages) in shapes {
            let out = await firstContent(router.streamChat(
                config: config(.splash, mode: mode), messages: messages, tools: tools,
                logger: nil, stepID: nil))
            XCTAssertEqual(out, "splash", "\(mode) tools=\(tools.count) messages=\(messages.count)")
        }
        XCTAssertEqual(splash.calls, Array(repeating: "streamChat", count: shapes.count))
        XCTAssertEqual(compat.calls, [])
        XCTAssertEqual(native.calls, [])
        XCTAssertEqual(ollama.calls, [])
    }

    func testSplash_wholeModelSurface_reachesTheSplashClient() async throws {
        let llmConfig = config(.splash, mode: .native)
        _ = try await router.fetchModels(config: llmConfig, visionOnly: false)
        _ = try await router.fetchEmbeddingModels(config: llmConfig)
        _ = try await router.loadModel(provider: .splash, modelName: "m", baseURLString: "http://x:1")
        try await router.unloadModel(provider: .splash, instanceID: "m", baseURLString: "http://x:1")
        _ = try await router.listLoadedInstances(provider: .splash, baseURLString: "http://x:1")
        _ = await router.modelSupportsVision(config: llmConfig)
        _ = await router.modelContextLength(config: llmConfig)
        _ = await router.modelLoadDetails(config: llmConfig)
        _ = await router.toolCallingSupport(config: llmConfig)
        let served = await router.servedModel(config: llmConfig)
        XCTAssertEqual(served.model?.names, ["splash"])
        XCTAssertEqual(splash.calls, [
            "fetchModels", "fetchEmbeddingModels", "loadModel", "unloadModel", "listLoadedInstances",
            "modelSupportsVision", "modelContextLength", "modelLoadDetails", "toolCallingSupport",
            "servedModel",
        ])
        XCTAssertEqual(native.calls, [])
        XCTAssertEqual(ollama.calls, [])
        XCTAssertEqual(compat.calls, [])
    }

    // MARK: - The body the dispatch would POST (2026-11-30)

    /// `chatRequestBody` is the builder of the client `streamChat` dispatches to, for every
    /// provider and every shape the dispatch distinguishes — the one place the benchmark pane and
    /// the offline renderer learn what is sent. RED: pick by provider alone (LM Studio → its
    /// native builder) → a `.native` LM Studio request with tools renders the native endpoint's
    /// body, which carries no `tools` field and is not what the compat endpoint receives.
    func testChatRequestBody_isTheDispatchedClientsOwnBuilder_forEveryShape() throws {
        let encoder = JSONCoderFactory.makeWireEncoder()
        let messages = [ChatMessage(role: .system, content: "Sys."), ChatMessage(role: .user, content: "Hi")]
        for mode in ToolCallingMode.allCases {
            for tools in [[readFile], []] {
                for wire in [messages, messages + wireWithACall] {
                    let label = "\(mode) tools=\(tools.count) calls=\(wire.count > messages.count)"

                    let lms = config(.lmStudio, mode: mode)
                    let lmsExpected = LLMClientRouter.usesOpenAICompatEndpoint(config: lms, tools: tools, messages: wire)
                        ? try encoder.encode(OpenAICompatLMStudioClient.buildRequest(config: lms, messages: wire, tools: tools))
                        : try encoder.encode(NativeLMStudioClient.buildRequest(config: lms, messages: wire, tools: tools))
                    XCTAssertEqual(try LLMClientRouter.chatRequestBody(config: lms, messages: wire, tools: tools), lmsExpected, label)

                    let oll = config(.ollama, mode: mode)
                    XCTAssertEqual(
                        try LLMClientRouter.chatRequestBody(config: oll, messages: wire, tools: tools),
                        try encoder.encode(OllamaClient.buildRequest(config: oll, messages: wire, tools: tools)), label)

                    let spl = config(.splash, mode: mode)
                    XCTAssertEqual(
                        try LLMClientRouter.chatRequestBody(config: spl, messages: wire, tools: tools),
                        try encoder.encode(SplashClient.buildRequest(config: spl, messages: wire, tools: tools)), label)
                }
            }
        }
    }

    /// The LM Studio compat body is the one with a `tools` field — the pin above in one line.
    func testChatRequestBody_lmStudioNativeWithTools_carriesTheCatalog() throws {
        let body = String(decoding: try LLMClientRouter.chatRequestBody(
            config: config(.lmStudio, mode: .native), messages: [ChatMessage(role: .user, content: "Hi")],
            tools: [readFile]), as: UTF8.self)
        XCTAssertTrue(body.contains(#""tools":[{"#), body)
        XCTAssertFalse(body.contains(#""system_prompt""#), body)
    }

    /// The one failure `JSONEncoder` has: a non-finite temperature.
    func testChatRequestBody_nonFiniteTemperature_throws() {
        for provider in LLMProvider.allCases {
            var llmConfig = config(provider, mode: .promptTaught)
            llmConfig.temperature = .infinity
            XCTAssertThrowsError(try LLMClientRouter.chatRequestBody(
                config: llmConfig, messages: [ChatMessage(role: .user, content: "Hi")], tools: []), "\(provider)")
        }
    }
}
