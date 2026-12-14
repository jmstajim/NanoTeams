import Foundation

/// Splash's client — `POST /v1/chat/completions` for every chat request on the provider, and
/// the server's model surface (`SplashClient+ModelSurface`).
///
/// Splash (https://github.com/incoai/splash, read at 1.7.4) is one model per server process
/// behind an OpenAI-shaped API. Three facts about it shape everything here:
///
/// - **One endpoint carries both tool-calling protocols.** LM Studio needs a second client
///   because its native route has no `tools` field; Splash's route has it and works without it.
///   So this type serves a native request (catalog on `tools`), a prompt-taught one (the house
///   `<|call|>` protocol in text — a step taught it on another provider must read the same
///   conversation here) and a tool-less one-shot, choosing the wire per request
///   (`ChatWireProjection.usesNativeWire`).
/// - **The server chooses the model**, and changes it by restarting. A name it does not serve
///   is refused (`404 model_not_found`, mapped to `ModelNotServed`), and an EMPTY name is
///   resolved via `GET /v1/models` to the served model's own name before anything is sent — so
///   the wire body, logs and provenance always carry an explicit model name, never `""`. If the
///   listing cannot be read for a blank selection, the request is refused before sending.
/// - **It manages its own memory.** No load call exists: weights released after an idle
///   period come back on the next request, under keep-alives. Nothing here loads, pins or
///   counts requests, and `keepAliveSeconds` is not read.
///
/// The wire and its loop are not this type's: `OpenAIChatWire`, `OpenAIChatStreamRunner`. What
/// is here is Splash's answer to each question the runner asks (`OpenAIChatStreamPolicy`).
nonisolated struct SplashClient: LLMClient, OpenAIChatStreamPolicy {

    let session: any NetworkSession
    let tokenResolver: any LLMTokenResolver

    init(
        session: any NetworkSession = URLSession.shared,
        tokenResolver: any LLMTokenResolver = DefaultLLMTokenResolver()
    ) {
        self.session = session
        self.tokenResolver = tokenResolver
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

    /// The request this client sends, on the wire the request calls for.
    static func buildRequest(
        config: LLMConfig, messages: [ChatMessage], tools: [ToolSchema]
    ) -> OpenAIChatWire.ChatCompletionRequest {
        let native = ChatWireProjection.usesNativeWire(config: config, tools: tools, messages: messages)
        return OpenAIChatWire.buildRequest(
            config: config, messages: messages, tools: tools, mode: native ? .native : .promptTaught)
    }

    // MARK: - OpenAIChatStreamPolicy

    /// Nothing to open: the server keeps its own count of the requests on it, and this app
    /// owns no residency ledger for a server that manages its own memory.
    func requestBegan(config _: LLMConfig) async {}

    func requestEnded(config _: LLMConfig) async {}

    /// Resolves a blank `modelName` to the server's currently served model before sending, so the
    /// wire body, network log and provenance record always carry an explicit name rather than `""`
    /// (which Splash would otherwise treat as "whatever I serve"). Preserves auth (`401`), Host/
    /// Origin (`403`), transient HTTP (`503`) and transport failures instead of flattening them
    /// into "no model selected", and rejects another server answering on the address.
    func prepareServer(config: inout LLMConfig) async throws -> ClientResidencyFacts? {
        guard config.modelName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        guard config.allowsServedModelFallback else {
            throw LLMClientError.modelNotServed(ModelNotServed(
                provider: .splash, baseURLString: config.baseURLString,
                requested: config.modelName, served: nil))
        }
        let response = try await listing(baseURLString: config.baseURLString)
        guard let model = response.servedModel else {
            throw LLMClientError.modelNotServed(ModelNotServed(
                provider: .splash, baseURLString: config.baseURLString,
                requested: config.modelName, served: nil))
        }
        config.modelName = model.suggestedName
        return nil
    }

    func chatRequest(
        config: LLMConfig, messages: [ChatMessage], tools: [ToolSchema]
    ) -> OpenAIChatWire.ChatCompletionRequest {
        Self.buildRequest(config: config, messages: messages, tools: tools)
    }

    func error(forHTTP failure: OpenAIChatHTTPFailure, config: LLMConfig) async -> Error {
        let mapped = SplashErrorMapper.error(
            status: failure.status, body: failure.body, retryAfterSeconds: failure.retryAfterSeconds)
        guard SplashErrorMapper.isModelNotFound(mapped) else { return mapped }
        return await modelNotServed(config: config)
    }

    func fallbackConfig(
        afterHTTP failure: OpenAIChatHTTPFailure,
        mappedError: Error,
        config: LLMConfig
    ) -> LLMConfig? {
        guard failure.status == 404,
              config.allowsServedModelFallback,
              case .modelNotServed(let mismatch)? = mappedError as? LLMClientError,
              let served = mismatch.served,
              let replacement = ServedModel(names: served, contextLength: nil)?.suggestedName,
              replacement != config.modelName
        else { return nil }
        var updated = config
        updated.modelName = replacement
        return updated
    }

    /// Never a rejected tool call: Splash does not refuse a call it cannot read — a call
    /// naming an undeclared tool comes back as plain content. A frame here is the server's
    /// own trouble (an engine restarting, the request not fitting its memory, a shutdown),
    /// whatever had streamed before it.
    func error(
        forStreamFrame detail: OpenAIChatWire.ErrorDetail,
        sawGeneration _: Bool, toolsDeclared _: Bool, config: LLMConfig
    ) async -> Error {
        let mapped = SplashErrorMapper.error(frame: detail)
        guard SplashErrorMapper.isModelNotFound(mapped) else { return mapped }
        return await modelNotServed(config: config)
    }

    /// Splash documents each of these, so each is read as what it says:
    ///
    /// - `cached_tokens` is "what the request resumed from and did not read again" (`api.md`),
    ///   reported on EVERY request — an explicit `0` on a cold one. That makes a low count a
    ///   statement about the cache rather than an absence, which is what
    ///   `cacheAccountingIsComplete` records for `PrefixCachePolicy`.
    /// - `lost_state` is the server's statement that it lost reuse it had, and `reuse_end` why
    ///   the reuse stopped (`ServerCacheStatement`) — both documented beside `cached_tokens`.
    /// - `predicted_per_second` is the server's own decode rate, already net of the first
    ///   emission.
    /// - `wall_ms` is its clock on the whole request.
    ///
    /// No prefill window is derived: the only candidate, `timings.prompt_ms`, runs to the first
    /// token and is not one (`OpenAIChatWire.ChatCompletionChunk.Timings`).
    func telemetry(from facts: OpenAIChatTerminalFacts) -> OpenAIChatServerTelemetry {
        OpenAIChatServerTelemetry(
            serverPrefill: facts.cachedPromptTokens.map { cached in
                ServerPrefillReport(
                    promptTokens: facts.promptTokens, cachedPromptTokens: cached,
                    cacheAccountingIsComplete: true, cacheStatement: facts.cacheStatement)
            },
            generationTokensPerSecond: facts.predictedPerSecond,
            totalNs: facts.serverWallMs.map { $0 * 1_000_000 })
    }

    // MARK: - What the server serves instead

    /// The mismatch, with what the server lists now — or with `nil` when that could not be
    /// read, which is a different fact from a server that lists nothing.
    func modelNotServed(config: LLMConfig) async -> LLMClientError {
        let served = try? await listing(baseURLString: config.baseURLString).servedNames
        return .modelNotServed(ModelNotServed(
            provider: .splash, baseURLString: config.baseURLString,
            requested: config.modelName, served: served))
    }
}
