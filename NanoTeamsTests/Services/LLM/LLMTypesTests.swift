//
//  LLMTypesTests.swift
//  NanoTeamsTests
//
//  Tests for LLMTypes value types: LLMProvider, LLMConfig, StreamEvent,
//  TokenUsage, ChatMessage, ChatToolCall, LLMClientError.
//

import XCTest
@testable import NanoTeams

final class LLMTypesTests: XCTestCase {

    // MARK: - LLMProvider: Cases & Identifiable

    func testLLMProviderAllCasesExist() {
        let cases = LLMProvider.allCases
        // The ORDER is read by the provider pickers and the benchmark sweep's rows: a provider
        // added later is appended, never inserted, so a stored selection keeps its position.
        XCTAssertEqual(cases, [.lmStudio, .ollama, .splash])
    }

    func testLLMProviderIDMatchesRawValue() {
        for provider in LLMProvider.allCases {
            XCTAssertEqual(provider.id, provider.rawValue)
        }
    }

    // MARK: - LLMProvider: displayName

    func testLLMProviderDisplayNameLMStudio() {
        XCTAssertEqual(LLMProvider.lmStudio.displayName, "LM Studio")
    }

    // MARK: - LLMProvider: defaultBaseURL

    func testLLMProviderDefaultBaseURL() {
        // 127.0.0.1 (not localhost) — keeps the UI placeholder, the
        // Reset-to-defaults fallback, and the Keychain bearer-token key all
        // in one canonical form. localhost and 127.0.0.1 normalize to
        // distinct Keychain keys (firewalls can route them differently).
        XCTAssertEqual(LLMProvider.lmStudio.defaultBaseURL, "http://127.0.0.1:1234")
    }

    // MARK: - LLMProvider: defaultModel

    func testLLMProviderDefaultModel() {
        XCTAssertEqual(LLMProvider.lmStudio.defaultModel, "openai/gpt-oss-20b")
    }

    // MARK: - LLMProvider: Splash case

    func testSplashDisplayNameAndRawValue() throws {
        XCTAssertEqual(LLMProvider.splash.displayName, "Splash")
        XCTAssertEqual(LLMProvider.splash.rawValue, "splash")
        XCTAssertEqual(String(data: try JSONEncoder().encode(LLMProvider.splash), encoding: .utf8), "\"splash\"")
        XCTAssertEqual(LLMProvider(rawValue: "splash"), .splash)
    }

    func testSplashDefaultBaseURL() {
        XCTAssertEqual(LLMProvider.splash.defaultBaseURL, "http://127.0.0.1:8000")
    }

    /// No name is a default on a server that serves whatever it was started with: blank is
    /// "nothing selected yet", and the request is refused before it is sent.
    func testSplashHasNoDefaultModel() {
        XCTAssertEqual(LLMProvider.splash.defaultModel, "")
        XCTAssertEqual(LLMConfig(provider: .splash).modelName, "")
        XCTAssertEqual(LLMConfig(provider: .splash).baseURLString, "http://127.0.0.1:8000")
    }

    func testModelChosenByServer_isSplashAlone() {
        XCTAssertTrue(LLMProvider.splash.modelChosenByServer)
        XCTAssertFalse(LLMProvider.lmStudio.modelChosenByServer)
        XCTAssertFalse(LLMProvider.ollama.modelChosenByServer)
    }

    func testRefusesOversizedPrompt_isSplashAlone() {
        XCTAssertTrue(LLMProvider.splash.refusesOversizedPrompt)
        XCTAssertFalse(LLMProvider.lmStudio.refusesOversizedPrompt)
        XCTAssertFalse(LLMProvider.ollama.refusesOversizedPrompt)
    }

    // MARK: - LLMProvider: Ollama case

    func testOllamaDisplayName() {
        XCTAssertEqual(LLMProvider.ollama.displayName, "Ollama")
    }

    func testOllamaDefaultBaseURL() {
        XCTAssertEqual(LLMProvider.ollama.defaultBaseURL, "http://127.0.0.1:11434")
    }

    func testOllamaDefaultModel() {
        XCTAssertEqual(LLMProvider.ollama.defaultModel, "gpt-oss:20b")
    }

