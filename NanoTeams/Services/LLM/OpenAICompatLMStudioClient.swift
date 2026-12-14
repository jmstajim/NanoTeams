import Foundation

/// LM Studio's OpenAI-compatible endpoint — `POST /v1/chat/completions` — the client a
/// `.native` request on that provider goes through.
///
/// It exists because the app's own LM Studio endpoint cannot carry the native protocol:
/// `/api/v1/chat` has no `tools` field (15 fields; tools reach it only through server-side
/// `integrations`), so a model the server reports as tool-trained can only be handed its
/// schemas here. `LLMClientRouter` sends exactly the requests that need it — an LM Studio
/// config in `.native` mode whose call declares tools or whose wire already carries native
/// `tool_calls` — and everything else (vision, judges, the auto-answer, consultations, the
/// benchmark) stays on `NativeLMStudioClient`, whose `prompt_processing.*` progress and
/// `stats` this route does not report (`stats: {}`; DEBTS names `/api/v0/chat/completions` as
/// the alternative that does).
///
/// Everything about the SERVER is delegated to the native client it holds: the explicit
/// load before each request (`ChatModelEnsurer.ensureLoaded`, which measured 2026-09-13
/// serves `/v1` with the same instance), the request census, the model list and every
/// capability probe.
///
/// The WIRE is not this type's either, since 2026-11-30: the request and chunk types are
/// `OpenAIChatWire`, the HTTP + SSE + logging loop is `OpenAIChatStreamRunner`, and both are
/// shared with `SplashClient`. What is left here is LM Studio's answer to each question the
/// runner asks a server's client (`OpenAIChatStreamPolicy`).
nonisolated struct OpenAICompatLMStudioClient: LLMClient, OpenAIChatStreamPolicy {

    let session: any NetworkSession
    let tokenResolver: any LLMTokenResolver
    /// The lifecycle owner. One instance per router, shared with the `.lmStudio` slot, so the
    /// two clients agree on which model is loaded and how many requests are open on it.
    let native: NativeLMStudioClient

    init(
        session: any NetworkSession = URLSession.shared,
        tokenResolver: any LLMTokenResolver = DefaultLLMTokenResolver(),
        native: NativeLMStudioClient? = nil
    ) {
        self.session = session
        self.tokenResolver = tokenResolver
        self.native = native ?? NativeLMStudioClient(session: session, tokenResolver: tokenResolver)
    }

    // MARK: - Chat

    func streamChat(
        config: LLMConfig,
        messages: [ChatMessage],
        tools: [ToolSchema],
        logger: NetworkLogger? = nil,
        stepID: String? = nil,
        roleName: String? = nil
    ) -> AsyncThrowingStream<StreamEvent, Error> {
        OpenAIChatStreamRunner.stream(
            policy: self, config: config, messages: messages, tools: tools,
            logger: logger, stepID: stepID, roleName: roleName)
    }

    /// The request this client sends: always the NATIVE wire. `LLMClientRouter` routes here
    /// only a native-mode request that declares tools or replays native calls
    /// (`usesOpenAICompatEndpoint`); everything else on LM Studio goes to `/api/v1/chat`.
    static func buildRequest(
        config: LLMConfig, messages: [ChatMessage], tools: [ToolSchema]
    ) -> OpenAIChatWire.ChatCompletionRequest {
        OpenAIChatWire.buildRequest(config: config, messages: messages, tools: tools, mode: .native)
    }

    // MARK: - OpenAIChatStreamPolicy

    func requestBegan(config: LLMConfig) async {
        await native.modelEnsurer.beginRequest(
            modelName: config.modelName, baseURLString: config.baseURLString)
    }

    func requestEnded(config: LLMConfig) async {
        await native.modelEnsurer.endRequest(
            modelName: config.modelName, baseURLString: config.baseURLString)
    }

    /// Explicit adopt-or-load through the NATIVE client — the instance it loads is the one
    /// this route is served by, and JIT-loading here would let LM Studio auto-evict it
    /// (`NativeLMStudioClient.streamChat` says why).
    func prepareServer(config: inout LLMConfig) async throws -> ClientResidencyFacts? {
        let ensureStart = Date()
        let ensureOutcome = try await native.modelEnsurer.ensureLoaded(
            modelName: config.modelName,
            baseURLString: config.baseURLString,
            client: native
        )
        guard case .loaded = ensureOutcome else { return nil }
        return ClientResidencyFacts(
            appLoadedModelForThisRequest: true,
            appModelLoadMs: Date().timeIntervalSince(ensureStart) * 1000)
    }

    func chatRequest(
        config: LLMConfig, messages: [ChatMessage], tools: [ToolSchema]
    ) -> OpenAIChatWire.ChatCompletionRequest {
        Self.buildRequest(config: config, messages: messages, tools: tools)
    }

    func error(forHTTP failure: OpenAIChatHTTPFailure, config _: LLMConfig) async -> Error {
        if failure.status == 429 {
            return LLMClientError.rateLimited(retryAfter: failure.retryAfterSeconds)
        }
        return LLMClientError.badHTTPStatus(failure.status, failure.body)
    }

    func fallbackConfig(
        afterHTTP _: OpenAIChatHTTPFailure, mappedError _: Error, config _: LLMConfig
    ) -> LLMConfig? {
        nil
    }

    /// Same rule as the Ollama client: a rejection of the model's own call is the model's
    /// turn, not the server's health.
    func error(
        forStreamFrame detail: OpenAIChatWire.ErrorDetail,
        sawGeneration: Bool, toolsDeclared: Bool, config _: LLMConfig
    ) async -> Error {
        let message = detail.message ?? "Stream error"
        if NativeToolCallRejectionClassifier.isRejection(
            message: message, sawGeneration: sawGeneration, toolsDeclared: toolsDeclared)
        {
            return LLMClientError.nativeToolCallRejected(message)
        }
        return LLMClientError.providerError(message)
    }

    /// Nothing. This route reports no model-load time and no prefill window (`stats` is
    /// empty here, DEBTS D-B23), and whether the `prompt_tokens_details` it may carry is an
    /// account of the server's cache has not been measured — so it is not read as one.
    func telemetry(from _: OpenAIChatTerminalFacts) -> OpenAIChatServerTelemetry {
        .none
    }

    // MARK: - Everything else is the native client's

    func fetchModels(config: LLMConfig, visionOnly: Bool) async throws -> [LLMModelInfo] {
        try await native.fetchModels(config: config, visionOnly: visionOnly)
    }

    func fetchEmbeddingModels(config: LLMConfig) async throws -> [String] {
        try await native.fetchEmbeddingModels(config: config)
    }

    func loadModel(
        provider: LLMProvider, modelName: String, baseURLString: String
    ) async throws -> String {
        try await native.loadModel(provider: provider, modelName: modelName, baseURLString: baseURLString)
    }

    func unloadModel(
        provider: LLMProvider, instanceID: String, baseURLString: String
    ) async throws {
        try await native.unloadModel(provider: provider, instanceID: instanceID, baseURLString: baseURLString)
    }

    func listLoadedInstances(
        provider: LLMProvider, baseURLString: String
    ) async throws -> LoadedInstanceListing {
        try await native.listLoadedInstances(provider: provider, baseURLString: baseURLString)
    }

    func modelSupportsVision(config: LLMConfig) async -> Bool? {
        await native.modelSupportsVision(config: config)
    }

    func modelContextLength(config: LLMConfig) async -> Int? {
        await native.modelContextLength(config: config)
    }

    func modelLoadDetails(config: LLMConfig) async -> ModelLoadDetails? {
        await native.modelLoadDetails(config: config)
    }

    func toolCallingSupport(config: LLMConfig) async -> Bool? {
        await native.toolCallingSupport(config: config)
    }
}
