import XCTest

@testable import NanoTeams

/// `OpenAIChatStreamRunner` against a FAKE policy: what the runner asks a server's client, in
/// what order, and what it does with each answer. The two real policies are exercised end to
/// end in `OpenAICompatStreamChatTests` and `SplashStreamChatTests`; here the questions
/// themselves are the subject, so a third server's client knows what it will be asked.
final class OpenAIChatStreamRunnerTests: XCTestCase {

    // MARK: - Doubles

    private final class BytesSession: NetworkSession, @unchecked Sendable {
        var payload = ""
        var status = 200
        var headers: [String: String]?
        /// Thrown by `sessionBytes` itself — the connection failed before any response.
        var transportError: Error?
        /// `sessionBytes` never answers: it sleeps until the request task is cancelled.
        var hangsUntilCancelled = false
        private(set) var requests: [URLRequest] = []

        func sessionData(for request: URLRequest) async throws -> (Data, URLResponse) {
            XCTFail("the runner issues no data request of its own")
            return (Data(), URLResponse())
        }

        func sessionBytes(for request: URLRequest) async throws -> (URLSession.AsyncBytes, URLResponse) {
            requests.append(request)
            if let transportError { throw transportError }
            if hangsUntilCancelled { try await Task.sleep(nanoseconds: 3_600_000_000_000) }
            let dataURL = URL(string: "data:text/event-stream;base64," + Data(payload.utf8).base64EncodedString())!
            let (bytes, _) = try await URLSession.shared.bytes(from: dataURL)
            return (bytes, HTTPURLResponse(
                url: request.url!, statusCode: status, httpVersion: nil, headerFields: headers)!)
        }
    }

    /// Everything the runner asked, in order.
    private actor Journal {
        private(set) var entries: [String] = []
        func note(_ entry: String) { entries.append(entry) }
    }

    private struct Marker: Error, Equatable {
        let what: String
    }

    private struct FakePolicy: OpenAIChatStreamPolicy {
        let session: any NetworkSession
        let tokenResolver: any LLMTokenResolver
        let journal: Journal
        var residency: ClientResidencyFacts?
        var prepareError: Marker?
        var vouchesForTelemetry = false
        /// The frame hook holds the stream until the request task is cancelled — the one
        /// suspension inside the SSE loop, so a consumer can cancel MID-stream deterministically.
        var holdsFrameUntilCancelled = false

        func requestBegan(config: LLMConfig) async { await journal.note("began \(config.modelName)") }
        func requestEnded(config: LLMConfig) async { await journal.note("ended \(config.modelName)") }

        func prepareServer(config: inout LLMConfig) async throws -> ClientResidencyFacts? {
            await journal.note("prepare")
            if let prepareError { throw prepareError }
            return residency
        }

        static func buildRequest(
            config: LLMConfig, messages: [ChatMessage], tools: [ToolSchema]
        ) -> OpenAIChatWire.ChatCompletionRequest {
            OpenAIChatWire.buildRequest(config: config, messages: messages, tools: tools, mode: .native)
        }

        func error(forHTTP failure: OpenAIChatHTTPFailure, config _: LLMConfig) async -> Error {
            await journal.note("http \(failure.status) body=\(failure.body ?? "nil") retry=\(failure.retryAfterSeconds.map { String($0) } ?? "nil")")
            return Marker(what: "http")
        }

        func fallbackConfig(
            afterHTTP _: OpenAIChatHTTPFailure, mappedError _: Error, config _: LLMConfig
        ) -> LLMConfig? {
            nil
        }

        func error(
            forStreamFrame detail: OpenAIChatWire.ErrorDetail,
            sawGeneration: Bool, toolsDeclared: Bool, config _: LLMConfig
        ) async -> Error {
            await journal.note("frame code=\(detail.code ?? "nil") saw=\(sawGeneration) tools=\(toolsDeclared)")
            if holdsFrameUntilCancelled {
                while !Task.isCancelled { try? await Task.sleep(nanoseconds: 5_000_000) }
                await journal.note("cancelled in frame")
            }
            return Marker(what: "frame")
        }

