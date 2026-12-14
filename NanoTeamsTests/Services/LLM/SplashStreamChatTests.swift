import XCTest

@testable import NanoTeams

/// End-to-end `SplashClient.streamChat` over REAL `URLSession.AsyncBytes` (the data-URL replay
/// the sibling stream tests use), on streams RECORDED from Splash 1.7.4 on 2026-11-29
/// (`unsloth/Qwen3.6-35B-A3B-GGUF:UD-Q4_K_M`, trimmed): the request on both wires, the terminal
/// telemetry Splash's client vouches for, and every way the server refuses.
final class SplashStreamChatTests: XCTestCase {

    static let model = "unsloth/Qwen3.6-35B-A3B-GGUF:UD-Q4_K_M"
    static let base = "http://127.0.0.1:8000"

    private final class RoutingSession: NetworkSession, @unchecked Sendable {
        var dataRoutes: [String: (status: Int, body: String)] = [:]
        var dataTransportError: Error?
        var onDataRequest: (@Sendable () async throws -> Void)?
        var chatPayload = ""
        var chatStatus = 200
        var chatHeaders: [String: String]?
        var chatQueue: [(status: Int, payload: String, headers: [String: String]?)] = []
        private(set) var dataRequests: [URLRequest] = []
        private(set) var chatRequests: [URLRequest] = []

        func sessionData(for request: URLRequest) async throws -> (Data, URLResponse) {
            dataRequests.append(request)
            if let onDataRequest { try await onDataRequest() }
            if let dataTransportError { throw dataTransportError }
            let route = dataRoutes[request.url?.path ?? ""] ?? (status: 404, body: #"{"error":{"message":"not found","type":"invalid_request_error","code":"not_found"}}"#)
            return (Data(route.body.utf8), HTTPURLResponse(
                url: request.url!, statusCode: route.status, httpVersion: nil, headerFields: nil)!)
        }

        func sessionBytes(for request: URLRequest) async throws -> (URLSession.AsyncBytes, URLResponse) {
            chatRequests.append(request)
            let next = chatQueue.isEmpty
                ? (status: chatStatus, payload: chatPayload, headers: chatHeaders)
                : chatQueue.removeFirst()
            let dataURL = URL(string: "data:text/event-stream;base64," + Data(next.payload.utf8).base64EncodedString())!
            let (bytes, _) = try await URLSession.shared.bytes(from: dataURL)
            return (bytes, HTTPURLResponse(
                url: request.url!, statusCode: next.status, httpVersion: nil, headerFields: next.headers)!)
        }
    }

    private var session: RoutingSession!

    override func setUp() {
        super.setUp()
        session = RoutingSession()
        session.dataRoutes["/v1/models"] = (200, Self.modelsBody(served: Self.model))
    }

    override func tearDown() {
        session = nil
        super.tearDown()
    }

    static func modelsBody(served: String, owner: String = "splash") -> String {
        #"{"object":"list","data":[{"id":"\#(served)","object":"model","created":0,"owned_by":"\#(owner)","max_model_len":131072,"context_length":131072,"vision":true,"input_modalities":["text","image","pdf"],"reasoning":{"thinks":true,"efforts":[],"default":null}}],"models":[{"name":"\#(served)","description":"Splash resident model","release_date":""}]}"#
    }

    private let readFile = ToolSchema(
        name: ToolNames.readFile, description: "Read a file",
        parameters: .object(properties: ["path": JSONSchema.string("Path")], required: ["path"]))

    private func client(tokens: [String: String] = [:]) -> SplashClient {
        SplashClient(session: session, tokenResolver: StubLLMTokenResolver(tokens))
    }

    private func config(
        model: String = SplashStreamChatTests.model,
        mode: ToolCallingMode = .native,
        allowsServedModelFallback: Bool = true
    ) -> LLMConfig {
        LLMConfig(
            provider: .splash, baseURLString: Self.base, modelName: model,
            toolCallingMode: mode, allowsServedModelFallback: allowsServedModelFallback)
    }

    private struct Collected {
        var content = ""
        var thinking = ""
        var calls: [StreamEvent.ToolCallDelta] = []
        var terminal: StreamEvent?
        var residency: ClientResidencyFacts?
        var resolvedModelNames: [String] = []
        var error: Error?
    }

    private func drain(
        _ client: SplashClient, config: LLMConfig,
        messages: [ChatMessage] = [ChatMessage(role: .user, content: "Read README.md and Package.swift.")],
        tools: [ToolSchema]? = nil, logger: NetworkLogger? = nil
    ) async -> Collected {
        var out = Collected()
        do {
            for try await event in client.streamChat(
                config: config, messages: messages, tools: tools ?? [readFile],
                logger: logger, stepID: "step", roleName: "Role")
            {
                out.content += event.contentDelta
                out.thinking += event.thinkingDelta
                out.calls += event.toolCallDeltas
                if event.tokenUsage != nil || event.serverDoneReason != nil { out.terminal = event }
                if let residency = event.clientResidency { out.residency = residency }
                if let resolved = event.resolvedModelName { out.resolvedModelNames.append(resolved) }
            }
        } catch {
            out.error = error
        }
        return out
    }

    private func body(_ index: Int = 0) throws -> String {
        String(decoding: try XCTUnwrap(session.chatRequests[index].httpBody), as: UTF8.self)
    }