    func testManagesModelResidency() {
        // LM Studio: explicit loads opt out of Auto-Evict → the app owns
        // eviction. Ollama: keep_alive, no load/unload REST surface.
        XCTAssertTrue(LLMProvider.lmStudio.managesModelResidency)
        XCTAssertFalse(LLMProvider.ollama.managesModelResidency)
        // Splash: a release route and no load — the next request restores the weights.
        XCTAssertFalse(LLMProvider.splash.managesModelResidency)
    }

    func testReachabilityProbePaths() {
        XCTAssertEqual(LLMProvider.lmStudio.reachabilityProbePath, "api/v1/models")
        XCTAssertEqual(LLMProvider.ollama.reachabilityProbePath, "api/tags")
        XCTAssertEqual(LLMProvider.splash.reachabilityProbePath, "v1/models")
    }

    func testOllamaRawValueEncoding() throws {
        let data = try JSONEncoder().encode(LLMProvider.ollama)
        XCTAssertEqual(String(data: data, encoding: .utf8), "\"ollama\"")
    }

    // MARK: - LLMProvider: Codable Round-Trip

    func testLLMProviderCodableRoundTrip() throws {
        for provider in LLMProvider.allCases {
            let encoder = JSONEncoder()
            let data = try encoder.encode(provider)
            let decoder = JSONDecoder()
            let decoded = try decoder.decode(LLMProvider.self, from: data)
            XCTAssertEqual(decoded, provider)
        }
    }

    func testLLMProviderRawValueEncoding() throws {
        let data = try JSONEncoder().encode(LLMProvider.lmStudio)
        let jsonString = String(data: data, encoding: .utf8)
        XCTAssertEqual(jsonString, "\"lmStudio\"")
    }

    // MARK: - LLMConfig: Default Init

    func testLLMConfigDefaultInit() {
        let config = LLMConfig()
        XCTAssertEqual(config.provider, .lmStudio)
        XCTAssertEqual(config.baseURLString, LLMProvider.lmStudio.defaultBaseURL)
        XCTAssertEqual(config.modelName, LLMProvider.lmStudio.defaultModel)
        XCTAssertNil(config.temperature,
                     "Sampling is LM Studio's business — the app sends no temperature by default")
    }

    // MARK: - LLMConfig: Init with All Explicit Values

    func testLLMConfigInitWithAllExplicitValues() {
        let config = LLMConfig(
            provider: .lmStudio,
            baseURLString: "http://custom.local:8888",
            modelName: "custom-model-v1",
            temperature: 0.3
        )
        XCTAssertEqual(config.provider, .lmStudio)
        XCTAssertEqual(config.baseURLString, "http://custom.local:8888")
        XCTAssertEqual(config.modelName, "custom-model-v1")
        XCTAssertEqual(config.temperature, 0.3)
    }

    func testLLMConfigHashableIncludesBaseURL() {
        let config1 = LLMConfig(provider: .lmStudio, baseURLString: "http://a.local:1234")
        let config2 = LLMConfig(provider: .lmStudio, baseURLString: "http://b.local:5678")
        XCTAssertNotEqual(config1, config2)
    }

    func testLLMConfigHashableIncludesModelName() {
        let config1 = LLMConfig(provider: .lmStudio, modelName: "model-a")
        let config2 = LLMConfig(provider: .lmStudio, modelName: "model-b")
        XCTAssertNotEqual(config1, config2)
    }

    func testLLMConfigHashableIncludesTemperature() {
        let config1 = LLMConfig(provider: .lmStudio, temperature: 0.5)
        let config2 = LLMConfig(provider: .lmStudio, temperature: 0.9)
        XCTAssertNotEqual(config1, config2)
    }

    // MARK: - StreamEvent: Empty Event

    func testStreamEventDefaultIsEmpty() {
        let event = StreamEvent()
        XCTAssertTrue(event.isEmpty)
        XCTAssertEqual(event.contentDelta, "")
        XCTAssertEqual(event.thinkingDelta, "")
        XCTAssertTrue(event.toolCallDeltas.isEmpty)
        XCTAssertNil(event.tokenUsage)
        XCTAssertNil(event.processingProgress)
    }

    func testStreamEventWithContentIsNotEmpty() {
        let event = StreamEvent(contentDelta: "Hello")
        XCTAssertFalse(event.isEmpty)
    }

    func testStreamEventWithThinkingIsNotEmpty() {
        let event = StreamEvent(thinkingDelta: "Thinking...")
        XCTAssertFalse(event.isEmpty)
    }