        func telemetry(from facts: OpenAIChatTerminalFacts) -> OpenAIChatServerTelemetry {
            guard vouchesForTelemetry else { return .none }
            return OpenAIChatServerTelemetry(
                serverPrefill: ServerPrefillReport(
                    promptTokens: facts.promptTokens, cachedPromptTokens: facts.cachedPromptTokens),
                generationTokensPerSecond: facts.predictedPerSecond,
                totalNs: facts.serverWallMs.map { $0 * 1_000_000 })
        }
    }

    private var session: BytesSession!
    private var journal: Journal!

    override func setUp() {
        super.setUp()
        session = BytesSession()
        journal = Journal()
    }

    override func tearDown() {
        session = nil
        journal = nil
        super.tearDown()
    }

    private let readFile = ToolSchema(
        name: "read_file", description: "Read a file.",
        parameters: JSONSchema(type: "object", properties: ["path": JSONSchema.string("Path")], required: ["path"]))

    private var config: LLMConfig {
        LLMConfig(provider: .ollama, baseURLString: "http://127.0.0.1:8000", modelName: "m", toolCallingMode: .native)
    }

    private func policy(
        residency: ClientResidencyFacts? = nil, prepareError: Marker? = nil,
        vouches: Bool = false, token: String? = nil, holdsFrame: Bool = false
    ) -> FakePolicy {
        FakePolicy(
            session: session,
            tokenResolver: StubLLMTokenResolver(token.map { ["http://127.0.0.1:8000": $0] } ?? [:]),
            journal: journal, residency: residency, prepareError: prepareError,
            vouchesForTelemetry: vouches, holdsFrameUntilCancelled: holdsFrame)
    }

    private func drain(
        _ policy: FakePolicy, tools: [ToolSchema]? = nil, logger: NetworkLogger? = nil
    ) async -> (events: [StreamEvent], error: Error?) {
        let stream = OpenAIChatStreamRunner.stream(
            policy: policy, config: config, messages: [ChatMessage(role: .user, content: "go")],
            tools: tools ?? [readFile], logger: logger, stepID: "step", roleName: "Role")
        var events: [StreamEvent] = []
        do {
            for try await event in stream { events.append(event) }
            return (events, nil)
        } catch {
            return (events, error)
        }
    }

