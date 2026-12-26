import Foundation

/// LM Studio native API client — STATELESS: every request carries the full
/// conversation and relies on the server's prompt-prefix cache.
/// Endpoint: `POST /api/v1/chat`
///
/// Notes:
/// - System prompt uses the `system_prompt` field and ships on every request
/// - `input` is a plain string (single user message or joined tool results + user text)
/// - No `tools` parameter on THIS endpoint — under `.promptTaught` tool schemas are injected
///   into `system_prompt` as a Harmony-format description block and models generate `<|call|>`
///   tool calls parsed by HarmonyToolCallParser. A `.native` request with tools never lands
///   here: `LLMClientRouter` sends it to `OpenAICompatLMStudioClient` (`/v1/chat/completions`,
///   the one LM Studio endpoint that carries `tools`); this client stays the lifecycle owner
///   and the probe (`toolCallingSupport` → `trained_for_tool_use`) for both routes.
/// - SSE uses named `event:` lines (18 event types) instead of JSON `type` field
/// - Token stats come from `stats.tokens_in/tokens_out`
/// - Models endpoint is `/api/v1/models`
nonisolated struct NativeLMStudioClient: LoggedStreamLLMClient {

    let session: any NetworkSession
    let tokenResolver: any LLMTokenResolver
    /// Ensures the target model is EXPLICITLY loaded before each chat request.
    /// JIT-loaded instances are Auto-Evicted (LM Studio keeps at most one) and
    /// carry a 60-minute idle TTL — explicit loads are exempt from both, which
    /// is what lets the chat, Vision and embedding models stay resident together.
    let modelEnsurer: ChatModelEnsurer

    init(
        session: any NetworkSession = URLSession.shared,
        tokenResolver: any LLMTokenResolver = DefaultLLMTokenResolver(),
        modelEnsurer: ChatModelEnsurer = .shared
    ) {
        self.session = session
        self.tokenResolver = tokenResolver
        self.modelEnsurer = modelEnsurer
    }

    // MARK: - Public API

    private struct NativeStreamAccumulator: LLMHTTP.StreamAccumulatorState {
        var content = ""
        var thinking = ""
        var usage: TokenUsage?
        var prefill: ServerPrefillReport?
        var generationRate: Double?
        var reasoningTokens: Int?
        var loggedToolCalls: [StreamEvent.ToolCallDelta] { [] }

        mutating func apply(
            _ event: SSEEventParser.ParsedEvent,
            continuation: AsyncThrowingStream<StreamEvent, Error>.Continuation
        ) throws {
            switch event {
            case .contentDelta(let delta):
                content += delta
                continuation.yield(StreamEvent(contentDelta: delta))
            case .thinkingDelta(let delta):
                thinking += delta
                continuation.yield(StreamEvent(thinkingDelta: delta))
            case .chatEnd(let eventUsage, let eventPrefill, let rate, let eventReasoningTokens):
                usage = eventUsage
                prefill = eventPrefill
                generationRate = rate
                reasoningTokens = eventReasoningTokens
            case .error(let message):
                throw LLMClientError.providerError(message)
            case .processingProgress(let progress):
                continuation.yield(StreamEvent(processingProgress: progress))
            case .ignored:
                break
            }
        }

        var hasTerminalMetrics: Bool {
            usage != nil || prefill != nil || generationRate != nil || reasoningTokens != nil
        }
    }

    func runStreamChat(
        config: LLMConfig,
        messages: [ChatMessage],
        tools: [ToolSchema],
        logger: NetworkLogger?,
        stepID: String?,
        roleName: String?,
        continuation: AsyncThrowingStream<StreamEvent, Error>.Continuation
    ) async {
        await modelEnsurer.beginRequest(
            modelName: config.modelName, baseURLString: config.baseURLString)
        defer {
            let ensurer = modelEnsurer
            Task { await ensurer.endRequest(modelName: config.modelName, baseURLString: config.baseURLString) }
        }
        await LLMHTTP.runLoggedStream(
            target: LLMHTTP.LoggedStreamTarget(
                pathComponents: ["api", "v1", "chat"], config: config,
                session: session, tokenResolver: tokenResolver,
                logger: logger, stepID: stepID, roleName: roleName,
                continuation: continuation),
            payload: Self.buildRequest(config: config, messages: messages, tools: tools),
            initial: NativeStreamAccumulator(),
            prepare: { try await ensureLoadedAndReport(config: config, continuation: continuation) },
            consume: { bytes, accumulator in
                try await consumeSSEStream(bytes: bytes, into: &accumulator, continuation: continuation)
            },
            finish: { accumulator, http, residency, requestRecord, startTime in
                finishNativeStream(
                    accumulator: accumulator, residency: residency,
                    statusCode: http.statusCode, logger: logger, requestRecord: requestRecord,
                    startTime: startTime, continuation: continuation)
            })
    }

    private func ensureLoadedAndReport(
        config: LLMConfig,
        continuation: AsyncThrowingStream<StreamEvent, Error>.Continuation
    ) async throws -> ClientResidencyFacts? {
        let ensureStart = Date()
        let outcome = try await modelEnsurer.ensureLoaded(
            modelName: config.modelName, baseURLString: config.baseURLString, client: self)
        guard case .loaded = outcome else { return nil }
        let residency = ClientResidencyFacts(
            appLoadedModelForThisRequest: true,
            appModelLoadMs: Date().timeIntervalSince(ensureStart) * 1000)
        continuation.yield(StreamEvent(clientResidency: residency))
        return residency
    }

    private func consumeSSEStream(
        bytes: URLSession.AsyncBytes,
        into accumulator: inout NativeStreamAccumulator,
        continuation: AsyncThrowingStream<StreamEvent, Error>.Continuation
    ) async throws {
        var sseParser = SSEEventParser()
        for try await line in bytes.lines {
            try Task.checkCancellation()
            for event in sseParser.parse(line: line) {
                try accumulator.apply(event, continuation: continuation)
            }
        }
        for event in sseParser.finalize() {
            try accumulator.apply(event, continuation: continuation)
        }
    }

    private func finishNativeStream(
        accumulator: NativeStreamAccumulator,
        residency: ClientResidencyFacts?,
        statusCode: Int,
        logger: NetworkLogger?,
        requestRecord: NetworkLogRecord?,
        startTime: Date,
        continuation: AsyncThrowingStream<StreamEvent, Error>.Continuation
    ) {
        if accumulator.hasTerminalMetrics {
            continuation.yield(StreamEvent(
                tokenUsage: accumulator.usage, serverPrefill: accumulator.prefill,
                serverGenerationTokensPerSecond: accumulator.generationRate,
                serverReasoningOutputTokens: accumulator.reasoningTokens))
        }
        LLMHTTP.finishLoggedStream(
            logger: logger, requestRecord: requestRecord, startTime: startTime,
            statusCode: statusCode, thinking: accumulator.thinking, content: accumulator.content,
            toolCalls: [], usage: accumulator.usage, serverPrefill: accumulator.prefill,
            clientResidency: residency, continuation: continuation)
    }

    func fetchModels(config: LLMConfig, visionOnly: Bool) async throws -> [LLMModelInfo] {
        try await fetchModelsMatching(
            config: config,
            nativeFilter: { info in
                let isLLM = info.type == nil || info.type == "llm"
                let visionOK = !visionOnly || info.capabilities?.vision == true
                return isLLM && visionOK
            }
        )
    }

    /// Capability probe behind the auto-detected "can the MAIN model see
    /// images?" decision (replaces the manual Settings toggle). Decodes ONLY
    /// the native LM Studio model-list shape — the OpenAI-compatible fallback
    /// carries no capability metadata, so this returns `nil` (undeterminable)
    /// there instead of guessing. `nil` also on transport errors and when the
    /// model isn't in the list; a listed model without `capabilities.vision`
    /// is a definitive `false`.
    func modelSupportsVision(config: LLMConfig) async -> Bool? {
        await nativeCapability(config: config, \.vision)
    }

    /// Whether `config.modelName` was trained for tool use, per the native model list's
    /// `capabilities.trained_for_tool_use`. Same decode and the same three `nil`s as
    /// `modelSupportsVision`: transport failure, the OpenAI-shaped fallback (which carries no
    /// capability object), and a model not in the list. A listed model whose capability
    /// object omits the key is a definitive `false`.
    func toolCallingSupport(config: LLMConfig) async -> Bool? {
        await nativeCapability(config: config, \.trainedForToolUse)
    }

    private func nativeCapability(
        config: LLMConfig, _ capability: KeyPath<NativeModelListResponse.ModelCapabilities, Bool?>
    ) async -> Bool? {
        guard let info = await nativeModelInfo(config: config) else { return nil }
        return info.capabilities?[keyPath: capability] == true
    }

    /// One `GET /api/v1/models` + native decode, matched on `key`. Shared by the two
    /// capability probes so they cannot disagree about which entry answers for a model.
    private func nativeModelInfo(config: LLMConfig) async -> NativeModelListResponse.NativeModelInfo? {
        guard let native = await LLMHTTP.getDecoded(
            NativeModelListResponse.self, path: "api/v1/models", config: config,
            session: session, tokenResolver: tokenResolver)
        else { return nil }
        return native.models.first(where: { $0.key == config.modelName })
    }

    /// Best-effort probe of the context-window size (tokens) of `config.modelName`,
    /// used to size the one-shot work-folder-context prompt so it fits the loaded
    /// model. Uses `/api/v0/models` (the per-instance route that carries
    /// `loaded_context_length` / `max_context_length`; `/api/v1/models` does not).
    ///
    /// `nil` on any transport/decode/HTTP failure or when the model isn't listed
    /// (nil = undeterminable, never a guess). Preference order: a `loaded` entry's
    /// `loadedContextLength` (the window it was actually loaded with — a model can
    /// be loaded below its max) → a `loaded` entry's `maxContextLength` → any
    /// matching entry's `maxContextLength`. Matching is by `canonicalModelName`
    /// so `:N` duplicate-instance suffixes on either side don't defeat it.
    ///
    /// Deliberately does NOT reuse `listLoadedInstances` — that filters to loaded
    /// entries only and drops the context-length fields.
    func modelContextLength(config: LLMConfig) async -> Int? {
        guard let decoded = await LLMHTTP.getDecoded(
            V0ModelListResponse.self, path: "api/v0/models", config: config,
            session: session, tokenResolver: tokenResolver)
        else { return nil }

        let target = Self.canonicalModelName(config.modelName)
        let matches = decoded.data.filter { Self.canonicalModelName($0.id) == target }
        guard !matches.isEmpty else { return nil }

        if let loaded = matches.first(where: { $0.state == "loaded" }) {
            if let contextLength = loaded.loadedContextLength { return contextLength }
            if let contextLength = loaded.maxContextLength { return contextLength }
        }
        return matches.compactMap(\.maxContextLength).first
    }

    /// Model Details card source: `GET /api/v0/models` matched by canonical
    /// name. Prefers a `loaded` entry (it carries the EFFECTIVE
    /// `loaded_context_length`); falls back to any matching entry so a
    /// not-yet-loaded model still shows its static metadata. `nil` on
    /// transport/decode failure or when the model isn't listed.
    ///
    /// Deliberately does NOT include sampling parameters: LM Studio's
    /// per-model sampling config is not observable over REST (only the GUI
    /// shows it) — the card's footer states that instead of guessing.
    func modelLoadDetails(config: LLMConfig) async -> ModelLoadDetails? {
        guard let decoded = await LLMHTTP.getDecoded(
            V0ModelListResponse.self, path: "api/v0/models", config: config,
            session: session, tokenResolver: tokenResolver)
        else { return nil }

        let target = Self.canonicalModelName(config.modelName)
        let matches = decoded.data.filter { Self.canonicalModelName($0.id) == target }
        guard let entry = matches.first(where: { $0.state == "loaded" }) ?? matches.first else {
            return nil
        }

        var fields: [ModelLoadDetails.Field] = []
        let isLoaded = entry.state == "loaded"
        fields.append(.init(label: "State", value: isLoaded ? "Loaded" : "Not loaded"))
        if let loadedContext = entry.loadedContextLength {
            fields.append(.init(label: "Loaded context length", value: String(loadedContext)))
        }
        if let maxContext = entry.maxContextLength {
            fields.append(.init(label: "Max context length", value: String(maxContext)))
        }
        ModelLoadDetails.appendNonEmptyField(ModelLoadDetails.quantizationLabel, value: entry.quantization, to: &fields)
        ModelLoadDetails.appendNonEmptyField("Architecture", value: entry.arch, to: &fields)
        ModelLoadDetails.appendNonEmptyField("Type", value: entry.type, to: &fields)
        ModelLoadDetails.appendNonEmptyField(ModelLoadDetails.formatLabel, value: entry.compatibilityType, to: &fields)
        ModelLoadDetails.appendNonEmptyField("Publisher", value: entry.publisher, to: &fields)
        return ModelLoadDetails(fields: fields)
    }

    func fetchEmbeddingModels(config: LLMConfig) async throws -> [String] {
        // LM Studio reports embedding models with `type == "embeddings"`
        // (with the trailing `s`). Older builds emit `"embedding"` (singular)
        // so match both. OpenAI-compatible fallback has no type metadata and
        // returns the full list — acceptable degraded behavior there because
        // the user can still type a known embedding model name manually.
        // Names only: the Embeddings card renders no format/quantization chips, and widening the
        // protocol here would be a change with no reader (ISP). The metadata is decoded either way
        // — this call site just does not ask for it.
        try await fetchModelsMatching(
            config: config,
            nativeFilter: { info in info.type == "embeddings" || info.type == "embedding" }
        ).map(\.name)
    }

    /// Shared GET `/api/v1/models` + decode. `nativeFilter` runs against the
    /// native response; the OpenAI fallback returns everything (no type info).
    private func fetchModelsMatching(
        config: LLMConfig,
        nativeFilter: (NativeModelListResponse.NativeModelInfo) -> Bool
    ) async throws -> [LLMModelInfo] {
        guard let baseURL = URL(string: config.baseURLString) else {
            throw LLMClientError.invalidBaseURL(config.baseURLString)
        }

        let url = baseURL.appendingPathComponent("api/v1/models")
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 5
        request.applyLLMServerBearer(baseURL: config.baseURLString, resolver: tokenResolver)

        let (data, response) = try await self.session.sessionData(for: request)

        guard let http = response as? HTTPURLResponse else {
            throw LLMClientError.missingResponse
        }
        guard (200..<300).contains(http.statusCode) else {
            let body = String(data: data, encoding: .utf8)
            throw LLMClientError.badHTTPStatus(http.statusCode, body)
        }

        let decoder = JSONCoderFactory.makeWireDecoder()

        // Try LM Studio native format first: { "models": [{ "key": "...", "type": "llm" }] }
        // `normalizedUnique` collapses duplicate `key`s (LM Studio surfaces the
        // same model from multiple storage paths/slots), trims whitespace, and
        // sorts case-insensitively — matches what the picker expects.
        do {
            let native = try decoder.decode(NativeModelListResponse.self, from: data)
            return native.models
                .filter(nativeFilter)
                .map {
                    LLMModelInfo(
                        name: $0.key, format: $0.format, quantization: $0.quantization?.name)
                }
                .normalizedUnique(name: \.name)
        } catch {
            // Native decode failed — likely an LM Studio version mismatch or a
            // genuine OpenAI-compatible endpoint. Log so future API regressions
            // are debuggable, then fall through to the OpenAI shape.
            #if DEBUG
            print("NativeLMStudioClient: native model-list decode failed (\(error.localizedDescription)) — falling back to OpenAI shape")
            #endif
        }

        // Fallback: OpenAI-compatible format — no capability metadata, return all. Format and
        // quantization stay nil for the same reason `modelSupportsVision` returns nil on this
        // branch: the shape carries neither, and a guessed one would be indistinguishable from a
        // reported one at every render site.
        let openAI = try decoder.decode(OpenAIModelListResponse.self, from: data)
        return openAI.data.map { LLMModelInfo(name: $0.id) }.normalizedUnique(name: \.name)
    }

    // MARK: - Model Lifecycle (load / unload)

    /// `POST {base}/api/v1/models/load`. Returns `instance_id` on success.
    ///
    /// Idempotency: if the model is already loaded, the duplicate-instance
    /// problem is now prevented upstream by `EmbeddingModelLifecycleService`'s
    /// adoption path (`listLoadedInstances` runs before `loadModel`). The
    /// "non-2xx body decoded as LoadModelResponse" defense-in-depth path
    /// remains because some LM Studio builds historically returned 4xx with
    /// the existing instance_id embedded; if that fires we adopt it. The
    /// previous "fall back to modelName" guess has been removed — fabricating
    /// an id for an unload we can't actually target produced silent leaks.
    ///
    /// Timeout: 600s — first-time loads can include a model download for
    /// users who picked something they don't have on disk yet.
    func loadModel(
        provider _: LLMProvider, modelName: String, baseURLString: String
    ) async throws -> String {
        let (data, http) = try await LLMHTTP.postJSON(
            path: "api/v1/models/load",
            payload: LoadModelRequest(model: modelName, echo_load_config: true),
            timeout: 600,
            baseURLString: baseURLString,
            session: session,
            tokenResolver: tokenResolver)

        let decoder = JSONCoderFactory.makeWireDecoder()
        if (200..<300).contains(http.statusCode) {
            let decoded = try decoder.decode(LoadModelResponse.self, from: data)
            return decoded.instance_id
        }

        // Non-2xx defense-in-depth: some LM Studio builds historically replied
        // 4xx with a parseable LoadModelResponse — adopt that id. If the body
        // decodes but `instance_id` is empty, we have no real id to return —
        // fall through to the structured-error path below.
        if let decoded = try? decoder.decode(LoadModelResponse.self, from: data),
           !decoded.instance_id.isEmpty {
            return decoded.instance_id
        }
        let bodyText = String(data: data, encoding: .utf8) ?? ""
        throw LLMClientError.badHTTPStatus(http.statusCode, bodyText)
    }

    /// `POST {base}/api/v1/models/unload`.
    ///
    /// Idempotency: HTTP 404 is treated as success (instance already gone,
    /// e.g. LM Studio was restarted between our load and unload). For
    /// non-404 4xx responses we decode the structured `LMStudioErrorEnvelope`
    /// and only honor the "already unloaded" semantics if the matching
    /// substrings appear in `error.message` — NOT in the raw body. Real
    /// error strings (e.g. LoRA's "the requested adapter is not loaded into
    /// the base model") would otherwise collide with our success substrings.
    func unloadModel(
        provider _: LLMProvider, instanceID: String, baseURLString: String
    ) async throws {
        let (data, http) = try await LLMHTTP.postJSON(
            path: "api/v1/models/unload",
            payload: UnloadModelRequest(instance_id: instanceID),
            timeout: 30,
            baseURLString: baseURLString,
            session: session,
            tokenResolver: tokenResolver)

        if (200..<300).contains(http.statusCode) { return }

        if http.statusCode == 404 { return }

        let bodyText = String(data: data, encoding: .utf8) ?? ""
        if Self.errorMessageIndicatesAlreadyUnloaded(in: data) {
            return
        }
        throw LLMClientError.badHTTPStatus(http.statusCode, bodyText)
    }

    /// Returns `true` only when the LM Studio error envelope decodes AND the
    /// `error.message` field contains one of the documented "already unloaded"
    /// sentinel substrings. Substring scoped to `error.message` so unrelated
    /// errors (e.g. LoRA "not loaded into base model") can't collide with our
    /// success path.
    private static func errorMessageIndicatesAlreadyUnloaded(in data: Data) -> Bool {
        guard let envelope = try? JSONCoderFactory.makeWireDecoder().decode(LMStudioErrorEnvelope.self, from: data),
              let message = envelope.error?.message?.lowercased()
        else { return false }
        return message.contains("instance not found")
            || message.contains("no such instance")
            || (message.contains("not loaded") && !message.contains("base model"))
    }

    // MARK: - Loaded-Instance Listing (`/api/v0/models`)

    /// `GET {base}/api/v0/models` — LM Studio's per-instance model listing
    /// with a `state: "loaded" | "not-loaded"` field. The OpenAI-shaped
    /// `/api/v1/models` endpoint does NOT carry per-instance state, so this
    /// uses the `v0` route exclusively; a server without that route reports
    /// `.unsupported`, and a transport failure still throws.
    ///
    /// Returns one entry per loaded instance. `LoadedModelInstance.modelName`
    /// is the canonical name (LM Studio's `:N` dedup suffix stripped) for
    /// matching against `EmbeddingConfig.modelName`. `instanceID` is the raw
    /// `id` to pass to `unloadModel`.
    func listLoadedInstances(
        provider _: LLMProvider, baseURLString: String
    ) async throws -> LoadedInstanceListing {
        guard let baseURL = URL(string: baseURLString) else {
            throw LLMClientError.invalidBaseURL(baseURLString)
        }
        let url = baseURL.appendingPathComponent("api/v0/models")
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 5
        request.applyLLMServerBearer(baseURL: baseURLString, resolver: tokenResolver)

        let (data, response) = try await self.session.sessionData(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw LLMClientError.missingResponse
        }
        guard (200..<300).contains(http.statusCode) else {
            // 404 means this LM Studio has no v0 route (older build) — the
            // server is fine, the question simply has no answer here. Reported
            // as `.unsupported` rather than as an empty list: adoption callers
            // treat the two identically via `adoptable`, but the benchmark's
            // residency check does not, and used to stamp "already alone" on a
            // machine that had answered nothing.
            if http.statusCode == 404 { return .unsupported }
            let bodyText = String(data: data, encoding: .utf8) ?? ""
            throw LLMClientError.badHTTPStatus(http.statusCode, bodyText)
        }

        let decoded = try JSONCoderFactory.makeWireDecoder().decode(V0ModelListResponse.self, from: data)
        return .listed(
            decoded.data
                .filter { $0.state == "loaded" }
                .map { entry in
                    LoadedModelInstance(
                        modelName: Self.canonicalModelName(entry.id),
                        instanceID: entry.id
                    )
                })
    }

    /// LM Studio appends `:N` (N >= 2) to disambiguate duplicate-load
    /// instances. The first instance has no suffix. Strip a trailing
    /// `:\d+` to recover the canonical model name used to match against
    /// `EmbeddingConfig.modelName`.
    static func canonicalModelName(_ id: String) -> String {
        guard let colonIndex = id.lastIndex(of: ":") else { return id }
        let suffix = id[id.index(after: colonIndex)...]
        guard !suffix.isEmpty, suffix.allSatisfy(\.isASCII), suffix.allSatisfy(\.isNumber) else {
            return id
        }
        return String(id[..<colonIndex])
    }

}