    func testStreamEventWithToolCallDeltasIsNotEmpty() {
        let delta = StreamEvent.ToolCallDelta(index: 0, id: "tc-1", name: "read_file", argumentsDelta: "{}")
        let event = StreamEvent(toolCallDeltas: [delta])
        XCTAssertFalse(event.isEmpty)
    }

    func testStreamEventWithTokenUsageIsNotEmpty() {
        let event = StreamEvent(tokenUsage: TokenUsage(inputTokens: 10, outputTokens: 5))
        XCTAssertFalse(event.isEmpty)
    }

    func testStreamEventWithProcessingProgressIsNotEmpty() {
        let event = StreamEvent(processingProgress: 0.45)
        XCTAssertFalse(event.isEmpty)
    }

    func testStreamEventWithProcessingProgressZeroIsNotEmpty() {
        let event = StreamEvent(processingProgress: 0.0)
        XCTAssertFalse(event.isEmpty)
    }

    func testStreamEventProcessingProgressNilIsEmpty() {
        let event = StreamEvent(processingProgress: nil)
        XCTAssertTrue(event.isEmpty)
    }

    func testStreamEventProcessingProgressStoresValue() {
        let event = StreamEvent(processingProgress: 0.75)
        XCTAssertEqual(event.processingProgress, 0.75)
    }

    func testStreamEventDefaultHasNilProcessingProgress() {
        let event = StreamEvent()
        XCTAssertNil(event.processingProgress)
    }

    // MARK: - StreamEvent: ToolCallDelta

    func testToolCallDeltaStoresAllProperties() {
        let delta = StreamEvent.ToolCallDelta(
            index: 2,
            id: "call-abc",
            name: "git_status",
            argumentsDelta: "{\"path\": \"/tmp\"}"
        )
        XCTAssertEqual(delta.index, 2)
        XCTAssertEqual(delta.id, "call-abc")
        XCTAssertEqual(delta.name, "git_status")
        XCTAssertEqual(delta.argumentsDelta, "{\"path\": \"/tmp\"}")
    }

    func testToolCallDeltaAllNilOptionals() {
        let delta = StreamEvent.ToolCallDelta()
        XCTAssertNil(delta.index)
        XCTAssertNil(delta.id)
        XCTAssertNil(delta.name)
        XCTAssertNil(delta.argumentsDelta)
    }

    // MARK: - StreamEvent: Hashable

    func testStreamEventHashableEquality() {
        let event1 = StreamEvent(contentDelta: "x", thinkingDelta: "y")
        let event2 = StreamEvent(contentDelta: "x", thinkingDelta: "y")
        XCTAssertEqual(event1, event2)
    }

    func testStreamEventHashableInequality() {
        let event1 = StreamEvent(contentDelta: "a")
        let event2 = StreamEvent(contentDelta: "b")
        XCTAssertNotEqual(event1, event2)
    }

    // MARK: - TokenUsage: Default Init

    func testTokenUsageDefaultInit() {
        let usage = TokenUsage()
        XCTAssertEqual(usage.inputTokens, 0)
        XCTAssertEqual(usage.outputTokens, 0)
    }

    func testTokenUsageCustomInit() {
        let usage = TokenUsage(inputTokens: 100, outputTokens: 50)
        XCTAssertEqual(usage.inputTokens, 100)
        XCTAssertEqual(usage.outputTokens, 50)
    }

    // MARK: - TokenUsage: Codable Round-Trip

    func testTokenUsageCodableRoundTrip() throws {
        let original = TokenUsage(inputTokens: 1500, outputTokens: 750)
        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(TokenUsage.self, from: data)
        XCTAssertEqual(decoded.inputTokens, 1500)
        XCTAssertEqual(decoded.outputTokens, 750)
        XCTAssertEqual(decoded, original)
    }

    // MARK: - TokenUsage: Accumulate

    func testTokenUsageAccumulate() {
        var usage = TokenUsage(inputTokens: 100, outputTokens: 50)
        let other = TokenUsage(inputTokens: 200, outputTokens: 80)
        usage.accumulate(other)
        XCTAssertEqual(usage.inputTokens, 300)
        XCTAssertEqual(usage.outputTokens, 130)
    }

