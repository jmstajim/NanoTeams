import Foundation

// MARK: - Policy

/// A non-2xx answer to a chat request, as the runner read it — handed to the server's client,
/// which is the one that knows what its server means by it.
nonisolated struct OpenAIChatHTTPFailure: Equatable, Sendable {
    var status: Int
    /// The response body, trimmed; nil when the server sent none. Read line by line until it
    /// passes 500 bytes — an error envelope is one compact line, so in practice the whole of it.
    var body: String?
    /// `Retry-After`, when the header is a number of seconds.
    var retryAfterSeconds: Double?
}

/// The numbers a finished `/v1/chat/completions` stream carried beyond the OpenAI minimum,
/// verbatim. What any of them MEANS is not the wire's to say: `telemetry(from:)` turns them
/// into the app's server-authoritative fields, or into nothing.
nonisolated struct OpenAIChatTerminalFacts: Equatable, Sendable {
    var promptTokens: Int?
    var cachedPromptTokens: Int?
    var cacheStatement: ServerCacheStatement?
    var predictedPerSecond: Double?
    var serverWallMs: Double?
}

/// What a server's client vouches for out of `OpenAIChatTerminalFacts`.
nonisolated struct OpenAIChatServerTelemetry: Equatable, Sendable {
    var serverPrefill: ServerPrefillReport?
    var generationTokensPerSecond: Double?
    var totalNs: Double?

    /// Nothing vouched for — the answer of a client whose server documents none of the extras.
    static let none = OpenAIChatServerTelemetry()

    /// The prefill report when it says something. A report holding only a prompt count — or
    /// nothing at all — carries no cache statement (`ServerPrefillReport.isEmpty`), and
    /// emitting it would make every request look like it had one.
    var statedPrefill: ServerPrefillReport? {
        serverPrefill.flatMap { $0.isEmpty ? nil : $0 }
    }

    var isEmpty: Bool {
        statedPrefill == nil && generationTokensPerSecond == nil && totalNs == nil
    }
}

/// Everything about a `/v1/chat/completions` request that belongs to the SERVER rather than to
/// the wire: how it is made ready, which wire its request rides, what its refusals mean, which
/// of its extra numbers are statements. `OpenAIChatStreamRunner` owns the rest.
///
/// No requirement has a default. A default here would be one server's answer handed to the
/// next — the shape of the defect this split exists to prevent: the loop this was lifted from
/// sent every mid-stream error through LM Studio's call-rejection classifier, which on a server
/// that never rejects a call would have turned a late `context_length_exceeded` into "your call
/// syntax is wrong".
nonisolated protocol OpenAIChatStreamPolicy: Sendable {
    var session: any NetworkSession { get }
    var tokenResolver: any LLMTokenResolver { get }

    /// The request is about to be served: open whatever census the server's client keeps.
    /// Called before anything can throw; paired with `requestEnded` on every exit.
    func requestBegan(config: LLMConfig) async
    func requestEnded(config: LLMConfig) async

    /// Make the server ready for `config.modelName`, optionally resolving `config` (for a server
    /// that chooses its own model when `config.modelName` is blank), or throw. Returns what this
    /// app did to the model's residency for this request when it did something (an explicit load).
    func prepareServer(config: inout LLMConfig) async throws -> ClientResidencyFacts?

    func chatRequest(
        config: LLMConfig, messages: [ChatMessage], tools: [ToolSchema]
    ) -> OpenAIChatWire.ChatCompletionRequest

    /// The error a non-2xx response becomes.
    func error(forHTTP failure: OpenAIChatHTTPFailure, config: LLMConfig) async -> Error

    /// Returns a replacement config for a single transparent retry after a non-2xx HTTP response
    /// (on Splash, `404 model_not_found` after a server restart when `allowsServedModelFallback`
    /// is enabled), or `nil` to surface `mappedError`. Called at most once per `stream` invocation.
    func fallbackConfig(
        afterHTTP failure: OpenAIChatHTTPFailure,
        mappedError: Error,
        config: LLMConfig
    ) -> LLMConfig?

    /// The error a `data: {"error": …}` frame becomes. `sawGeneration` — whether any content,
    /// reasoning or call piece had streamed before it.
    func error(
        forStreamFrame detail: OpenAIChatWire.ErrorDetail,
        sawGeneration: Bool, toolsDeclared: Bool, config: LLMConfig
    ) async -> Error

    /// Which of the stream's extra numbers this server's client stands behind.
    func telemetry(from facts: OpenAIChatTerminalFacts) -> OpenAIChatServerTelemetry
}

