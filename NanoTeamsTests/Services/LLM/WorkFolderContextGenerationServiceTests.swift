import XCTest

@testable import NanoTeams

/// Exercises `WorkFolderContextService.generate`'s context-aware sizing:
/// the probe→budget→compose flow, the halve-and-retry overflow backstop, and
/// the actionable `contextWindowTooSmall` error when even the floored prompt
/// won't fit.
final class WorkFolderContextGenerationServiceTests: XCTestCase {

    private var tempDir: URL!
    private let fm = FileManager.default

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        // A big folder: long README (excerpt) + many source files (list) so a
        // small context budget produces a visibly shorter prompt. The README is
        // large enough that even a mid-size context must trim it, so halving the
        // budget on retry shrinks the prompt further.
        //
        // 4000 lines, not 1000, since 2026-09-06. At 1000 the fixture sat in a window
        // one backtick wide: below ~16k of context the composition was already at the
        // 50-line excerpt floor (which short-circuits the retry), and at 16k and above
        // the whole README fit, so halving the budget changed nothing. Widening the
        // excerpt fence by one character moved the boundary and both retry tests started
        // failing — they had been passing on the coincidence. A README the budget must
        // trim at every context worth testing takes the coincidence out.
        let readme = (0..<4000).map { "readme line \($0)" }.joined(separator: "\n")
        try readme.write(to: tempDir.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        let sourceDir = tempDir.appendingPathComponent("src", isDirectory: true)
        try fm.createDirectory(at: sourceDir, withIntermediateDirectories: true)
        for i in 0..<200 {
            try "let x\(i) = \(i)\n".write(to: sourceDir.appendingPathComponent("file\(i).swift"),
                                           atomically: true, encoding: .utf8)
        }
    }

    override func tearDownWithError() throws {
        if let tempDir { try? fm.removeItem(at: tempDir) }
        tempDir = nil
        try super.tearDownWithError()
    }

    private func makeConfig() -> LLMConfig {
        LLMConfig(baseURLString: "http://localhost:1234", modelName: "m")
    }

    // MARK: - Probe → prompt shrink

    func testGenerate_smallContext_producesShorterPromptThanLarge() async throws {
        let big = ScriptedLLMClient(contextLength: 262144, successContent: "ok")
        _ = try await WorkFolderContextService(client: big).generate(workFolderRoot: tempDir, config: makeConfig())

        let small = ScriptedLLMClient(contextLength: 1024, successContent: "ok")
        _ = try await WorkFolderContextService(client: small).generate(workFolderRoot: tempDir, config: makeConfig())

        let bigMessage = try XCTUnwrap(big.capturedUserMessages.first)
        let smallMessage = try XCTUnwrap(small.capturedUserMessages.first)
        XCTAssertLessThan(smallMessage.count, bigMessage.count,
                          "A smaller probed context must yield a trimmed (shorter) prompt.")
    }

    func testGenerate_nilProbe_stillGenerates() async throws {
        let client = ScriptedLLMClient(contextLength: nil, successContent: "generated context")
        let result = try await WorkFolderContextService(client: client).generate(workFolderRoot: tempDir, config: makeConfig())
        XCTAssertEqual(result, "generated context")
        XCTAssertEqual(client.callCount, 1)
    }

    // MARK: - Overflow retry backstop

    func testGenerate_contextOverflow_retriesOnceWithHalvedBudget() async throws {
        let overflow = LLMClientError.providerError(
            "The number of tokens to keep from the initial prompt is greater than the context length."
        )
        // Two conditions have to hold at once, and they pull opposite ways: attempt 1 must
        // NOT be at the 50-line excerpt floor (`atFloor` short-circuits the retry — that is
        // the OTHER test), and the budget must still BIND, or halving it changes nothing.
        //
        // Re-calibrated 2026-09-06, and the margin it had is the point. Widening the excerpt
        // fence by ONE backtick — 12 characters across six excerpts — flipped `atFloor` at
        // the old 4096, and the obvious repair (raise the context) failed the other way: at
        // 16384 the whole 1000-line README fit, so the halved retry produced a
        // byte-identical prompt. The window was one backtick wide, so the test had been
        // asserting the retry path by coincidence. Measured on this exact folder, README at
        // 4000 lines:
        //
        //     ctx     budget   atFloor   chars    halved
        //     8192     5727    true       9107     3359
        //     16384   12690    true      16531     9763
        //     32768   26616    false     69811    17187   ← both conditions
        //     65536   54469    false     69811    69811
        let client = ScriptedLLMClient(contextLength: 32768, successContent: "recovered")
        client.errorScript = [overflow, nil] // fail attempt 1, succeed attempt 2

        let result = try await WorkFolderContextService(client: client).generate(workFolderRoot: tempDir, config: makeConfig())

        XCTAssertEqual(result, "recovered")
        XCTAssertEqual(client.callCount, 2, "Exactly one retry after the overflow.")
        let first = try XCTUnwrap(client.capturedUserMessages.first)
        let second = try XCTUnwrap(client.capturedUserMessages.last)
        XCTAssertLessThan(second.count, first.count,
                          "The retry must re-compose with a halved budget → shorter prompt.")
    }