    func testTokenUsageAccumulateFromZero() {
        var usage = TokenUsage()
        usage.accumulate(TokenUsage(inputTokens: 42, outputTokens: 17))
        XCTAssertEqual(usage.inputTokens, 42)
        XCTAssertEqual(usage.outputTokens, 17)
    }

    func testTokenUsageAccumulateMultipleTimes() {
        var usage = TokenUsage(inputTokens: 10, outputTokens: 5)
        usage.accumulate(TokenUsage(inputTokens: 20, outputTokens: 10))
        usage.accumulate(TokenUsage(inputTokens: 30, outputTokens: 15))
        XCTAssertEqual(usage.inputTokens, 60)
        XCTAssertEqual(usage.outputTokens, 30)
    }

    // MARK: - MessageRole: Cases

    func testMessageRoleCases() {
        XCTAssertEqual(MessageRole.system.rawValue, "system")
        XCTAssertEqual(MessageRole.user.rawValue, "user")
        XCTAssertEqual(MessageRole.assistant.rawValue, "assistant")
        XCTAssertEqual(MessageRole.tool.rawValue, "tool")
    }

    // MARK: - ChatMessage: Basic Creation

    func testChatMessageSystemRole() {
        let message = ChatMessage(role: .system, content: "You are a helpful assistant.")
        XCTAssertEqual(message.role, .system)
        XCTAssertEqual(message.content, "You are a helpful assistant.")
        XCTAssertNil(message.toolCallID)
        XCTAssertNil(message.toolCalls)
        XCTAssertNil(message.carriesErrorDirection)
    }

    func testChatMessageUserRole() {
        let message = ChatMessage(role: .user, content: "Hello!")
        XCTAssertEqual(message.role, .user)
        XCTAssertEqual(message.content, "Hello!")
    }

    func testChatMessageAssistantWithToolCalls() {
        let toolCall = ChatToolCall(id: "tc-1", name: "read_file", argumentsJSON: "{\"path\": \"/tmp/a.txt\"}")
        let message = ChatMessage(role: .assistant, content: nil, toolCalls: [toolCall])
        XCTAssertEqual(message.role, .assistant)
        XCTAssertNil(message.content)
        XCTAssertEqual(message.toolCalls?.count, 1)
        XCTAssertEqual(message.toolCalls?.first?.name, "read_file")
    }

    func testChatMessageToolRole() {
        let message = ChatMessage(role: .tool, content: "file contents here", toolCallID: "tc-1")
        XCTAssertEqual(message.role, .tool)
        XCTAssertEqual(message.content, "file contents here")
        XCTAssertEqual(message.toolCallID, "tc-1")
    }

    func testChatMessageToolRoleWithError() {
        let message = ChatMessage(role: .tool, content: "Error: file not found", toolCallID: "tc-2", carriesErrorDirection: true)
        XCTAssertEqual(message.carriesErrorDirection, true)
    }

    // MARK: - ChatMessage: Codable Round-Trip

    func testChatMessageCodableRoundTripSimple() throws {
        let original = ChatMessage(role: .user, content: "Test message")
        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(ChatMessage.self, from: data)
        XCTAssertEqual(decoded.role, .user)
        XCTAssertEqual(decoded.content, "Test message")
        XCTAssertNil(decoded.toolCallID)
        XCTAssertNil(decoded.toolCalls)
        XCTAssertNil(decoded.carriesErrorDirection)
    }

    func testChatMessageCodableRoundTripWithToolCalls() throws {
        let toolCall = ChatToolCall(id: "tc-42", name: "git_status", argumentsJSON: "{}")
        let original = ChatMessage(role: .assistant, content: "Let me check.", toolCalls: [toolCall])
        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(ChatMessage.self, from: data)
        XCTAssertEqual(decoded.role, .assistant)
        XCTAssertEqual(decoded.content, "Let me check.")
        XCTAssertEqual(decoded.toolCalls?.count, 1)
        XCTAssertEqual(decoded.toolCalls?.first?.id, "tc-42")
        XCTAssertEqual(decoded.toolCalls?.first?.name, "git_status")
        XCTAssertEqual(decoded.toolCalls?.first?.argumentsJSON, "{}")
    }

    func testChatMessageCodableRoundTripToolResponse() throws {
        let original = ChatMessage(role: .tool, content: "result", toolCallID: "tc-99", carriesErrorDirection: false)
        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(ChatMessage.self, from: data)
        XCTAssertEqual(decoded.role, .tool)
        XCTAssertEqual(decoded.toolCallID, "tc-99")
        XCTAssertEqual(decoded.carriesErrorDirection, false)
    }

