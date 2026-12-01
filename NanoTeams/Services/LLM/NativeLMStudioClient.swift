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
nonisolated struct NativeLMStudioClient: LLMClient {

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

    func streamChat(
        config: LLMConfig,
        messages: [ChatMessage],
        tools: [ToolSchema],
        logger: NetworkLogger? = nil,
        stepID: String? = nil,
        roleName: String? = nil
    ) -> AsyncThrowingStream<StreamEvent, Error> {
        AsyncThrowingStream { continuation in
            // `Task.detached` (vs `Task { … }`) runs on the global executor
            // instead of inheriting the caller's actor. The caller is
            // `@MainActor LLMExecutionService.performStreamingCall`, so an
            // inheriting Task would do per-chunk UTF-8 decode and line-
            // splitting (`bytes.lines`) on the main thread. Detaching moves
            // all SSE parsing off main; the consumer's `continuation.yield`
            // still hops events back to whichever actor iterates the
            // AsyncThrowingStream.
            let streamTask = Task.detached {
                var requestRecord: NetworkLogRecord?
                var startTime = Date()
                var capturedResidency: ClientResidencyFacts?
                // Accumulators for network logging — outside the `do` so the interrupted
                // record can carry them.
                var accumulatedContent = ""
                var accumulatedThinking = ""
                // Census this request so the model-switch hook refuses to
                // unload the instance while it is streaming. Bracketed here
                // rather than around the HTTP call so the load itself is
                // covered too. `defer` can't `await`, hence the unstructured
                // Task — it does not inherit cancellation, so the decrement
                // lands even when the stream is cancelled.
                await self.modelEnsurer.beginRequest(
                    modelName: config.modelName, baseURLString: config.baseURLString)
                defer {
                    let ensurer = self.modelEnsurer
                    let model = config.modelName
                    let base = config.baseURLString
                    Task { await ensurer.endRequest(modelName: model, baseURLString: base) }
                }
                do {
                    guard let baseURL = URL(string: config.baseURLString) else {
                        throw LLMClientError.invalidBaseURL(config.baseURLString)
                    }

                    // Explicit adopt-or-load BEFORE the request so LM Studio
                    // never JIT-loads the model (JIT instances get Auto-Evicted
                    // by each other). Already-loaded → no-op.
                    let ensureStart = Date()
                    let ensureOutcome = try await self.modelEnsurer.ensureLoaded(
                        modelName: config.modelName,
                        baseURLString: config.baseURLString,
                        client: self
                    )
                    // A load we performed ourselves is the ONLY evidence of a reload available on
                    // this provider: LM Studio reports `model_load_time_seconds` as 0 on every
                    // warm row, and its residency is ours to manage. Emitted before any network
                    // work so it survives a request that then fails. `.adopted` and `.skipped`
                    // say nothing — the instance was already there, cache and all.
                    if case .loaded = ensureOutcome {
                        capturedResidency = ClientResidencyFacts(
                            appLoadedModelForThisRequest: true,
                            appModelLoadMs: Date().timeIntervalSince(ensureStart) * 1000)
                        continuation.yield(StreamEvent(clientResidency: capturedResidency))
                    }

                    var url = baseURL
                    url.append(path: "api")
                    url.append(path: "v1")
                    url.append(path: "chat")

                    var request = URLRequest(url: url)
                    request.httpMethod = "POST"
                    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    request.applyLLMServerBearer(baseURL: config.baseURLString, resolver: tokenResolver)
                    // Reasoning/MoE models can spend minutes producing the first token on
                    // large prompts. URLRequest's 60s default would otherwise cause the
                    // request to time out before any content arrives. 0 = wait indefinitely.
                    request.timeoutInterval = config.requestTimeoutSeconds > 0
                        ? TimeInterval(config.requestTimeoutSeconds)
                        : TimeInterval(Int32.max)

                    let payload = Self.buildRequest(
                        config: config,
                        messages: messages,
                        tools: tools
                    )

                    let bodyData = try JSONCoderFactory.makeWireEncoder().encode(payload)
                    request.httpBody = bodyData

                    if let logger {
                        // What this request runs on, once per (log, server, model) — the
                        // seam every caller's wire traffic passes through.
                        logger.noteProvenanceIfNeeded(config: config, stepID: stepID, roleName: roleName)
                        requestRecord = NetworkLogger.createRequestRecord(
                            url: url, method: "POST", body: bodyData,
                            stepID: stepID, roleName: roleName)
                        logger.append(requestRecord!)
                    }

                    try Task.checkCancellation()

                    startTime = Date()
                    let (bytes, response) = try await self.session.sessionBytes(for: request)
                    guard let http = response as? HTTPURLResponse else {
                        throw LLMClientError.missingResponse
                    }

                    if !(200..<300).contains(http.statusCode) {
                        if http.statusCode == 429 {
                            let retryAfter = http.value(forHTTPHeaderField: "Retry-After")
                                .flatMap(Double.init)
                            throw LLMClientError.rateLimited(retryAfter: retryAfter)
                        }
                        var errorBody = ""
                        for try await line in bytes.lines {
                            errorBody += line + "\n"
                            if errorBody.count > 500 { break }
                        }
                        let body = errorBody.isEmpty
                            ? nil
                            : errorBody.trimmingCharacters(in: .whitespacesAndNewlines)
                        throw LLMClientError.badHTTPStatus(http.statusCode, body)
                    }

                    var capturedUsage: TokenUsage?
                    var capturedPrefill: ServerPrefillReport?
                    var capturedGenerationRate: Double?
                    var capturedReasoningTokens: Int?

                    var sseParser = SSEEventParser()

                    func handle(_ event: SSEEventParser.ParsedEvent) throws {
                        switch event {
                        case .contentDelta(let content):
                            accumulatedContent += content
                            continuation.yield(StreamEvent(contentDelta: content))
                        case .thinkingDelta(let content):
                            accumulatedThinking += content
                            continuation.yield(StreamEvent(thinkingDelta: content))
                        case .chatEnd(let usage, let prefill, let rate, let reasoningTokens):
                            capturedUsage = usage
                            capturedPrefill = prefill
                            capturedGenerationRate = rate
                            capturedReasoningTokens = reasoningTokens
                        case .error(let message):
                            throw LLMClientError.providerError(message)
                        case .processingProgress(let progress):
                            continuation.yield(StreamEvent(processingProgress: progress))
                        case .ignored:
                            break
                        }
                    }

                    for try await line in bytes.lines {
                        try Task.checkCancellation()
                        // One frame can carry several events: `message.delta` runs the
                        // `<think>` splitter, so a chunk that closes the leading think span
                        // is a thinking delta AND a content delta (the Ollama client's shape).
                        for event in sseParser.parse(line: line) {
                            try handle(event)
                        }
                    }
                    // Transport ended — drain any held-back partial-tag text.
                    for event in sseParser.finalize() {
                        try handle(event)
                    }

                    // Emit final event with usage + the server's account of how it prefilled and
                    // how fast it decoded.
                    if capturedUsage != nil || capturedPrefill != nil
                        || capturedGenerationRate != nil || capturedReasoningTokens != nil {
                        continuation.yield(StreamEvent(
                            tokenUsage: capturedUsage, serverPrefill: capturedPrefill,
                            serverGenerationTokensPerSecond: capturedGenerationRate,
                            serverReasoningOutputTokens: capturedReasoningTokens))
                    }

                    // Log response
                    if let logger, let reqRecord = requestRecord {
                        let durationMs = Date().timeIntervalSince(startTime) * 1000
                        let responseRecord = NetworkLogger.createResponseRecord(
                            for: reqRecord,
                            statusCode: http.statusCode,
                            durationMs: durationMs,
                            body: NetworkLogger.streamedBodyText(
                                thinking: accumulatedThinking, content: accumulatedContent,
                                toolCalls: []),
                            error: nil,
                            inputTokens: capturedUsage?.inputTokens,
                            outputTokens: capturedUsage?.outputTokens,
                            serverPrefill: capturedPrefill,
                            clientResidency: capturedResidency
                        )
                        logger.append(responseRecord)
                    }

                    continuation.finish()
                } catch {
                    // One arm for a transport failure, a provider error chunk and a
                    // cancellation alike: the record carries what had streamed by then.
                    // Until 2026-09-13 a Swift cancellation logged nothing and a URL-layer
                    // one logged `cancelled` with no body, so a request cut off at the
                    // run's timeout after minutes of reasoning left the log blank.
                    if let logger, let reqRecord = requestRecord {
                        let durationMs = Date().timeIntervalSince(startTime) * 1000
                        let errorRecord = NetworkLogger.createResponseRecord(
                            for: reqRecord,
                            statusCode: 0,
                            durationMs: durationMs,
                            body: NetworkLogger.streamedBodyText(
                                thinking: accumulatedThinking, content: accumulatedContent,
                                toolCalls: []),
                            error: error
                        )
                        logger.append(errorRecord)
                    }
                    continuation.finish(throwing: error)
                }
            }

            continuation.onTermination = { @Sendable _ in
                streamTask.cancel()
            }
        }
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
        guard let info = await nativeModelInfo(config: config) else { return nil }
        return info.capabilities?.vision == true
    }

    /// Whether `config.modelName` was trained for tool use, per the native model list's
    /// `capabilities.trained_for_tool_use`. Same decode and the same three `nil`s as
    /// `modelSupportsVision`: transport failure, the OpenAI-shaped fallback (which carries no
    /// capability object), and a model not in the list. A listed model whose capability
    /// object omits the key is a definitive `false`.
    func toolCallingSupport(config: LLMConfig) async -> Bool? {
        guard let info = await nativeModelInfo(config: config) else { return nil }
        return info.capabilities?.trainedForToolUse == true
    }

    /// One `GET /api/v1/models` + native decode, matched on `key`. Shared by the two
    /// capability probes so they cannot disagree about which entry answers for a model.
    private func nativeModelInfo(config: LLMConfig) async -> NativeModelListResponse.NativeModelInfo? {
        guard let baseURL = URL(string: config.baseURLString) else { return nil }
        let url = baseURL.appendingPathComponent("api/v1/models")
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 5
        request.applyLLMServerBearer(baseURL: config.baseURLString, resolver: tokenResolver)

        guard let (data, response) = try? await session.sessionData(for: request),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              let native = try? JSONCoderFactory.makeWireDecoder().decode(NativeModelListResponse.self, from: data)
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
        guard let baseURL = URL(string: config.baseURLString) else { return nil }
        let url = baseURL.appendingPathComponent("api/v0/models")
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 5
        request.applyLLMServerBearer(baseURL: config.baseURLString, resolver: tokenResolver)

        guard let (data, response) = try? await session.sessionData(for: request),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              let decoded = try? JSONCoderFactory.makeWireDecoder().decode(V0ModelListResponse.self, from: data)
        else { return nil }

        let target = Self.canonicalModelName(config.modelName)
        let matches = decoded.data.filter { Self.canonicalModelName($0.id) == target }
        guard !matches.isEmpty else { return nil }

        if let loaded = matches.first(where: { $0.state == "loaded" }) {
            if let ctx = loaded.loadedContextLength { return ctx }
            if let ctx = loaded.maxContextLength { return ctx }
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
        guard let baseURL = URL(string: config.baseURLString) else { return nil }
        let url = baseURL.appendingPathComponent("api/v0/models")
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 5
        request.applyLLMServerBearer(baseURL: config.baseURLString, resolver: tokenResolver)

        guard let (data, response) = try? await session.sessionData(for: request),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              let decoded = try? JSONCoderFactory.makeWireDecoder().decode(V0ModelListResponse.self, from: data)
        else { return nil }

        let target = Self.canonicalModelName(config.modelName)
        let matches = decoded.data.filter { Self.canonicalModelName($0.id) == target }
        guard let entry = matches.first(where: { $0.state == "loaded" }) ?? matches.first else {
            return nil
        }

        var fields: [ModelLoadDetails.Field] = []
        let isLoaded = entry.state == "loaded"
        fields.append(.init(label: "State", value: isLoaded ? "Loaded" : "Not loaded"))
        if let ctx = entry.loadedContextLength {
            fields.append(.init(label: "Loaded context length", value: String(ctx)))
        }
        if let maxCtx = entry.maxContextLength {
            fields.append(.init(label: "Max context length", value: String(maxCtx)))
        }
        if let quant = entry.quantization, !quant.isEmpty {
            fields.append(.init(label: ModelLoadDetails.quantizationLabel, value: quant))
        }
        if let arch = entry.arch, !arch.isEmpty {
            fields.append(.init(label: "Architecture", value: arch))
        }
        if let type = entry.type, !type.isEmpty {
            fields.append(.init(label: "Type", value: type))
        }
        if let compat = entry.compatibilityType, !compat.isEmpty {
            fields.append(.init(label: ModelLoadDetails.formatLabel, value: compat))
        }
        if let publisher = entry.publisher, !publisher.isEmpty {
            fields.append(.init(label: "Publisher", value: publisher))
        }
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
        guard let baseURL = URL(string: baseURLString) else {
            throw LLMClientError.invalidBaseURL(baseURLString)
        }
        let url = baseURL.appendingPathComponent("api/v1/models/load")

        let encoder = JSONCoderFactory.makeWireEncoder()
        let body = try encoder.encode(LoadModelRequest(model: modelName, echo_load_config: true))

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.applyLLMServerBearer(baseURL: baseURLString, resolver: tokenResolver)
        request.timeoutInterval = 600
        request.httpBody = body

        let (data, response) = try await self.session.sessionData(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw LLMClientError.missingResponse
        }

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
        guard let baseURL = URL(string: baseURLString) else {
            throw LLMClientError.invalidBaseURL(baseURLString)
        }
        let url = baseURL.appendingPathComponent("api/v1/models/unload")

        let encoder = JSONCoderFactory.makeWireEncoder()
        let body = try encoder.encode(UnloadModelRequest(instance_id: instanceID))

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.applyLLMServerBearer(baseURL: baseURLString, resolver: tokenResolver)
        request.timeoutInterval = 30
        request.httpBody = body

        let (data, response) = try await self.session.sessionData(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw LLMClientError.missingResponse
        }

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
        guard let colonIdx = id.lastIndex(of: ":") else { return id }
        let suffix = id[id.index(after: colonIdx)...]
        guard !suffix.isEmpty, suffix.allSatisfy(\.isASCII), suffix.allSatisfy(\.isNumber) else {
            return id
        }
        return String(id[..<colonIdx])
    }

}
