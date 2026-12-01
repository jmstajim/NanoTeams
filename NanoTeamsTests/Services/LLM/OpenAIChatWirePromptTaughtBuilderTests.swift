import XCTest

@testable import NanoTeams

/// `OpenAIChatWire.buildRequest(mode: .promptTaught)` — the house `<|call|>` protocol on the
/// OpenAI message shape, for a server whose one endpoint carries both protocols (Splash). The
/// native arm is held by `OpenAICompatRequestBuilderTests` and `WireBuilderGoldenTests`.
final class OpenAIChatWirePromptTaughtBuilderTests: XCTestCase {

    private let readFile = ToolSchema(
        name: "read_file", description: "Read a file.",
        parameters: JSONSchema(type: "object", properties: ["path": JSONSchema.string("Path")], required: ["path"]))

    private var config: LLMConfig {
        LLMConfig(provider: .ollama, baseURLString: "http://127.0.0.1:1", modelName: "m", toolCallingMode: .promptTaught)
    }

    private func json(_ request: OpenAIChatWire.ChatCompletionRequest) throws -> String {
        String(decoding: try JSONCoderFactory.makeWireEncoder().encode(request), as: UTF8.self)
    }

    private var transcript: [ChatMessage] {
        [
            ChatMessage(role: .system, content: "Base."),
            ChatMessage(
                role: .user, content: "Look",
                imageContent: [ImageContent(base64Data: "QUJD", mimeType: "image/png")]),
            ChatMessage(
                role: .assistant, content: "Reading.",
                toolCalls: [ChatToolCall(id: "call_ab_0", name: "read_file", argumentsJSON: #"{"path":"A.swift"}"#)],
                reasoning: "I should read."),
            ChatMessage(role: .tool, content: #"{"ok":true}"#, toolCallID: "call_ab_0"),
            ChatMessage(role: .user, content: "thanks"),
        ]
    }

    func testNoNativeFieldReachesTheWire() throws {
        let request = OpenAIChatWire.buildRequest(
            config: config, messages: transcript, tools: [readFile], mode: .promptTaught)
        XCTAssertNil(request.tools, "the catalog rides the system prompt, not `tools`")
        let wire = try json(request)
        for key in [#""tools""#, #""tool_calls""#, #""tool_call_id""#, #""reasoning_content""#, #""role":"tool""#] {
            XCTAssertFalse(wire.contains(key), "\(key) is a native-wire member: \(wire)")
        }
        XCTAssertFalse(wire.contains("I should read."), "reasoning is not replayed on a prompt-taught wire")
        XCTAssertTrue(wire.contains(#""stream":true"#))
        XCTAssertTrue(wire.contains(#""stream_options":{"include_usage":true}"#))
    }

    func testSystemPrompt_carriesTheHarmonyBlock_once() throws {
        let request = OpenAIChatWire.buildRequest(
            config: config, messages: transcript, tools: [readFile], mode: .promptTaught)
        XCTAssertEqual(request.messages.first?.role, "system")
        let system = try XCTUnwrap(request.messages.first?.content.text)
        XCTAssertEqual(
            system, ChatWireProjection.systemPrompt(messages: transcript, tools: [readFile], mode: .promptTaught))
        XCTAssertEqual(system.components(separatedBy: NativeLMStudioClient.harmonyBodyMarker).count, 2)
        XCTAssertTrue(system.contains("**read_file**"), "the prompt-taught block lists the catalog")
        XCTAssertEqual(request.messages.filter { $0.role == "system" }.count, 1)
    }

    func testTurns_areTheSharedProjection_inTheOpenAISpelling() throws {
        let request = OpenAIChatWire.buildRequest(
            config: config, messages: transcript, tools: [readFile], mode: .promptTaught)
        let turns = request.messages.dropFirst()
        XCTAssertEqual(turns.map(\.role), ["user", "assistant", "user"])
        // A multimodal user turn is the parts array: text first, then the image as a data URL.
        XCTAssertEqual(turns.first?.content, .parts([.text("Look"), .imageURL("data:image/png;base64,QUJD")]))
        XCTAssertEqual(
            turns.dropFirst().first?.content,
            .text("Reading." + HarmonyToolCallEnvelope.appendedWireText(for: transcript[2])))
        XCTAssertEqual(turns.last?.content, .text("[Tool Result]\n{\"ok\":true}\n\nthanks"))
        XCTAssertTrue(turns.allSatisfy { $0.toolCalls == nil && $0.toolCallID == nil && $0.reasoningContent == nil })
    }

    /// A screenshot tool result has no tool role to ride here: its image joins the user turn
    /// the result is folded into.
    func testToolResultImage_joinsTheMergedUserTurn() throws {
        let request = OpenAIChatWire.buildRequest(
            config: config,
            messages: [
                ChatMessage(role: .assistant, content: nil, toolCalls: [ChatToolCall(id: "c", name: "screen_capture", argumentsJSON: "")]),
                ChatMessage(role: .tool, content: "shot", toolCallID: "c",
                            imageContent: [ImageContent(base64Data: "REVG", mimeType: "image/jpeg")]),
            ],
            tools: [], mode: .promptTaught)
        XCTAssertEqual(request.messages.map(\.role), ["assistant", "user"])
        XCTAssertEqual(
            request.messages.last?.content,
            .parts([.text("[Tool Result]\nshot"), .imageURL("data:image/jpeg;base64,REVG")]))
    }

    func testImageOnlyUserTurn_hasNoEmptyTextPart() throws {
        let request = OpenAIChatWire.buildRequest(
            config: config,
            messages: [ChatMessage(role: .user, content: "", imageContent: [ImageContent(base64Data: "QUJD", mimeType: "image/png")])],
            tools: [], mode: .promptTaught)
        XCTAssertEqual(request.messages.first?.content, .parts([.imageURL("data:image/png;base64,QUJD")]))
    }

    func testToolLessRequest_hasNoSystemMessage_whenNoneWasGiven() throws {
        let request = OpenAIChatWire.buildRequest(
            config: config, messages: [ChatMessage(role: .user, content: "hi")], tools: [], mode: .promptTaught)
        XCTAssertEqual(request.messages.map(\.role), ["user"])
        XCTAssertEqual(try json(request), #"{"messages":[{"content":"hi","role":"user"}],"model":"m","stream":true,"stream_options":{"include_usage":true}}"#)
    }

    func testSamplingPins_rideBothWires() throws {
        var pinned = config
        pinned.temperature = 0
        pinned.maxOutputTokens = 64
        for mode in [ToolCallingMode.native, .promptTaught] {
            let wire = try json(OpenAIChatWire.buildRequest(
                config: pinned, messages: [ChatMessage(role: .user, content: "hi")], tools: [], mode: mode))
            XCTAssertTrue(wire.contains(#""temperature":0"#), wire)
            XCTAssertTrue(wire.contains(#""max_tokens":64"#), wire)
        }
    }

    /// The native arm with an empty catalog — a transcript that already holds native calls —
    /// keeps them as `tool_calls` and sends no `tools` member.
    func testNativeArm_withoutTools_keepsNativeCalls_andOmitsTheCatalog() throws {
        let wire = try json(OpenAIChatWire.buildRequest(
            config: config, messages: transcript, tools: [], mode: .native))
        XCTAssertTrue(wire.contains(#""tool_calls":[{"function":{"arguments":"{\"path\":\"A.swift\"}","name":"read_file"},"id":"call_ab_0","type":"function"}]"#), wire)
        XCTAssertTrue(wire.contains(#""reasoning_content":"I should read.""#))
        XCTAssertTrue(wire.contains(#"{"content":"{\"ok\":true}","role":"tool","tool_call_id":"call_ab_0"}"#))
        XCTAssertFalse(wire.contains(#""tools""#))
        XCTAssertFalse(wire.contains("<|call|>"))
    }
}