    func testChatMessageCodingKeysUseSnakeCase() throws {
        let toolCall = ChatToolCall(id: "tc-1", name: "read_file", argumentsJSON: "{}")
        let message = ChatMessage(role: .tool, content: "ok", toolCallID: "tc-1", toolCalls: [toolCall], carriesErrorDirection: true)
        let data = try JSONEncoder().encode(message)
        let jsonString = String(data: data, encoding: .utf8)!
        XCTAssertTrue(jsonString.contains("\"tool_call_id\""), "Should use snake_case key tool_call_id")
        XCTAssertTrue(jsonString.contains("\"tool_calls\""), "Should use snake_case key tool_calls")
        XCTAssertTrue(jsonString.contains("\"carries_error_direction\""), "Should use snake_case key carries_error_direction")
    }

    // MARK: - ChatMessage: Hashable

    func testChatMessageHashableEquality() {
        let message1 = ChatMessage(role: .user, content: "hello")
        let message2 = ChatMessage(role: .user, content: "hello")
        XCTAssertEqual(message1, message2)
    }

    func testChatMessageHashableInequality() {
        let message1 = ChatMessage(role: .user, content: "hello")
        let message2 = ChatMessage(role: .assistant, content: "hello")
        XCTAssertNotEqual(message1, message2)
    }

    // MARK: - ChatToolCall: Init and Properties

    func testChatToolCallInit() {
        let tc = ChatToolCall(id: "call-123", name: "write_file", argumentsJSON: "{\"path\":\"/a.txt\",\"content\":\"hi\"}")
        XCTAssertEqual(tc.id, "call-123")
        XCTAssertEqual(tc.name, "write_file")
        XCTAssertEqual(tc.argumentsJSON, "{\"path\":\"/a.txt\",\"content\":\"hi\"}")
    }

    // MARK: - ChatToolCall: Codable Round-Trip

    func testChatToolCallCodableRoundTrip() throws {
        let original = ChatToolCall(id: "tc-abc", name: "search", argumentsJSON: "{\"query\":\"TODO\"}")
        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(ChatToolCall.self, from: data)
        XCTAssertEqual(decoded.id, "tc-abc")
        XCTAssertEqual(decoded.name, "search")
        XCTAssertEqual(decoded.argumentsJSON, "{\"query\":\"TODO\"}")
    }

    func testChatToolCallCodingKeysUseSnakeCase() throws {
        let tc = ChatToolCall(id: "tc-1", name: "test", argumentsJSON: "{}")
        let data = try JSONEncoder().encode(tc)
        let jsonString = String(data: data, encoding: .utf8)!
        XCTAssertTrue(jsonString.contains("\"arguments_json\""), "Should use snake_case key arguments_json")
    }

    // MARK: - ChatToolCall: Hashable

    func testChatToolCallHashableEquality() {
        let tc1 = ChatToolCall(id: "tc-1", name: "git_log", argumentsJSON: "{}")
        let tc2 = ChatToolCall(id: "tc-1", name: "git_log", argumentsJSON: "{}")
        XCTAssertEqual(tc1, tc2)
    }

    func testChatToolCallHashableInequality() {
        let tc1 = ChatToolCall(id: "tc-1", name: "git_log", argumentsJSON: "{}")
        let tc2 = ChatToolCall(id: "tc-2", name: "git_log", argumentsJSON: "{}")
        XCTAssertNotEqual(tc1, tc2)
    }

    // MARK: - LLMClientError: Case Creation

    func testLLMClientErrorInvalidBaseURL() {
        let error = LLMClientError.invalidBaseURL("not-a-url")
        XCTAssertNotNil(error.errorDescription)
        XCTAssertTrue(error.errorDescription!.contains("not-a-url"))
    }

    func testLLMClientErrorBadHTTPStatus() {
        let error = LLMClientError.badHTTPStatus(500, nil)
        XCTAssertNotNil(error.errorDescription)
        XCTAssertTrue(error.errorDescription!.contains("500"))
    }