    func testGenerate_secondOverflow_throwsContextWindowTooSmall() async {
        let overflow = LLMClientError.providerError("context length exceeded, provide a shorter input")
        // 32768 for the same reason as the test above, and see its measured table: below it
        // the composition is already at the excerpt floor, and `atFloor` throws on attempt 1
        // — which would make this test pass for the wrong reason (it asserts TWO attempts).
        let client = ScriptedLLMClient(contextLength: 32768, successContent: "unused")
        client.errorScript = [overflow, overflow]

        do {
            _ = try await WorkFolderContextService(client: client).generate(workFolderRoot: tempDir, config: makeConfig())
            XCTFail("Expected contextWindowTooSmall")
        } catch let WorkFolderContextError.contextWindowTooSmall(modelName, _, _) {
            XCTAssertEqual(modelName, "m")
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertEqual(client.callCount, 2, "Retry is bounded — never more than 2 attempts.")
    }

    /// Splash refuses a prompt that fits its context but not the memory it holds for one request
    /// with the same code as a window overflow (`context_length_exceeded`), and its client types
    /// the two apart (`LLMServerRefusal.Overflow`). The trimmed retry is still worth one attempt —
    /// a smaller prompt needs less memory — but the failure that follows is not "the context
    /// window is too small", and the context remedy (`--max-context`) is the one the server's own
    /// source says does not help. The server's sentence, which names the real limit, is kept.
    /// RED: throw `contextWindowTooSmall` for every overflow → the person is told to raise the
    /// context and the sentence naming the memory limit is dropped.
    func testGenerate_serverMemoryRefusal_keepsTheServersSentence_andNoContextRemedy() async {
        let sentence = "prompt does not fit in this server's memory: 90000 tokens > 60000 tokens it holds for this request now"
        let memory = LLMClientError.serverRefused(LLMServerRefusal(
            status: 400, message: sentence, type: "invalid_request_error", code: "context_length_exceeded",
            disposition: .permanent, overflow: .serverMemory))
        let client = ScriptedLLMClient(contextLength: 32768, successContent: "unused")
        client.errorScript = [memory, memory]
        let config = LLMConfig(provider: .splash, baseURLString: "http://127.0.0.1:8000", modelName: "m")

        do {
            _ = try await WorkFolderContextService(client: client).generate(workFolderRoot: tempDir, config: config)
            XCTFail("Expected a typed failure")
        } catch {
            let text = (error as? LocalizedError)?.errorDescription ?? ""
            XCTAssertTrue(text.contains(sentence), "the server's own sentence names the limit: \(text)")
            XCTAssertFalse(text.contains("--max-context"), text)
            XCTAssertFalse(text.contains(ContextBudgetPolicy.remedy(for: .splash)), text)
            XCTAssertFalse(text.contains("context window"), "it is not the window that is too small: \(text)")
            XCTAssertTrue(text.contains("Model: m."), text)
        }
        XCTAssertEqual(client.callCount, 2, "the trimmed retry is still made — a smaller prompt needs less memory")
    }

    /// The window form of the same code keeps the provider's context remedy.
    func testGenerate_contextWindowRefusal_isStillTheTooSmallWindow() async {
        let window = LLMClientError.serverRefused(LLMServerRefusal(
            status: 400, message: "prompt exceeds the context window: 140000 tokens > 131072 maximum input tokens",
            type: "invalid_request_error", code: "context_length_exceeded",
            disposition: .permanent, overflow: .contextWindow))
        let client = ScriptedLLMClient(contextLength: 32768, successContent: "unused")
        client.errorScript = [window, window]
        let config = LLMConfig(provider: .splash, baseURLString: "http://127.0.0.1:8000", modelName: "m")

        do {
            _ = try await WorkFolderContextService(client: client).generate(workFolderRoot: tempDir, config: config)
            XCTFail("Expected contextWindowTooSmall")
        } catch let WorkFolderContextError.contextWindowTooSmall(_, contextTokens, provider) {
            XCTAssertEqual(contextTokens, 32768)
            XCTAssertEqual(provider, .splash)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testGenerate_nonOverflowError_rethrowsImmediately() async {
        let boom = LLMClientError.providerError("Model crashed")
        let client = ScriptedLLMClient(contextLength: 8192, successContent: "unused")
        client.errorScript = [boom]

        do {
            _ = try await WorkFolderContextService(client: client).generate(workFolderRoot: tempDir, config: makeConfig())
            XCTFail("Expected the raw error")
        } catch let LLMClientError.providerError(message) {
            XCTAssertEqual(message, "Model crashed")
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertEqual(client.callCount, 1, "A non-overflow error must NOT trigger a retry.")
    }

    // MARK: - Corner cases

    func testGenerate_cancellation_propagates_notClassifiedAsOverflow() async {
        let client = ScriptedLLMClient(contextLength: 8192, successContent: "unused")
        client.errorScript = [CancellationError()]

        do {
            _ = try await WorkFolderContextService(client: client).generate(workFolderRoot: tempDir, config: makeConfig())
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            // expected — must NOT be turned into contextWindowTooSmall or retried
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertEqual(client.callCount, 1, "Cancellation must not trigger the overflow retry.")
    }

    func testGenerate_emptyModelOutput_returnsNil() async throws {
        let client = ScriptedLLMClient(contextLength: 8192, successContent: "   \n\t  ")
        let result = try await WorkFolderContextService(client: client).generate(workFolderRoot: tempDir, config: makeConfig())
        XCTAssertNil(result, "Whitespace-only output → nil (unchanged contract).")
    }

    func testGenerate_customPrompt_usedAsSystemMessage() async throws {
        let client = ScriptedLLMClient(contextLength: 262144, successContent: "ok")
        _ = try await WorkFolderContextService(client: client)
            .generate(workFolderRoot: tempDir, config: makeConfig(), customPrompt: "MY CUSTOM SYSTEM PROMPT")
        XCTAssertTrue(client.capturedSystemMessages.contains("MY CUSTOM SYSTEM PROMPT"),
                      "A non-empty custom prompt must override the default system prompt.")
    }
}

/// LLM client double that records the user message per `streamChat`, returns a
/// scripted context length, and can throw a scripted error per call.
private final class ScriptedLLMClient: LLMClient, @unchecked Sendable {
    let contextLength: Int?
    let successContent: String
    var errorScript: [Error?] = []
    private(set) var callCount = 0
    private(set) var capturedUserMessages: [String] = []
    private(set) var capturedSystemMessages: [String] = []

    init(contextLength: Int?, successContent: String) {
        self.contextLength = contextLength
        self.successContent = successContent
    }

    func modelContextLength(config: LLMConfig) async -> Int? { contextLength }

    func streamChat(
        config: LLMConfig,
        messages: [ChatMessage],
        tools: [ToolSchema],
        logger: NetworkLogger?,
        stepID: String?,
        roleName: String?
    ) -> AsyncThrowingStream<StreamEvent, Error> {
        let index = callCount
        callCount += 1
        if let userMessage = messages.first(where: { $0.role == .user })?.content {
            capturedUserMessages.append(userMessage)
        }
        if let systemMessage = messages.first(where: { $0.role == .system })?.content {
            capturedSystemMessages.append(systemMessage)
        }
        let error: Error? = index < errorScript.count ? errorScript[index] : nil
        let content = successContent
        return AsyncThrowingStream { continuation in
            if let error {
                continuation.finish(throwing: error)
            } else {
                continuation.yield(StreamEvent(contentDelta: content))
                continuation.finish()
            }
        }
    }

    func fetchModels(config: LLMConfig, visionOnly: Bool) async throws -> [LLMModelInfo] { [] }
}