// MARK: - Runner

/// The one HTTP + SSE + logging loop for `POST /v1/chat/completions`, shared by every client
/// of that shape (`OpenAICompatLMStudioClient`, `SplashClient`). It owns the wire: the URL, the
/// bearer, the body, the chunk parser, the event stream, the request/response log records.
/// The `OpenAIChatStreamPolicy` it is handed owns the server.
nonisolated enum OpenAIChatStreamRunner {

    static func stream(
        policy: any OpenAIChatStreamPolicy,
        config: LLMConfig,
        messages: [ChatMessage],
        tools: [ToolSchema],
        logger: NetworkLogger?,
        stepID: String?,
        roleName: String?
    ) -> AsyncThrowingStream<StreamEvent, Error> {
        AsyncThrowingStream { continuation in
            // Detached for the reason the sibling clients are: the caller is main-actor
            // code, and per-chunk decode belongs off it.
            let streamTask = Task.detached {
                var requestRecord: NetworkLogRecord?
                var startTime = Date()
                var capturedResidency: ClientResidencyFacts?
                // Declared outside the `do` so the interrupted record can carry them.
                var accumulatedContent = ""
                var accumulatedThinking = ""
                var accumulatedToolCalls: [StreamEvent.ToolCallDelta] = []
                let initialConfig = config
                var config = config
                await policy.requestBegan(config: initialConfig)
                defer {
                    Task { await policy.requestEnded(config: initialConfig) }
                }
                do {
                    guard let baseURL = URL(string: config.baseURLString) else {
                        throw LLMClientError.invalidBaseURL(config.baseURLString)
                    }

                    if let residency = try await policy.prepareServer(config: &config) {
                        capturedResidency = residency
                        continuation.yield(StreamEvent(clientResidency: residency))
                    }

                    var url = baseURL
                    for component in OpenAIChatWire.chatCompletionsPath {
                        url.append(path: component)
                    }

                    enum AttemptOutcome {
                        case opened(URLSession.AsyncBytes, HTTPURLResponse)
                        case failed(OpenAIChatHTTPFailure, Error, String?)
                    }

                    func sendAttempt(using config: LLMConfig) async throws -> AttemptOutcome {
                        var request = URLRequest(url: url)
                        request.httpMethod = "POST"
                        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                        request.applyLLMServerBearer(
                            baseURL: config.baseURLString, resolver: policy.tokenResolver)
                        request.timeoutInterval = config.requestTimeoutSeconds > 0
                            ? TimeInterval(config.requestTimeoutSeconds)
                            : TimeInterval(Int32.max)

                        let payload = policy.chatRequest(config: config, messages: messages, tools: tools)
                        let bodyData = try JSONCoderFactory.makeWireEncoder().encode(payload)
                        request.httpBody = bodyData

                        if let logger {
                            logger.noteProvenanceIfNeeded(config: config, stepID: stepID, roleName: roleName)
                            requestRecord = NetworkLogger.createRequestRecord(
                                url: url, method: "POST", body: bodyData,
                                stepID: stepID, roleName: roleName)
                            logger.append(requestRecord!)
                        }

                        try Task.checkCancellation()

                        startTime = Date()
                        let (attemptBytes, response) = try await policy.session.sessionBytes(for: request)
                        guard let attemptHTTP = response as? HTTPURLResponse else {
                            throw LLMClientError.missingResponse
                        }
                        if (200..<300).contains(attemptHTTP.statusCode) {
                            return .opened(attemptBytes, attemptHTTP)
                        }

                        var errorBody = ""
                        for try await line in attemptBytes.lines {
                            errorBody += line + "\n"
                            if errorBody.utf8.count > 500 { break }
                        }
                        let body = errorBody.isEmpty
                            ? nil
                            : errorBody.trimmingCharacters(in: .whitespacesAndNewlines)
                        let failure = OpenAIChatHTTPFailure(
                            status: attemptHTTP.statusCode, body: body,
                            retryAfterSeconds: attemptHTTP.value(forHTTPHeaderField: "Retry-After")
                                .flatMap(Double.init))
                        let mappedError = await policy.error(forHTTP: failure, config: config)
                        try Task.checkCancellation()
                        return .failed(failure, mappedError, body)
                    }

                    func yieldResolvedModelIfChanged(for error: Error? = nil) {
                        guard config.modelName != initialConfig.modelName else { return }
                        if case .modelNotServed? = error as? LLMClientError { return }
                        continuation.yield(StreamEvent(resolvedModelName: config.modelName))
                    }

                    func logHTTPFailure(
                        _ failure: OpenAIChatHTTPFailure, body: String?, error: Error
                    ) {
                        guard let logger, let reqRecord = requestRecord else { return }
                        let durationMs = Date().timeIntervalSince(startTime) * 1000
                        logger.append(NetworkLogger.createResponseRecord(
                            for: reqRecord,
                            statusCode: failure.status,
                            durationMs: durationMs,
                            body: body,
                            error: error
                        ))
                        requestRecord = nil
                    }

                    let bytes: URLSession.AsyncBytes
                    let http: HTTPURLResponse
                    switch try await sendAttempt(using: config) {
                    case .opened(let openedBytes, let openedHTTP):
                        bytes = openedBytes
                        http = openedHTTP
                    case .failed(let failure, let mappedError, let body):
                        // Strictly close this attempt's requestRecord with the real HTTP status
                        // (400, 404, 503, …) and error body before either throwing or retrying —
                        // otherwise the catch arm logs a synthetic `statusCode: 0` (rule #331).
                        logHTTPFailure(failure, body: body, error: mappedError)
                        guard let retryConfig = policy.fallbackConfig(
                            afterHTTP: failure, mappedError: mappedError, config: config)
                        else {
                            yieldResolvedModelIfChanged(for: mappedError)
                            throw mappedError
                        }
                        try Task.checkCancellation()
                        config = retryConfig
                        switch try await sendAttempt(using: config) {
                        case .opened(let retryBytes, let retryHTTP):
                            bytes = retryBytes
                            http = retryHTTP
                        case .failed(let retryFailure, let retryError, let retryBody):
                            logHTTPFailure(retryFailure, body: retryBody, error: retryError)
                            yieldResolvedModelIfChanged(for: retryError)
                            throw retryError
                        }
                    }

                    yieldResolvedModelIfChanged()

                    var capturedUsage: TokenUsage?
                    var capturedReasoningTokens: Int?
                    var capturedFinishReason: String?
                    var facts = OpenAIChatTerminalFacts()
                    var parser = OpenAIChatChunkParser()

                    /// Applies one parsed event; returns the error frame when the event is one,
                    /// for the caller to hand to the policy (whose answer may need the network).
                    func handle(_ event: OpenAIChatChunkParser.ParsedEvent) -> OpenAIChatWire.ErrorDetail? {
                        switch event {
                        case .contentDelta(let content):
                            accumulatedContent += content
                            continuation.yield(StreamEvent(contentDelta: content))
                        case .thinkingDelta(let thinking):
                            accumulatedThinking += thinking
                            continuation.yield(StreamEvent(thinkingDelta: thinking))
                        case .toolCallDeltas(let calls):
                            accumulatedToolCalls += calls
                            continuation.yield(StreamEvent(toolCallDeltas: calls))
                        case .finish(let reason):
                            capturedFinishReason = reason
                        case .usage(let usage, let reasoningTokens, let cachedPromptTokens, let cacheStatement):
                            capturedUsage = usage
                            capturedReasoningTokens = reasoningTokens
                            facts.promptTokens = usage.inputTokens
                            facts.cachedPromptTokens = cachedPromptTokens
                            facts.cacheStatement = cacheStatement
                        case .timings(let predictedPerSecond):
                            facts.predictedPerSecond = predictedPerSecond
                        case .serverWallMs(let wallMs):
                            facts.serverWallMs = wallMs
                        case .error(let detail):
                            return detail
                        case .done:
                            break
                        }
                        return nil
                    }

                    func refusal(_ detail: OpenAIChatWire.ErrorDetail) async -> Error {
                        let sawGeneration = !accumulatedContent.isEmpty
                            || !accumulatedThinking.isEmpty || !accumulatedToolCalls.isEmpty
                        return await policy.error(
                            forStreamFrame: detail, sawGeneration: sawGeneration,
                            toolsDeclared: !tools.isEmpty, config: config)
                    }

                    for try await line in bytes.lines {
                        try Task.checkCancellation()
                        for event in parser.parse(line: line) {
                            if let frame = handle(event) { throw await refusal(frame) }
                        }
                    }
                    for event in parser.finalize() {
                        if let frame = handle(event) { throw await refusal(frame) }
                    }

                    // Terminal event: usage, how the server stopped, what it attributed to
                    // reasoning, and whichever of its extra numbers its client vouches for.
                    // `tokenUsage.inputTokens` carries the prompt count the truncation detector
                    // reads on a server that vouches for nothing else.
                    let telemetry = policy.telemetry(from: facts)
                    if capturedUsage != nil || capturedFinishReason != nil
                        || capturedReasoningTokens != nil || !telemetry.isEmpty {
                        continuation.yield(StreamEvent(
                            tokenUsage: capturedUsage,
                            serverPrefill: telemetry.statedPrefill,
                            serverGenerationTokensPerSecond: telemetry.generationTokensPerSecond,
                            serverReasoningOutputTokens: capturedReasoningTokens,
                            serverTotalNs: telemetry.totalNs,
                            serverDoneReason: capturedFinishReason))
                    }

                    if let logger, let reqRecord = requestRecord {
                        let durationMs = Date().timeIntervalSince(startTime) * 1000
                        let responseRecord = NetworkLogger.createResponseRecord(
                            for: reqRecord,
                            statusCode: http.statusCode,
                            durationMs: durationMs,
                            body: NetworkLogger.streamedBodyText(
                                thinking: accumulatedThinking, content: accumulatedContent,
                                toolCalls: Self.coalesce(accumulatedToolCalls)),
                            error: nil,
                            inputTokens: capturedUsage?.inputTokens,
                            outputTokens: capturedUsage?.outputTokens,
                            serverPrefill: telemetry.statedPrefill,
                            clientResidency: capturedResidency,
                            doneReason: capturedFinishReason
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
                                toolCalls: Self.coalesce(accumulatedToolCalls)),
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

    /// The streamed pieces folded into whole calls, for the log line only — the same fold
    /// `ToolCallAccumulator` performs for the caller.
    static func coalesce(_ deltas: [StreamEvent.ToolCallDelta]) -> [StreamEvent.ToolCallDelta] {
        var accumulator = ToolCallAccumulator()
        accumulator.absorb(deltas)
        return accumulator.finalize().enumerated().map { offset, call in
            StreamEvent.ToolCallDelta(
                index: offset, id: call.providerID, name: call.name, argumentsDelta: call.argumentsJSON)
        }
    }
}