    func testLLMClientErrorBadHTTPStatusWithBody() {
        let error = LLMClientError.badHTTPStatus(400, "previous_response_not_found")
        XCTAssertNotNil(error.errorDescription)
        XCTAssertTrue(error.errorDescription!.contains("400"))
        XCTAssertTrue(error.errorDescription!.contains("previous_response_not_found"))
    }

    func testLLMClientErrorMissingResponse() {
        let error = LLMClientError.missingResponse
        XCTAssertNotNil(error.errorDescription)
        XCTAssertTrue(error.errorDescription!.contains("Missing"))
    }

    func testLLMClientErrorRateLimitedWithRetryAfter() {
        let error = LLMClientError.rateLimited(retryAfter: 30.0)
        XCTAssertNotNil(error.errorDescription)
        XCTAssertTrue(error.errorDescription!.contains("30"))
    }

    func testLLMClientErrorRateLimitedWithoutRetryAfter() {
        let error = LLMClientError.rateLimited(retryAfter: nil)
        XCTAssertNotNil(error.errorDescription)
        XCTAssertTrue(error.errorDescription!.contains("retry later"))
    }

    func testLLMClientErrorProviderError() {
        let error = LLMClientError.providerError("context length exceeded")
        XCTAssertNotNil(error.errorDescription)
        XCTAssertTrue(error.errorDescription!.contains("context length exceeded"))
    }

    // MARK: - LLMClientError: Equatable

    func testLLMClientErrorEquatableSameCase() {
        XCTAssertEqual(
            LLMClientError.badHTTPStatus(404, nil),
            LLMClientError.badHTTPStatus(404, nil)
        )
    }

    func testLLMClientErrorEquatableDifferentValues() {
        XCTAssertNotEqual(
            LLMClientError.badHTTPStatus(404, nil),
            LLMClientError.badHTTPStatus(500, nil)
        )
    }

    func testLLMClientErrorEquatableDifferentCases() {
        XCTAssertNotEqual(
            LLMClientError.missingResponse,
            LLMClientError.badHTTPStatus(200, nil)
        )
    }

    func testLLMClientErrorEquatableRateLimited() {
        XCTAssertEqual(
            LLMClientError.rateLimited(retryAfter: 5.0),
            LLMClientError.rateLimited(retryAfter: 5.0)
        )
        XCTAssertNotEqual(
            LLMClientError.rateLimited(retryAfter: 5.0),
            LLMClientError.rateLimited(retryAfter: nil)
        )
    }

    // MARK: - Reachability body, foreign-server sentence, provider list (2026-11-30)

    /// Only Splash's probe path is shared with other servers, so only Splash judges the body:
    /// its own listing (every entry `owned_by: splash`) and nothing else.
    func testIsOwnReachabilityAnswer_onlySplashJudgesTheBody() {
        let splash = Data(#"{"data":[{"id":"m","owned_by":"splash"}]}"#.utf8)
        let lmStudio = Data(#"{"data":[{"id":"m","owned_by":"organization_owner"}]}"#.utf8)
        XCTAssertTrue(LLMProvider.splash.isOwnReachabilityAnswer(splash))
        for foreign in [lmStudio, Data(), Data("not json".utf8), Data(#"{"data":[]}"#.utf8)] {
            XCTAssertFalse(LLMProvider.splash.isOwnReachabilityAnswer(foreign))
        }
        for provider in [LLMProvider.lmStudio, .ollama] {
            XCTAssertTrue(provider.isOwnReachabilityAnswer(Data()), "\(provider): its path is its own")
            XCTAssertTrue(provider.isOwnReachabilityAnswer(lmStudio), "\(provider)")
        }
    }

    func testNotThisServerMessage_namesTheAddressAndTheProvider() {
        XCTAssertEqual(
            LLMProvider.splash.notThisServerMessage(baseURL: "http://127.0.0.1:1234"),
            "A server answered at http://127.0.0.1:1234, but not as Splash. Check the address and the provider.")
        XCTAssertTrue(LLMProvider.ollama.notThisServerMessage(baseURL: "x").contains("not as Ollama"))
    }

    /// Declaration order, the last joined by "or" — and every provider in it.
    func testDisplayNameList_isEveryProviderInOrder() {
        XCTAssertEqual(LLMProvider.displayNameList, "LM Studio, Ollama or Splash")
        for provider in LLMProvider.allCases {
            XCTAssertTrue(LLMProvider.displayNameList.contains(provider.displayName))
        }
    }
}