    private static let head = #"{"id":"chatcmpl-022816d0","object":"chat.completion.chunk","created":1795990312,"model":"unsloth/Qwen3.6-35B-A3B-GGUF:UD-Q4_K_M","#

    /// Two parallel calls after a stretch of reasoning. Recorded; reasoning shortened.
    private static let toolCallStream = """
    data: \(head)"choices":[{"index":0,"delta":{"role":"assistant","content":""},"finish_reason":null}]}
    
    data: \(head)"choices":[{"index":0,"delta":{"reasoning_content":"Let's call"},"finish_reason":null}]}
    
    data: \(head)"choices":[{"index":0,"delta":{"reasoning_content":" the tool."},"finish_reason":null}]}
    
    data: \(head)"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"call_022816d0_0","type":"function","function":{"name":"read_file"}}]},"finish_reason":null}]}
    
    data: \(head)"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"function":{"arguments":"{"}}]},"finish_reason":null}]}
    
    data: \(head)"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"function":{"arguments":"\\"path\\":\\"README.md\\"}"}}]},"finish_reason":null}]}
    
    data: \(head)"choices":[{"index":0,"delta":{"tool_calls":[{"index":1,"id":"call_022816d0_1","type":"function","function":{"name":"read_file"}}]},"finish_reason":null}]}
    
    data: \(head)"choices":[{"index":0,"delta":{"tool_calls":[{"index":1,"function":{"arguments":"{\\"path\\":\\"Package.swift\\"}"}}]},"finish_reason":null}]}
    
    data: \(head)"choices":[{"index":0,"delta":{},"finish_reason":"tool_calls"}],"timings":{"prompt_n":344,"prompt_ms":155.52,"prompt_per_second":2211.9,"predicted_n":160,"predicted_ms":1062.767,"predicted_per_second":149.60946284557198,"cache_n":0,"draft_n":339,"draft_n_accepted":117}}
    
    data: \(head)"choices":[],"usage":{"prompt_tokens":344,"completion_tokens":160,"total_tokens":504,"prompt_tokens_details":{"cached_tokens":0,"prefix_tokens":0,"state_source":null,"lost_state":false,"reuse_end":"nothing_matched","reuse_end_tokens":0},"completion_tokens_details":{"reasoning_tokens":106}},"metrics":{"prefill":{"tokens":344},"decode":{"tokens":159},"request_latency":{"start_to_first_token_ms":155.52,"first_token_to_done_ms":1062.767,"wall_ms":1218.47,"ttft_ms":155.7,"queue_to_start_ms":0.18,"stream_tokens_per_second":149.6},"cache":{"status":"miss","matched_tokens":0,"deduplicated_tokens":0,"lane":0}}}
    
    data: [DONE]
    
    """

    /// The continuation of that turn: a warm cache.
    private static let continuationStream = """
    data: \(head)"choices":[{"index":0,"delta":{"role":"assistant","content":""},"finish_reason":null}]}
    
    data: \(head)"choices":[{"index":0,"delta":{"content":"The README describes a tiny demo."},"finish_reason":null}]}
    
    data: \(head)"choices":[{"index":0,"delta":{},"finish_reason":"stop"}],"timings":{"prompt_n":719,"prompt_ms":86.816,"predicted_n":12,"predicted_ms":90.1,"predicted_per_second":133.2,"cache_n":640}}
    
    data: \(head)"choices":[],"usage":{"prompt_tokens":719,"completion_tokens":12,"total_tokens":731,"prompt_tokens_details":{"cached_tokens":640,"prefix_tokens":672,"state_source":"memory","lost_state":false,"reuse_end":"kv_without_state","reuse_end_tokens":32},"completion_tokens_details":{"reasoning_tokens":0}},"metrics":{"request_latency":{"wall_ms":190.4},"cache":{"status":"hit","matched_tokens":640,"deduplicated_tokens":32,"lane":0}}}
    
    data: [DONE]
    
    """

    // MARK: - The request