    /// `requestEnded` runs in a task of its own after the stream has finished, so the journal
    /// is read once it has arrived — and a journal it never arrives in FAILS the test: the
    /// protocol pairs `requestEnded` with `requestBegan` on every exit, and a census a refused
    /// request never closes counts a phantom in-flight request forever.
    private func settledJournal(file: StaticString = #filePath, line: UInt = #line) async -> [String] {
        for _ in 0..<400 {
            let entries = await journal.entries
            if entries.contains(where: { $0.hasPrefix("ended") }) { return entries }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        let entries = await journal.entries
        XCTFail("requestEnded never arrived: \(entries)", file: file, line: line)
        return entries
    }

    /// Consumes the stream in a task of its own, so the test can cancel it; returns the content
    /// deltas that arrived. Hoisted values only — the task must not capture the test case.
    private func streamConsumer(_ policy: FakePolicy) -> Task<[String], Never> {
        let config = self.config
        let tools = [readFile]
        return Task {
            let stream = OpenAIChatStreamRunner.stream(
                policy: policy, config: config, messages: [ChatMessage(role: .user, content: "go")],
                tools: tools, logger: nil, stepID: nil, roleName: nil)
            var contents: [String] = []
            do {
                for try await event in stream where !event.contentDelta.isEmpty { contents.append(event.contentDelta) }
            } catch {}
            return contents
        }
    }

    private static let plainStream = """
    data: {"choices":[{"index":0,"delta":{"role":"assistant","content":""},"finish_reason":null}]}
    
    data: {"choices":[{"index":0,"delta":{"content":"Hi"},"finish_reason":null}]}
    
    data: {"choices":[{"index":0,"delta":{},"finish_reason":"stop"}],"timings":{"predicted_per_second":120.5}}
    
    data: {"choices":[],"usage":{"prompt_tokens":719,"completion_tokens":7,"prompt_tokens_details":{"cached_tokens":640}},"metrics":{"request_latency":{"wall_ms":250.0}}}
    
    data: [DONE]
    
    """

    // MARK: - The order of the questions

    func testSuccess_asksInOrder_andEndsTheRequest() async {
        session.payload = Self.plainStream
        let out = await drain(policy())
        XCTAssertNil(out.error)
        let entries = await settledJournal()
        XCTAssertEqual(entries, ["began m", "prepare", "ended m"])
        XCTAssertEqual(session.requests.count, 1)
    }

    func testPrepareFailure_sendsNoRequest_andStillEndsTheRequest() async {
        let out = await drain(policy(prepareError: Marker(what: "not ready")))
        XCTAssertEqual(out.error as? Marker, Marker(what: "not ready"))
        let entries = await settledJournal()
        XCTAssertEqual(entries, ["began m", "prepare", "ended m"])
        XCTAssertTrue(session.requests.isEmpty, "a server that is not ready is not sent the prompt")
    }

    func testInvalidBaseURL_isRefusedBeforeThePolicyPreparesAnything() async {
        let stream = OpenAIChatStreamRunner.stream(
            policy: policy(), config: LLMConfig(provider: .ollama, baseURLString: "", modelName: "m"),
            messages: [], tools: [], logger: nil, stepID: nil, roleName: nil)
        var thrown: Error?
        do { for try await _ in stream {} } catch { thrown = error }
        XCTAssertEqual(thrown as? LLMClientError, .invalidBaseURL(""))
        let entries = await settledJournal()
        XCTAssertEqual(entries, ["began m", "ended m"])
    }

    // MARK: - The request

    func testRequest_goesToChatCompletions_withThePolicysBodyAndTheURLKeyedBearer() async throws {
        session.payload = Self.plainStream
        _ = await drain(policy(token: "  secret  "))
        let request = try XCTUnwrap(session.requests.first)
        XCTAssertEqual(request.url?.absoluteString, "http://127.0.0.1:8000/v1/chat/completions")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer secret")
        let body = String(decoding: try XCTUnwrap(request.httpBody), as: UTF8.self)
        XCTAssertTrue(body.contains(#""tools":[{"function":{"description":"Read a file.","name":"read_file""#), body)
        XCTAssertTrue(body.contains(#""stream":true"#))
    }

    func testRequest_carriesNoAuthorization_withoutAToken() async throws {
        session.payload = Self.plainStream
        _ = await drain(policy())
        XCTAssertNil(try XCTUnwrap(session.requests.first).value(forHTTPHeaderField: "Authorization"))
    }

    // MARK: - Residency

    func testResidencyFacts_areYieldedBeforeTheFirstDelta() async {
        session.payload = Self.plainStream
        let facts = ClientResidencyFacts(appLoadedModelForThisRequest: true, appModelLoadMs: 12)
        let out = await drain(policy(residency: facts))
        XCTAssertEqual(out.events.first?.clientResidency, facts)
        XCTAssertEqual(out.events.dropFirst().first?.contentDelta, "Hi")
    }

    // MARK: - Refusals

    func testHTTPFailure_isHandedToThePolicy_withBodyAndRetryAfter() async {
        session.status = 503
        session.headers = ["Retry-After": "7"]
        session.payload = #"{"error":{"message":"engine is restarting","type":"server_error","code":"engine_recovering"}}"#
        let out = await drain(policy())
        XCTAssertEqual(out.error as? Marker, Marker(what: "http"))
        let entries = await settledJournal()
        XCTAssertEqual(entries, [
            "began m", "prepare",
            #"http 503 body={"error":{"message":"engine is restarting","type":"server_error","code":"engine_recovering"}} retry=7.0"#,
            "ended m",
        ])
    }

    func testHTTPFailure_withAnEmptyBody_andAnUnreadableRetryAfter() async {
        session.status = 500
        session.headers = ["Retry-After": "soon"]
        session.payload = ""
        let out = await drain(policy())
        XCTAssertEqual(out.error as? Marker, Marker(what: "http"))
        let entries = await settledJournal()
        XCTAssertEqual(entries, ["began m", "prepare", "http 500 body=nil retry=nil", "ended m"])
    }

    func testErrorFrame_beforeAnyOutput_reportsNoGeneration() async {
        session.payload = """
        : splash-keepalive
        
        data: {"error":{"message":"too long","type":"invalid_request_error","code":"context_length_exceeded"}}
        
        data: [DONE]
        
        """
        let out = await drain(policy())
        XCTAssertEqual(out.error as? Marker, Marker(what: "frame"))
        XCTAssertTrue(out.events.isEmpty)
        let entries = await settledJournal()
        XCTAssertEqual(entries, ["began m", "prepare", "frame code=context_length_exceeded saw=false tools=true", "ended m"])
    }

    func testErrorFrame_afterOutput_reportsGeneration_andTheDeltasStillArrived() async {
        session.payload = """
        data: {"choices":[{"index":0,"delta":{"reasoning_content":"weighing"},"finish_reason":null}]}
        
        data: {"error":{"message":"stopping","type":"server_error","code":"server_shutdown"}}
        
        """
        let out = await drain(policy(), tools: [])
        XCTAssertEqual(out.error as? Marker, Marker(what: "frame"))
        XCTAssertEqual(out.events.map(\.thinkingDelta), ["weighing"])
        let entries = await settledJournal()
        XCTAssertEqual(entries, ["began m", "prepare", "frame code=server_shutdown saw=true tools=false", "ended m"])
    }

    // MARK: - Every other exit still ends the request

    func testTransportError_isThrownAsItIs_andStillEndsTheRequest() async {
        session.transportError = URLError(.networkConnectionLost)
        let out = await drain(policy())
        XCTAssertEqual((out.error as? URLError)?.code, .networkConnectionLost)
        XCTAssertTrue(out.events.isEmpty)
        let entries = await settledJournal()
        XCTAssertEqual(entries, ["began m", "prepare", "ended m"])
    }

    /// The consumer gives up while the request is waiting for its response.
    func testCancellation_beforeTheResponse_stillEndsTheRequest() async throws {
        session.hangsUntilCancelled = true
        let consumer = streamConsumer(policy())
        while session.requests.isEmpty { try await Task.sleep(nanoseconds: 5_000_000) }
        consumer.cancel()
        let outcome = await consumer.value
        XCTAssertTrue(outcome.isEmpty, "nothing streamed: \(outcome)")
        let entries = await settledJournal()
        XCTAssertEqual(entries, ["began m", "prepare", "ended m"])
    }

    /// The consumer gives up MID-stream: content has arrived, and the runner is inside the SSE
    /// loop (held at a frame) when the request task is cancelled.
    func testCancellation_midStream_stillEndsTheRequest() async throws {
        session.payload = """
        data: {"choices":[{"index":0,"delta":{"content":"Hi"},"finish_reason":null}]}
        
        data: {"error":{"message":"stopping","type":"server_error","code":"server_shutdown"}}
        
        """
        let consumer = streamConsumer(policy(holdsFrame: true))
        var held: [String] = []
        for _ in 0..<400 {
            held = await journal.entries
            if held.contains(where: { $0.hasPrefix("frame") }) { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertTrue(held.contains(where: { $0.hasPrefix("frame") }), "the stream reached its frame: \(held)")
        consumer.cancel()
        _ = await consumer.value
        let entries = await settledJournal()
        XCTAssertEqual(entries, [
            "began m", "prepare", "frame code=server_shutdown saw=true tools=true", "cancelled in frame", "ended m",
        ])
    }

    // MARK: - Telemetry belongs to the policy

    func testTerminalEvent_carriesOnlyTheOpenAIMinimum_whenThePolicyVouchesForNothing() async throws {
        session.payload = Self.plainStream
        let out = await drain(policy(vouches: false))
        let terminal = try XCTUnwrap(out.events.last)
        XCTAssertEqual(terminal.tokenUsage, TokenUsage(inputTokens: 719, outputTokens: 7))
        XCTAssertEqual(terminal.serverDoneReason, "stop")
        XCTAssertNil(terminal.serverPrefill, "a cached count the client does not vouch for is not a cache report")
        XCTAssertNil(terminal.serverGenerationTokensPerSecond)
        XCTAssertNil(terminal.serverTotalNs)
    }

    func testTerminalEvent_carriesWhatThePolicyVouchesFor() async throws {
        session.payload = Self.plainStream
        let out = await drain(policy(vouches: true))
        let terminal = try XCTUnwrap(out.events.last)
        XCTAssertEqual(terminal.serverPrefill, ServerPrefillReport(promptTokens: 719, cachedPromptTokens: 640))
        XCTAssertEqual(terminal.serverGenerationTokensPerSecond, 120.5)
        XCTAssertEqual(terminal.serverTotalNs, 250_000_000)
        XCTAssertNil(terminal.serverGenerationNs, "no decode window is derived from a rate (#80)")
    }

    func testStreamWithNoUsageAndNoFinish_yieldsNoTerminalEvent() async {
        session.payload = """
        data: {"choices":[{"index":0,"delta":{"content":"Hi"},"finish_reason":null}]}
        
        """
        let out = await drain(policy(vouches: true))
        XCTAssertNil(out.error)
        XCTAssertEqual(out.events.count, 1, "an empty telemetry report adds no event")
        XCTAssertEqual(out.events.first?.contentDelta, "Hi")
    }

    // MARK: - The log

    func testLog_recordsProvenanceRequestResponse_andTheVouchedCacheCount() async throws {
        let logURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("runner-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: logURL) }
        session.payload = Self.plainStream
        let out = await drain(policy(vouches: true), logger: NetworkLogger(logURL: logURL))
        XCTAssertNil(out.error)

        let records = try NetworkLogTestReading.strictRecords(at: logURL)
        XCTAssertEqual(records.map(\.direction), [.provenance, .request, .response])
        let response = try XCTUnwrap(records.last)
        XCTAssertEqual(response.statusCode, 200)
        XCTAssertEqual(response.inputTokens, 719)
        XCTAssertEqual(response.outputTokens, 7)
        XCTAssertEqual(response.cachedPromptTokens, 640)
        XCTAssertEqual(response.doneReason, "stop")
    }

    func testLog_recordsARefusal_asAnErrorResponseWithActualHTTPStatus() async throws {
        let logURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("runner-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: logURL) }
        session.status = 400
        session.payload = #"{"error":{"message":"nope"}}"#
        let out = await drain(policy(), logger: NetworkLogger(logURL: logURL))
        XCTAssertNotNil(out.error)
        let records = try NetworkLogTestReading.strictRecords(at: logURL)
        let responses = records.filter { $0.direction == .response }
        XCTAssertEqual(responses.count, 1, "HTTP failure must log once with its real status, not a duplicate statusCode 0")
        let last = try XCTUnwrap(responses.last)
        XCTAssertEqual(last.statusCode, 400)
        XCTAssertEqual(last.body, #"{"error":{"message":"nope"}}"#)
        XCTAssertNotNil(last.errorMessage)
    }

    func testLog_recordsTransportError_withZeroStatus() async throws {
        let logURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("runner-transport-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: logURL) }
        session.transportError = URLError(.networkConnectionLost)
        let out = await drain(policy(), logger: NetworkLogger(logURL: logURL))
        XCTAssertNotNil(out.error)
        let last = try XCTUnwrap(try NetworkLogTestReading.strictRecords(at: logURL).last)
        XCTAssertEqual(last.direction, .response)
        XCTAssertEqual(last.statusCode, 0)
        XCTAssertNotNil(last.errorMessage)
    }

    // MARK: - The log fold

    func testCoalesce_foldsPiecesIntoWholeCalls() {
        let folded = OpenAIChatStreamRunner.coalesce([
            .init(index: 0, id: "a", name: "read_file", argumentsDelta: nil),
            .init(index: 0, id: nil, name: nil, argumentsDelta: #"{"path":"#),
            .init(index: 0, id: nil, name: nil, argumentsDelta: #""A"}"#),
            .init(index: 1, id: "b", name: "list_files", argumentsDelta: "{}"),
        ])
        XCTAssertEqual(folded.map(\.name), ["read_file", "list_files"])
        XCTAssertEqual(folded.map(\.id), ["a", "b"])
        XCTAssertEqual(folded.map(\.argumentsDelta), [#"{"path":"A"}"#, "{}"])
        XCTAssertTrue(OpenAIChatStreamRunner.coalesce([]).isEmpty)
    }
}
