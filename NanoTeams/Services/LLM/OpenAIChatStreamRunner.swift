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
/// No behavioral requirement has a default. A default answer would hand one server's policy to
/// the next — the shape of the defect this split exists to prevent: the loop this was lifted from
/// sent every mid-stream error through LM Studio's call-rejection classifier, which on a server
/// that never rejects a call would have turned a late `context_length_exceeded` into "your call
/// syntax is wrong". `chatRequest` alone forwards to each conforming type's mandatory
/// `static func buildRequest(...)`.
nonisolated protocol OpenAIChatStreamPolicy: Sendable {
    var session: any NetworkSession { get }
    var tokenResolver: any LLMTokenResolver { get }

    static func buildRequest(
        config: LLMConfig, messages: [ChatMessage], tools: [ToolSchema]
    ) -> OpenAIChatWire.ChatCompletionRequest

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

nonisolated extension OpenAIChatStreamPolicy {
    func chatRequest(
        config: LLMConfig, messages: [ChatMessage], tools: [ToolSchema]
    ) -> OpenAIChatWire.ChatCompletionRequest {
        Self.buildRequest(config: config, messages: messages, tools: tools)
    }
}

nonisolated extension LLMClient where Self: OpenAIChatStreamPolicy {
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
}

// MARK: - Runner

/// The one HTTP + SSE + logging loop for `POST /v1/chat/completions`, shared by every client
/// of that shape (`OpenAICompatLMStudioClient`, `SplashClient`). It owns the wire: the URL, the
/// bearer, the body, the chunk parser, the event stream, the request/response log records.
/// The `OpenAIChatStreamPolicy` it is handed owns the server.
nonisolated enum OpenAIChatStreamRunner {

    private enum AttemptOutcome {
        case opened(URLSession.AsyncBytes, HTTPURLResponse)
        case failed(OpenAIChatHTTPFailure, Error, String?)
    }

    private struct StreamAccumulator {
        var content = ""
        var thinking = ""
        var toolCalls: [StreamEvent.ToolCallDelta] = []
        var usage: TokenUsage?
        var reasoningTokens: Int?
        var finishReason: String?
        var facts = OpenAIChatTerminalFacts()

        mutating func apply(
            _ event: OpenAIChatChunkParser.ParsedEvent,
            continuation: AsyncThrowingStream<StreamEvent, Error>.Continuation
        ) -> OpenAIChatWire.ErrorDetail? {
            switch event {
            case .contentDelta(let delta):
                content += delta
                continuation.yield(StreamEvent(contentDelta: delta))
            case .thinkingDelta(let delta):
                thinking += delta
                continuation.yield(StreamEvent(thinkingDelta: delta))
            case .toolCallDeltas(let calls):
                toolCalls += calls
                continuation.yield(StreamEvent(toolCallDeltas: calls))
            case .error(let detail):
                return detail
            default:
                applyMetadata(event)
            }
            return nil
        }

        private mutating func applyMetadata(_ event: OpenAIChatChunkParser.ParsedEvent) {
            switch event {
            case .finish(let reason):
                finishReason = reason
            case .usage(let eventUsage, let eventReasoning, let cachedPromptTokens, let cacheStatement):
                usage = eventUsage
                reasoningTokens = eventReasoning
                facts.promptTokens = eventUsage.inputTokens
                facts.cachedPromptTokens = cachedPromptTokens
                facts.cacheStatement = cacheStatement
            case .timings(let predictedPerSecond):
                facts.predictedPerSecond = predictedPerSecond
            case .serverWallMs(let wallMs):
                facts.serverWallMs = wallMs
            case .contentDelta, .thinkingDelta, .toolCallDeltas, .error, .done:
                break
            }
        }

        var sawGeneration: Bool {
            !content.isEmpty || !thinking.isEmpty || !toolCalls.isEmpty
        }

        func hasTerminalEvent(telemetry: OpenAIChatServerTelemetry) -> Bool {
            usage != nil || finishReason != nil || reasoningTokens != nil || !telemetry.isEmpty
        }
    }

    private struct StreamContext {
        let policy: any OpenAIChatStreamPolicy
        let initialConfig: LLMConfig
        let messages: [ChatMessage]
        let tools: [ToolSchema]
        let logger: NetworkLogger?
        let stepID: String?
        let roleName: String?
        let continuation: AsyncThrowingStream<StreamEvent, Error>.Continuation
    }

    static func stream(
        policy: any OpenAIChatStreamPolicy,
        config: LLMConfig,
        messages: [ChatMessage],
        tools: [ToolSchema],
        logger: NetworkLogger?,
        stepID: String?,
        roleName: String?
    ) -> AsyncThrowingStream<StreamEvent, Error> {
        return LLMHTTP.detachedStream { continuation in
            let context = StreamContext(
                policy: policy, initialConfig: config, messages: messages, tools: tools,
                logger: logger, stepID: stepID, roleName: roleName, continuation: continuation)
            await runStream(context: context)
        }
    }

    private static func runStream(context: StreamContext) async {
        var requestRecord: NetworkLogRecord?
        var startTime = Date()
        var capturedResidency: ClientResidencyFacts?
        var accumulator = StreamAccumulator()
        var config = context.initialConfig
        await context.policy.requestBegan(config: context.initialConfig)
        defer { Task { await context.policy.requestEnded(config: context.initialConfig) } }
        do {
            guard let baseURL = URL(string: config.baseURLString) else {
                throw LLMClientError.invalidBaseURL(config.baseURLString)
            }
            if let residency = try await context.policy.prepareServer(config: &config) {
                capturedResidency = residency
                context.continuation.yield(StreamEvent(clientResidency: residency))
            }
            let url = OpenAIChatWire.chatCompletionsPath.reduce(baseURL) { $0.appending(path: $1) }
            let (bytes, http) = try await openStreamWithFallback(
                url: url, context: context, config: &config,
                requestRecord: &requestRecord, startTime: &startTime)
            yieldResolvedModelIfChanged(config: config, context: context)
            try await consumeChunks(
                bytes: bytes, config: config, context: context, into: &accumulator)
            finishStream(
                accumulator: accumulator, residency: capturedResidency,
                statusCode: http.statusCode, requestRecord: requestRecord,
                startTime: startTime, context: context)
        } catch {
            LLMHTTP.logStreamError(
                logger: context.logger, requestRecord: requestRecord, startTime: startTime,
                thinking: accumulator.thinking, content: accumulator.content,
                toolCalls: Self.coalesce(accumulator.toolCalls), error: error)
            context.continuation.finish(throwing: error)
        }
    }

    private static func openStreamWithFallback(
        url: URL,
        context: StreamContext,
        config: inout LLMConfig,
        allowFallback: Bool = true,
        requestRecord: inout NetworkLogRecord?,
        startTime: inout Date
    ) async throws -> (URLSession.AsyncBytes, HTTPURLResponse) {
        switch try await sendAttempt(
            url: url, context: context, config: config,
            requestRecord: &requestRecord, startTime: &startTime)
        {
        case .opened(let bytes, let http):
            return (bytes, http)
        case .failed(let failure, let mappedError, let body):
            logHTTPFailure(
                failure, body: body, error: mappedError,
                context: context, requestRecord: &requestRecord, startTime: startTime)
            guard allowFallback,
                  let retryConfig = context.policy.fallbackConfig(
                      afterHTTP: failure, mappedError: mappedError, config: config)
            else {
                yieldResolvedModelIfChanged(config: config, context: context, for: mappedError)
                throw mappedError
            }
            try Task.checkCancellation()
            config = retryConfig
            return try await openStreamWithFallback(
                url: url, context: context, config: &config, allowFallback: false,
                requestRecord: &requestRecord, startTime: &startTime)
        }
    }

    private static func sendAttempt(
        url: URL,
        context: StreamContext,
        config: LLMConfig,
        requestRecord: inout NetworkLogRecord?,
        startTime: inout Date
    ) async throws -> AttemptOutcome {
        let payload = context.policy.chatRequest(config: config, messages: context.messages, tools: context.tools)
        let prepared = try LLMHTTP.prepareLoggedStreamPost(
            url: url, payload: payload, config: config,
            tokenResolver: context.policy.tokenResolver, logger: context.logger,
            stepID: context.stepID, roleName: context.roleName)
        requestRecord = prepared.requestRecord
        try Task.checkCancellation()

        startTime = Date()
        let (attemptBytes, response) = try await context.policy.session.sessionBytes(for: prepared.request)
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
        let body = errorBody.isEmpty ? nil : errorBody.trimmingCharacters(in: .whitespacesAndNewlines)
        let failure = OpenAIChatHTTPFailure(
            status: attemptHTTP.statusCode, body: body,
            retryAfterSeconds: attemptHTTP.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init))
        let mappedError = await context.policy.error(forHTTP: failure, config: config)
        try Task.checkCancellation()
        return .failed(failure, mappedError, body)
    }

    private static func yieldResolvedModelIfChanged(
        config: LLMConfig, context: StreamContext, for error: Error? = nil
    ) {
        guard config.modelName != context.initialConfig.modelName else { return }
        if case .modelNotServed? = error as? LLMClientError { return }
        context.continuation.yield(StreamEvent(resolvedModelName: config.modelName))
    }

    private static func logHTTPFailure(
        _ failure: OpenAIChatHTTPFailure,
        body: String?,
        error: Error,
        context: StreamContext,
        requestRecord: inout NetworkLogRecord?,
        startTime: Date
    ) {
        guard let logger = context.logger, let requestEntry = requestRecord else { return }
        let durationMs = Date().timeIntervalSince(startTime) * 1000
        logger.append(NetworkLogger.createResponseRecord(
            for: requestEntry, statusCode: failure.status,
            durationMs: durationMs, body: body, error: error))
        requestRecord = nil
    }

    private static func consumeChunks(
        bytes: URLSession.AsyncBytes,
        config: LLMConfig,
        context: StreamContext,
        into accumulator: inout StreamAccumulator
    ) async throws {
        var parser = OpenAIChatChunkParser()
        for try await line in bytes.lines {
            try Task.checkCancellation()
            try await applyEvents(
                parser.parse(line: line), config: config, context: context, into: &accumulator)
        }
        try await applyEvents(
            parser.finalize(), config: config, context: context, into: &accumulator)
    }

    private static func applyEvents(
        _ events: [OpenAIChatChunkParser.ParsedEvent],
        config: LLMConfig,
        context: StreamContext,
        into accumulator: inout StreamAccumulator
    ) async throws {
        for event in events {
            if let frame = accumulator.apply(event, continuation: context.continuation) {
                throw await context.policy.error(
                    forStreamFrame: frame, sawGeneration: accumulator.sawGeneration,
                    toolsDeclared: !context.tools.isEmpty, config: config)
            }
        }
    }

    private static func finishStream(
        accumulator: StreamAccumulator,
        residency: ClientResidencyFacts?,
        statusCode: Int,
        requestRecord: NetworkLogRecord?,
        startTime: Date,
        context: StreamContext
    ) {
        let telemetry = context.policy.telemetry(from: accumulator.facts)
        if accumulator.hasTerminalEvent(telemetry: telemetry) {
            context.continuation.yield(StreamEvent(
                tokenUsage: accumulator.usage,
                serverPrefill: telemetry.statedPrefill,
                serverGenerationTokensPerSecond: telemetry.generationTokensPerSecond,
                serverReasoningOutputTokens: accumulator.reasoningTokens,
                serverTotalNs: telemetry.totalNs,
                serverDoneReason: accumulator.finishReason))
        }
        LLMHTTP.finishLoggedStream(
            logger: context.logger, requestRecord: requestRecord, startTime: startTime,
            statusCode: statusCode, thinking: accumulator.thinking, content: accumulator.content,
            toolCalls: Self.coalesce(accumulator.toolCalls), usage: accumulator.usage,
            serverPrefill: telemetry.statedPrefill, clientResidency: residency,
            doneReason: accumulator.finishReason, continuation: context.continuation)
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