    func testNativeRequest_carriesTheCatalog_andGoesToChatCompletions() async throws {
        session.chatPayload = Self.toolCallStream
        let out = await drain(client(), config: config(mode: .native))
        XCTAssertNil(out.error)

        let request = try XCTUnwrap(session.chatRequests.first)
        XCTAssertEqual(request.url?.absoluteString, "http://127.0.0.1:8000/v1/chat/completions")
        XCTAssertEqual(request.httpMethod, "POST")
        let wire = try body()
        XCTAssertTrue(wire.contains(#""model":"unsloth/Qwen3.6-35B-A3B-GGUF:UD-Q4_K_M""#), "the configured name is sent, verbatim")
        XCTAssertTrue(wire.contains(#""tools":[{"function":{"description":"Read a file","name":"read_file""#), wire)
        XCTAssertTrue(wire.contains(#""stream_options":{"include_usage":true}"#))
        // Nothing the app does not send to any provider: no sampling, no reasoning control.
        for key in ["temperature", "top_p", "reasoning_effort", "enable_thinking", "max_tokens", "keep_alive", "tool_choice"] {
            XCTAssertFalse(wire.contains("\"\(key)\""), key)
        }
    }

    func testPromptTaughtRequest_teachesTheHouseProtocolInText_andSendsNoCatalog() async throws {
        session.chatPayload = Self.continuationStream
        _ = await drain(client(), config: config(mode: .promptTaught))
        let wire = try body()
        XCTAssertFalse(wire.contains(#""tools""#), wire)
        XCTAssertTrue(wire.contains("<|call|>"), "the Harmony block rides the system prompt")
        XCTAssertTrue(wire.contains("**read_file**"))
    }

    func testToolLessOneShot_underANativeConfig_isAPlainConversation() async throws {
        session.chatPayload = Self.continuationStream
        _ = await drain(
            client(), config: config(mode: .native),
            messages: [ChatMessage(role: .system, content: "Judge."), ChatMessage(role: .user, content: "ok?")], tools: [])
        XCTAssertEqual(
            try body(),
            #"{"messages":[{"content":"Judge.","role":"system"},{"content":"ok?","role":"user"}],"model":"unsloth/Qwen3.6-35B-A3B-GGUF:UD-Q4_K_M","stream":true,"stream_options":{"include_usage":true}}"#)
    }

    /// The continuation the cache hit was measured on: the assistant turn goes back as the
    /// model generated it — reasoning, calls, ids — and each result names its call.
    func testNativeReplay_sendsTheTurnBackAsGenerated() async throws {
        session.chatPayload = Self.continuationStream
        let turn = ChatMessage(
            role: .assistant, content: nil,
            toolCalls: [ChatToolCall(id: "call_022816d0_0", name: "read_file", argumentsJSON: #"{"path":"README.md"}"#)],
            reasoning: "Let's call the tool.")
        _ = await drain(client(), config: config(), messages: [
            ChatMessage(role: .user, content: "Read README.md"), turn,
            ChatMessage(role: .tool, content: "# Demo", toolCallID: "call_022816d0_0"),
        ])
        let wire = try body()
        XCTAssertTrue(wire.contains(#"{"content":"","reasoning_content":"Let's call the tool.","role":"assistant","tool_calls":[{"function":{"arguments":"{\"path\":\"README.md\"}","name":"read_file"},"id":"call_022816d0_0","type":"function"}]}"#), wire)
        XCTAssertTrue(wire.contains(##"{"content":"# Demo","role":"tool","tool_call_id":"call_022816d0_0"}"##), wire)
    }

    func testBearer_isSentWhenAKeyIsSaved_andOmittedOtherwise() async throws {
        session.chatPayload = Self.continuationStream
        _ = await drain(client(tokens: [Self.base: "sk-splash"]), config: config())
        _ = await drain(client(), config: config())
        XCTAssertEqual(session.chatRequests[0].value(forHTTPHeaderField: "Authorization"), "Bearer sk-splash")
        XCTAssertNil(session.chatRequests[1].value(forHTTPHeaderField: "Authorization"))
    }

    // MARK: - The stream

    func testRecordedToolCallStream_reasoningThenTwoParallelCalls() async throws {
        session.chatPayload = Self.toolCallStream
        let out = await drain(client(), config: config())
        XCTAssertNil(out.error)
        XCTAssertEqual(out.thinking, "Let's call the tool.")
        XCTAssertEqual(out.content, "")
        var accumulator = ToolCallAccumulator()
        accumulator.absorb(out.calls)
        let calls = accumulator.finalize()
        XCTAssertEqual(calls.map(\.name), ["read_file", "read_file"])
        XCTAssertEqual(calls.map(\.providerID), ["call_022816d0_0", "call_022816d0_1"])
        XCTAssertEqual(calls.map(\.argumentsJSON), [#"{"path":"README.md"}"#, #"{"path":"Package.swift"}"#])

        let terminal = try XCTUnwrap(out.terminal)
        XCTAssertEqual(terminal.tokenUsage, TokenUsage(inputTokens: 344, outputTokens: 160))
        XCTAssertEqual(terminal.serverDoneReason, "tool_calls")
        XCTAssertEqual(terminal.serverReasoningOutputTokens, 106)
        XCTAssertNil(out.residency, "Splash's client loads nothing")
    }

    /// A cold request is reported with an explicit zero — a statement, vouched for.
    func testTelemetry_coldRequest_reportsZeroReuse_asACompleteAccount() async throws {
        session.chatPayload = Self.toolCallStream
        let drained = await drain(client(), config: config())
        let terminal = try XCTUnwrap(drained.terminal)
        XCTAssertEqual(
            terminal.serverPrefill,
            ServerPrefillReport(
                promptTokens: 344, cachedPromptTokens: 0, cacheAccountingIsComplete: true,
                cacheStatement: ServerCacheStatement(lostState: false, reuseEnd: "nothing_matched")))
        XCTAssertEqual(terminal.serverGenerationTokensPerSecond, 149.60946284557198)
        XCTAssertEqual(terminal.serverTotalNs, 1_218_470_000)
        XCTAssertNil(terminal.serverPrefill?.prefillNs, "prompt_ms runs to the first token; it is not a prefill window")
        XCTAssertNil(terminal.serverPrefill?.modelLoadMs)
        XCTAssertNil(terminal.serverGenerationNs)
    }

    func testTelemetry_warmContinuation_reportsTheCachedCount() async throws {
        session.chatPayload = Self.continuationStream
        let out = await drain(client(), config: config())
        let terminal = try XCTUnwrap(out.terminal)
        XCTAssertEqual(out.content, "The README describes a tiny demo.")
        XCTAssertEqual(terminal.serverPrefill?.cachedPromptTokens, 640)
        XCTAssertEqual(terminal.serverPrefill?.promptTokens, 719)
        XCTAssertEqual(terminal.serverPrefill?.cachedFraction ?? 0, 640.0 / 719.0, accuracy: 1e-9)
        XCTAssertEqual(
            terminal.serverPrefill?.cacheStatement,
            ServerCacheStatement(lostState: false, reuseEnd: "kv_without_state"),
            "the server's own statement reaches the report beside the count")
        XCTAssertEqual(terminal.serverDoneReason, "stop")
    }

    func testFinishLength_reachesTheStepLoopsTruncationWord() async throws {
        session.chatPayload = """
        data: \(Self.head)"choices":[{"index":0,"delta":{"reasoning_content":"thinking"},"finish_reason":null}]}
        
        data: \(Self.head)"choices":[{"index":0,"delta":{},"finish_reason":"length"}]}
        
        data: \(Self.head)"choices":[],"usage":{"prompt_tokens":16,"completion_tokens":64,"prompt_tokens_details":{"cached_tokens":0}}}
        
        data: [DONE]
        
        """
        let drained = await drain(client(), config: config())
        let terminal = try XCTUnwrap(drained.terminal)
        XCTAssertEqual(terminal.serverDoneReason, StreamEvent.lengthDoneReason)
    }

    /// Before the engine admits a request Splash holds the connection open with SSE comments;
    /// after it, with empty deltas. Neither is an event.
    func testKeepAlives_ofBothKinds_areSilent() async {
        session.chatPayload = """
        : splash-keepalive
        
        : splash-keepalive
        
        data: \(Self.head)"choices":[{"index":0,"delta":{"role":"assistant","content":""},"finish_reason":null}]}
        
        data: \(Self.head)"choices":[{"index":0,"delta":{},"finish_reason":null}]}
        
        data: \(Self.head)"choices":[{"index":0,"delta":{"content":"Hi"},"finish_reason":null}]}
        
        data: \(Self.head)"choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}
        
        data: [DONE]
        
        """
        let out = await drain(client(), config: config())
        XCTAssertNil(out.error)
        XCTAssertEqual(out.content, "Hi")
        XCTAssertEqual(out.thinking, "")
    }

    /// A stream that ends without `data: [DONE]` — the server closed it — keeps what it carried:
    /// the content, the finish reason and the usage. Nothing is invented and nothing is thrown.
    func testStreamWithoutDone_endsClean_withWhatItCarried() async throws {
        session.chatPayload = """
        data: \(Self.head)"choices":[{"index":0,"delta":{"content":"Partial answer"},"finish_reason":null}]}
        
        data: \(Self.head)"choices":[{"index":0,"delta":{},"finish_reason":"stop"}],"timings":{"predicted_per_second":120.5}}
        
        data: \(Self.head)"choices":[],"usage":{"prompt_tokens":20,"completion_tokens":2,"prompt_tokens_details":{"cached_tokens":0}}}
        
        """
        let out = await drain(client(), config: config())
        XCTAssertNil(out.error)
        XCTAssertEqual(out.content, "Partial answer")
        let terminal = try XCTUnwrap(out.terminal)
        XCTAssertEqual(terminal.serverDoneReason, "stop")
        XCTAssertEqual(terminal.tokenUsage, TokenUsage(inputTokens: 20, outputTokens: 2))
        XCTAssertEqual(terminal.serverGenerationTokensPerSecond, 120.5)
    }

    // MARK: - Refusals before the stream

    func testBlankModel_autoSelectsTheServedModel_andSendsItsOwnName() async throws {
        session.chatPayload = Self.continuationStream
        for (index, blank) in ["", "   "].enumerated() {
            let out = await drain(client(), config: config(model: blank))
            XCTAssertNil(out.error)
            XCTAssertEqual(out.content, "The README describes a tiny demo.")
            XCTAssertEqual(out.resolvedModelNames, [Self.model])
            XCTAssertTrue(
                try body(index).contains(#""model":"unsloth/Qwen3.6-35B-A3B-GGUF:UD-Q4_K_M""#),
                "blank model resolves to the server's served name, never empty string")
        }
        XCTAssertEqual(session.chatRequests.count, 2)
        XCTAssertEqual(session.dataRequests.map { $0.url?.path }, ["/v1/models", "/v1/models"])
    }

    func testBlankModel_onForeignServer_isRefusedBeforeAnythingIsSent() async {
        session.dataRoutes["/v1/models"] = (200, Self.modelsBody(served: "llama", owner: "organization_owner"))
        let out = await drain(client(), config: config(model: ""))
        XCTAssertEqual(
            out.error as? LLMClientError,
            .providerError(LLMProvider.splash.notThisServerMessage(baseURL: Self.base)))
        XCTAssertTrue(session.chatRequests.isEmpty)
    }

    func testStaleModel_404_whenFallbackDisabled_becomesModelNotServed_withTheServedList() async {
        session.chatStatus = 404
        session.chatPayload = #"{"error":{"message":"model prism-ml/Ternary-Bonsai-2-27B-gguf:PQ2_0 not found","type":"invalid_request_error","code":"model_not_found"}}"#
        let out = await drain(
            client(),
            config: config(model: "prism-ml/Ternary-Bonsai-2-27B-gguf:PQ2_0", allowsServedModelFallback: false))
        let expected = ModelNotServed(
            provider: .splash, baseURLString: Self.base,
            requested: "prism-ml/Ternary-Bonsai-2-27B-gguf:PQ2_0", served: [Self.model])
        XCTAssertEqual(out.error as? LLMClientError, .modelNotServed(expected))
        XCTAssertEqual(
            (out.error as? LLMClientError)?.errorDescription,
            "Splash at http://127.0.0.1:8000 does not serve 'prism-ml/Ternary-Bonsai-2-27B-gguf:PQ2_0'. "
                + "It serves 'unsloth/Qwen3.6-35B-A3B-GGUF:UD-Q4_K_M' now.")
        XCTAssertFalse(LLMRetryPolicy.isRetryable(out.error!))
        XCTAssertEqual(session.chatRequests.count, 1)
        XCTAssertEqual(session.dataRequests.map { $0.url?.path }, ["/v1/models"])
    }

    func testStaleModel_404_retriesOnceWithServedModel_closesFirstRequestRecord_andYieldsResolvedModel() async throws {
        NetworkLogger._testResetProvenanceRegistry()
        let logURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("splash-retry-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: logURL) }

        let oldModel = "prism-ml/Ternary-Bonsai-2-27B-gguf:PQ2_0"
        let notFoundBody = #"{"error":{"message":"model \#(oldModel) not found","type":"invalid_request_error","code":"model_not_found"}}"#
        session.chatQueue = [
            (status: 404, payload: notFoundBody, headers: nil),
            (status: 200, payload: Self.continuationStream, headers: nil),
        ]

        let out = await drain(
            client(),
            config: config(model: oldModel),
            logger: NetworkLogger(logURL: logURL))

        XCTAssertNil(out.error)
        XCTAssertEqual(out.content, "The README describes a tiny demo.")
        XCTAssertEqual(out.resolvedModelNames, [Self.model])
        XCTAssertEqual(session.chatRequests.count, 2)
        XCTAssertEqual(session.dataRequests.map { $0.url?.path }, ["/v1/models"])
        XCTAssertTrue(try body(0).contains(#""model":"\#(oldModel)""#))
        XCTAssertTrue(try body(1).contains(#""model":"\#(Self.model)""#))

        // Rule #331: the first requestRecord must be closed by an error `.response` before the
        // retry's provenance and request records are appended.
        let records = try NetworkLogTestReading.strictRecords(at: logURL)
        XCTAssertEqual(
            records.map(\.direction),
            [.provenance, .request, .response, .provenance, .request, .response])
        XCTAssertEqual(records[2].correlationID, records[1].correlationID)
        XCTAssertEqual(records[2].statusCode, 404)
        XCTAssertNotNil(records[2].errorMessage)
        XCTAssertEqual(records[5].correlationID, records[4].correlationID)
        XCTAssertEqual(records[5].statusCode, 200)
        XCTAssertNil(records[5].errorMessage)
    }

    func testStaleModel_404_stopsAfterOneRetry_whenReplacementAlsoReturns404() async {
        let notFound = #"{"error":{"message":"model not found","type":"invalid_request_error","code":"model_not_found"}}"#
        session.chatStatus = 404
        session.chatPayload = notFound
        let out = await drain(client(), config: config(model: "org/old:Q4"))
        XCTAssertEqual(session.chatRequests.count, 2, "must retry at most once")
        XCTAssertTrue(out.resolvedModelNames.isEmpty, "must not claim replacement served when retry returned 404")
        XCTAssertEqual(
            out.error as? LLMClientError,
            .modelNotServed(ModelNotServed(
                provider: .splash, baseURLString: Self.base,
                requested: Self.model, served: [Self.model])))
    }

    func testStaleModel_404_yieldsResolvedModel_whenRetryReturnsNonModelNotFoundError() async {
        let notFound = #"{"error":{"message":"model not found","type":"invalid_request_error","code":"model_not_found"}}"#
        let overflow = #"{"error":{"message":"prompt exceeds the context window","type":"invalid_request_error","code":"context_length_exceeded"}}"#
        session.chatQueue = [
            (status: 404, payload: notFound, headers: nil),
            (status: 400, payload: overflow, headers: nil),
        ]
        let out = await drain(client(), config: config(model: "org/large:Q4"))
        XCTAssertEqual(out.resolvedModelNames, [Self.model])
        XCTAssertTrue(ContextOverflowClassifier.isContextOverflow(out.error!))

        // Blank model resolved via `prepareServer` also yields resolvedModelName on non-404 HTTP error.
        session.chatQueue = [(status: 400, payload: overflow, headers: nil)]
        let blankOut = await drain(client(), config: config(model: ""))
        XCTAssertEqual(blankOut.resolvedModelNames, [Self.model])
        XCTAssertTrue(ContextOverflowClassifier.isContextOverflow(blankOut.error!))
    }

    func testStaleModel_404_skipsLeadingBlankListingEntry_andRetriesWithFirstValidAlias() async throws {
        session.dataRoutes["/v1/models"] = (
            200,
            #"{"object":"list","data":[{"id":"   ","owned_by":"splash"},{"id":"local","owned_by":"splash","root":"org/m"}]}"#)
        let notFound = #"{"error":{"message":"model not found","type":"invalid_request_error","code":"model_not_found"}}"#
        session.chatQueue = [
            (status: 404, payload: notFound, headers: nil),
            (status: 200, payload: Self.continuationStream, headers: nil),
        ]
        let out = await drain(client(), config: config(model: "org/old:Q4"))
        XCTAssertNil(out.error)
        XCTAssertEqual(out.resolvedModelNames, ["local"])
        XCTAssertTrue(try body(1).contains(#""model":"local""#))
    }

    func testStaleModel_404_cancelledDuringModelsLookup_throwsCancellation_andClosesFirstRecordOnce() async throws {
        NetworkLogger._testResetProvenanceRegistry()
        let logURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("splash-cancel-404-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: logURL) }

        let entered = expectation(description: "entered /v1/models lookup")
        let gate = AsyncStream<Void>.makeStream()
        session.chatStatus = 404
        session.chatPayload = #"{"error":{"message":"model not found","type":"invalid_request_error","code":"model_not_found"}}"#
        session.onDataRequest = {
            entered.fulfill()
            for await _ in gate.stream { break }
            try Task.checkCancellation()
        }

        let logger = NetworkLogger(logURL: logURL)
        let stream = client().streamChat(
            config: config(model: "org/old:Q4"),
            messages: [ChatMessage(role: .user, content: "hi")],
            tools: [],
            logger: logger)
        let consumer = Task<Error?, Never> {
            do {
                for try await _ in stream {}
                return nil
            } catch {
                return error
            }
        }
        await fulfillment(of: [entered], timeout: 2)
        consumer.cancel()
        gate.continuation.finish()
        let thrown = await consumer.value
        XCTAssertTrue(thrown == nil || thrown is CancellationError, "must not surface .modelNotServed on cancel: \(String(describing: thrown))")
        XCTAssertEqual(session.chatRequests.count, 1, "cancelled 404 lookup must not emit a retry request")

        let deadline = Date().addingTimeInterval(2)
        var records: [NetworkLogRecord] = []
        while Date() < deadline {
            records = (try? NetworkLogTestReading.strictRecords(at: logURL)) ?? []
            if records.count >= 3 { break }
            try? await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(records.map(\.direction), [.provenance, .request, .response])
        XCTAssertEqual(records[2].correlationID, records[1].correlationID)
    }

    func testStaleModel_404_doesNotRetry_whenServerListsSameModelName() async {
        session.chatStatus = 404
        session.chatPayload = #"{"error":{"message":"model not found","type":"invalid_request_error","code":"model_not_found"}}"#
        let out = await drain(client(), config: config(model: Self.model))
        XCTAssertEqual(session.chatRequests.count, 1)
        XCTAssertEqual(
            out.error as? LLMClientError,
            .modelNotServed(ModelNotServed(
                provider: .splash, baseURLString: Self.base,
                requested: Self.model, served: [Self.model])))
    }

    /// A blank selection preserves `401`, `403`, retryable `503`, and transport failures from
    /// `GET /v1/models` instead of flattening them into "no model is selected".
    func testBlankModel_preservesAuthRefusalAndTransportErrors_andRefusesBlankWhenUnlistedOrDisabled() async {
        session.dataRoutes["/v1/models"] = (401, #"{"error":{"message":"invalid key","type":"invalid_request_error","code":"authentication_error"}}"#)
        let unauth = await drain(client(), config: config(model: ""))
        guard case .badHTTPStatus(401, _)? = unauth.error as? LLMClientError else {
            return XCTFail("expected 401 badHTTPStatus, got \(String(describing: unauth.error))")
        }

        session.dataRoutes["/v1/models"] = (403, #"{"error":{"message":"host not allowed","type":"invalid_request_error","code":"forbidden"}}"#)
        let forbidden = await drain(client(), config: config(model: ""))
        guard case .serverRefused(let r403)? = forbidden.error as? LLMClientError, r403.status == 403 else {
            return XCTFail("expected 403 serverRefused, got \(String(describing: forbidden.error))")
        }

        session.dataRoutes["/v1/models"] = (503, "down")
        let unavailable = await drain(client(), config: config(model: ""))
        guard case .serverRefused(let r503)? = unavailable.error as? LLMClientError, r503.status == 503 else {
            return XCTFail("expected 503 serverRefused, got \(String(describing: unavailable.error))")
        }
        XCTAssertTrue(LLMRetryPolicy.isRetryable(unavailable.error!))

        session.dataTransportError = URLError(.cannotConnectToHost)
        let transport = await drain(client(), config: config(model: ""))
        XCTAssertEqual((transport.error as? URLError)?.code, .cannotConnectToHost)
        session.dataTransportError = nil

        // A 200 Splash listing whose entry id is whitespace yields `servedModel == nil` → refused.
        session.dataRoutes["/v1/models"] = (200, #"{"object":"list","data":[{"id":"   ","owned_by":"splash"}]}"#)
        let emptyID = await drain(client(), config: config(model: ""))
        XCTAssertEqual(emptyID.error as? LLMClientError, .modelNotServed(ModelNotServed(
            provider: .splash, baseURLString: Self.base, requested: "", served: nil)))

        // With `allowsServedModelFallback == false`, a blank model is refused without querying `/v1/models`.
        let probesBefore = session.dataRequests.count
        let disabled = await drain(client(), config: config(model: "", allowsServedModelFallback: false))
        XCTAssertEqual(disabled.error as? LLMClientError, .modelNotServed(ModelNotServed(
            provider: .splash, baseURLString: Self.base, requested: "", served: nil)))
        XCTAssertEqual(session.dataRequests.count, probesBefore)
        XCTAssertTrue(session.chatRequests.isEmpty)
    }

    func testStaleModel_withAnUnreadableListing_saysSo() async {
        session.dataRoutes["/v1/models"] = (503, "down")
        session.chatStatus = 404
        session.chatPayload = #"{"error":{"message":"model old not found","type":"invalid_request_error","code":"model_not_found"}}"#
        let out = await drain(client(), config: config(model: "old"))
        XCTAssertEqual(out.error as? LLMClientError, .modelNotServed(ModelNotServed(
            provider: .splash, baseURLString: Self.base, requested: "old", served: nil)))
    }

    /// Another server answering on the address is not a list of what Splash serves.
    func testStaleModel_whenTheListingIsNotSplashs_isUnreadable() async {
        session.dataRoutes["/v1/models"] = (200, Self.modelsBody(served: "llama", owner: "organization_owner"))
        session.chatStatus = 404
        session.chatPayload = #"{"error":{"message":"model old not found","type":"invalid_request_error","code":"model_not_found"}}"#
        let out = await drain(client(), config: config(model: "old"))
        guard case .modelNotServed(let mismatch)? = out.error as? LLMClientError else { return XCTFail("\(String(describing: out.error))") }
        XCTAssertNil(mismatch.served)
    }

    func testOverflow400_isATypedOverflow_andNotRetried() async {
        session.chatStatus = 400
        session.chatPayload = #"{"error":{"message":"prompt exceeds the context window: 140000 tokens > 131071 maximum input tokens","type":"invalid_request_error","code":"context_length_exceeded"}}"#
        let out = await drain(client(), config: config())
        guard case .serverRefused(let refusal)? = out.error as? LLMClientError else { return XCTFail("\(String(describing: out.error))") }
        XCTAssertEqual(refusal.overflow, .contextWindow)
        XCTAssertEqual(refusal.status, 400)
        XCTAssertTrue(ContextOverflowClassifier.isContextOverflow(out.error!))
        XCTAssertFalse(LLMRetryPolicy.isRetryable(out.error!))
    }

    func testEngineRestart503_isRetried_afterTheServersWait() async {
        session.chatStatus = 503
        session.chatHeaders = ["Retry-After": "7"]
        session.chatPayload = #"{"error":{"message":"engine is restarting","type":"server_error","code":"engine_recovering"}}"#
        let out = await drain(client(), config: config())
        XCTAssertTrue(LLMRetryPolicy.isRetryable(out.error!))
        XCTAssertEqual(LLMRetryPolicy.delaySeconds(after: out.error!, default: 10), 7)
    }

    func test401_routesToTheSharedAuthMessage() async {
        session.chatStatus = 401
        session.chatPayload = #"{"error":{"message":"invalid or missing API key","type":"invalid_request_error","code":"authentication_error"}}"#
        let out = await drain(client(), config: config())
        guard case .badHTTPStatus(401, _)? = out.error as? LLMClientError else { return XCTFail("\(String(describing: out.error))") }
        XCTAssertEqual(
            (out.error as? LocalizedError)?.errorDescription,
            "Authentication required — add your API token in Settings → LLM. (HTTP 401)")
        XCTAssertFalse(LLMRetryPolicy.isRetryable(out.error!))
    }

    func testInvalidRequest400_isPermanent_withTheServersSentence() async {
        session.chatStatus = 400
        session.chatPayload = #"{"error":{"message":"duplicate tool name","type":"invalid_request_error","code":"invalid_request_error"}}"#
        let out = await drain(client(), config: config())
        XCTAssertFalse(LLMRetryPolicy.isRetryable(out.error!), "no poisoned chain exists here to recover from")
        XCTAssertEqual(
            (out.error as? LocalizedError)?.errorDescription,
            "The LLM server refused the request (HTTP 400, invalid_request_error): duplicate tool name")
    }

    func testUndecodable500Body_isRetried_withItsTextAsTheReason() async {
        session.chatStatus = 500
        session.chatPayload = "upstream exploded"
        let out = await drain(client(), config: config())
        XCTAssertTrue(LLMRetryPolicy.isRetryable(out.error!))
        XCTAssertEqual(
            (out.error as? LocalizedError)?.errorDescription,
            "The LLM server refused the request (HTTP 500): upstream exploded")
    }

    // MARK: - Refusals after the response has opened

    /// After the first keep-alive the 200 is out: the refusal is a frame, with no status.
    func testMidStreamMemoryOverflow_afterAKeepAlive_isStillAnOverflow() async {
        session.chatPayload = """
        : splash-keepalive
        
        data: {"error":{"message":"prompt does not fit in this server's memory: 90000 tokens > 60000 tokens it holds for this request now","type":"invalid_request_error","code":"context_length_exceeded"}}
        
        data: [DONE]
        
        """
        let out = await drain(client(), config: config())
        guard case .serverRefused(let refusal)? = out.error as? LLMClientError else { return XCTFail("\(String(describing: out.error))") }
        XCTAssertNil(refusal.status)
        XCTAssertEqual(refusal.overflow, .serverMemory)
        XCTAssertTrue(ContextOverflowClassifier.isContextOverflow(out.error!))
    }

    /// With tools declared and generation already streamed, LM Studio's policy would read any
    /// error frame as the model's call being rejected. Splash's never does.
    func testMidStreamEngineRestart_afterGeneration_isTheServersTrouble_notTheModelsCall() async {
        session.chatPayload = """
        data: \(Self.head)"choices":[{"index":0,"delta":{"reasoning_content":"weighing"},"finish_reason":null}]}
        
        data: \(Self.head)"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"call_0","type":"function","function":{"name":"read_file"}}]},"finish_reason":null}]}
        
        data: {"error":{"message":"engine is restarting","type":"server_error","code":"engine_recovering"}}
        
        data: [DONE]
        
        """
        let out = await drain(client(), config: config())
        XCTAssertEqual(out.thinking, "weighing")
        guard case .serverRefused(let refusal)? = out.error as? LLMClientError else { return XCTFail("\(String(describing: out.error))") }
        XCTAssertEqual(refusal.code, "engine_recovering")
        XCTAssertTrue(LLMRetryPolicy.isRetryable(out.error!))
        XCTAssertEqual(
            (out.error as? LocalizedError)?.errorDescription,
            "The LLM server ended the response with an error (engine_recovering): engine is restarting")
    }

    /// Content already streamed, then the server's frame: the person saw the partial answer, the
    /// step gets the refusal, and the log's error record keeps what had streamed.
    func testErrorFrame_afterPartialContent_yieldsTheContent_thenThrows_andLogsIt() async throws {
        let logURL = FileManager.default.temporaryDirectory.appendingPathComponent("splash-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: logURL) }
        session.chatPayload = """
        data: \(Self.head)"choices":[{"index":0,"delta":{"content":"The README "},"finish_reason":null}]}
        
        data: \(Self.head)"choices":[{"index":0,"delta":{"content":"describes"},"finish_reason":null}]}
        
        data: {"error":{"message":"server is shutting down","type":"server_error","code":"server_shutdown"}}
        
        data: [DONE]
        
        """
        let out = await drain(client(), config: config(), logger: NetworkLogger(logURL: logURL))
        XCTAssertEqual(out.content, "The README describes")
        guard case .serverRefused(let refusal)? = out.error as? LLMClientError else { return XCTFail("\(String(describing: out.error))") }
        XCTAssertEqual(refusal.code, "server_shutdown")
        XCTAssertNil(refusal.status)
        XCTAssertTrue(LLMRetryPolicy.isRetryable(out.error!))
        XCTAssertNil(out.terminal, "a refused response has no terminal event")

        let records = try NetworkLogTestReading.strictRecords(at: logURL)
        let response = try XCTUnwrap(records.last)
        XCTAssertEqual(response.direction, .response)
        XCTAssertEqual(response.statusCode, 0, "the error record, not a success")
        XCTAssertTrue(response.body?.contains("The README describes") ?? false, String(describing: response.body))
    }

    func testMidStreamModelNotFound_alsoNamesWhatIsServed() async {
        session.chatPayload = """
        data: {"error":{"message":"model old not found","type":"invalid_request_error","code":"model_not_found"}}
        
        """
        let out = await drain(client(), config: config(model: "old"))
        XCTAssertEqual(out.error as? LLMClientError, .modelNotServed(ModelNotServed(
            provider: .splash, baseURLString: Self.base, requested: "old", served: [Self.model])))
    }

    // MARK: - The log

    func testLog_recordsTheProviderAndTheCachedCount() async throws {
        let logURL = FileManager.default.temporaryDirectory.appendingPathComponent("splash-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: logURL) }
        session.chatPayload = Self.continuationStream
        _ = await drain(client(), config: config(), logger: NetworkLogger(logURL: logURL))

        let records = try NetworkLogTestReading.strictRecords(at: logURL)
        XCTAssertEqual(records.map(\.direction), [.provenance, .request, .response])
        // The provenance body is a JSON document carried as a STRING inside the record, so its
        // keys are escaped on disk — read it as the document it is.
        let provenanceBody = try XCTUnwrap(records.first?.body)
        let provenance = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(provenanceBody.utf8)) as? [String: Any], provenanceBody)
        XCTAssertEqual(provenance["provider"] as? String, "splash")
        XCTAssertEqual(provenance["toolCalling"] as? String, "native")
        XCTAssertEqual(provenance["model"] as? String, Self.model)
        let response = try XCTUnwrap(records.last)
        XCTAssertEqual(response.inputTokens, 719)
        XCTAssertEqual(response.cachedPromptTokens, 640)
        XCTAssertEqual(response.doneReason, "stop")
        XCTAssertNil(response.prefillMs)
        XCTAssertTrue(try XCTUnwrap(records.first { $0.direction == .request }).url.hasSuffix("/v1/chat/completions"))
    }
}
