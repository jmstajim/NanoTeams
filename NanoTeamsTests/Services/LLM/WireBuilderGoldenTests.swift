import XCTest

@testable import NanoTeams

/// Literal request bytes of every chat request builder, for ONE conversation that exercises each
/// shape decision at once: two system messages, a multimodal user turn, an assistant turn with
/// reasoning + prose + two calls (one with empty arguments), a tool result paired by id, one
/// paired by position, one that carries a screenshot, a run of two user turns, a closing
/// assistant turn.
///
/// Recorded 2026-11-30 BEFORE the OpenAI wire was lifted out from under
/// `OpenAICompatLMStudioClient` and the prompt-taught projection out of `OllamaClient`, so the
/// extraction could be held to "not one byte moves on LM Studio or Ollama": a server reuses its
/// prompt-prefix cache only on a byte-identical leading run, and a moved byte costs a full
/// re-prefill that still answers HTTP 200.
///
/// The system prompt carries `toolBlockMarker` by hand, so no builder appends its tool block and
/// the literals stay independent of that block's wording. The append itself is asserted against
/// the function that owns it, in `testToolBlock_isAppendedByEveryBuilder_whenTheMarkerIsAbsent`.
final class WireBuilderGoldenTests: XCTestCase {

    private var readFile: ToolSchema {
        ToolSchema(
            name: "read_file", description: "Read a file.",
            parameters: JSONSchema(
                type: "object", properties: ["path": JSONSchema.string("Path")], required: ["path"]))
    }

    private var listFiles: ToolSchema {
        ToolSchema(name: "list_files", description: "List files.", parameters: JSONSchema(type: "object"))
    }

    private var systemPrompt: String {
        "You are a role.\n\n## Tool Calling\n\n" + NativeLMStudioClient.toolBlockMarker + "not instructions."
    }

    private var conversation: [ChatMessage] {
        [
            ChatMessage(role: .system, content: systemPrompt),
            ChatMessage(role: .system, content: "Second system."),
            ChatMessage(
                role: .user, content: "Look at this",
                imageContent: [ImageContent(base64Data: "QUJD", mimeType: "image/png")]),
            ChatMessage(
                role: .assistant, content: "Reading.",
                toolCalls: [
                    ChatToolCall(id: "c1", name: "read_file", argumentsJSON: #"{"path":"A.swift"}"#),
                    ChatToolCall(id: "c2", name: "list_files", argumentsJSON: ""),
                ],
                reasoning: "I should read."),
            ChatMessage(role: .tool, content: #"{"ok":true}"#, toolCallID: "c1"),
            ChatMessage(role: .tool, content: "listing"),
            ChatMessage(
                role: .tool, content: "shot", toolCallID: "c3",
                imageContent: [ImageContent(base64Data: "REVG", mimeType: "image/jpeg")]),
            ChatMessage(role: .user, content: "thanks"),
            ChatMessage(role: .user, content: "and more"),
            ChatMessage(role: .assistant, content: "Done."),
        ]
    }

    private func config(_ provider: LLMProvider, _ mode: ToolCallingMode) -> LLMConfig {
        LLMConfig(
            provider: provider, baseURLString: "http://127.0.0.1:1", modelName: "m",
            toolCallingMode: mode)
    }

    private func json<T: Encodable>(_ value: T) throws -> String {
        String(decoding: try JSONCoderFactory.makeWireEncoder().encode(value), as: UTF8.self)
    }

    /// Compares against the recorded literal; on a mismatch the actual bytes go to a file,
    /// because `xcodebuild` strips assertion messages from its CLI output.
    private func assertGolden(
        _ actual: String, _ expected: String, name: String, file: StaticString = #filePath, line: UInt = #line
    ) {
        guard actual != expected else { return }
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("wire_golden_\(name).json")
        try? Data(actual.utf8).write(to: url)
        XCTFail("\(name): request bytes moved — actual written to \(url.path)", file: file, line: line)
    }

    private func escaped(_ text: String) throws -> String {
        // The JSON string body of `text`, as the wire encoder spells it.
        String(try json(text).dropFirst().dropLast())
    }

    // MARK: - Goldens

    func testOpenAICompat_native() throws {
        let request = OpenAICompatLMStudioClient.buildRequest(
            config: config(.lmStudio, .native), messages: conversation, tools: [readFile, listFiles])
        let system = try escaped(systemPrompt + "\n\nSecond system.")
        assertGolden(try json(request), Self.openAINative.replacingOccurrences(of: "§SYSTEM§", with: system), name: "openai_native")
    }

    func testOllama_native() throws {
        let request = OllamaClient.buildRequest(
            config: config(.ollama, .native), messages: conversation, tools: [readFile, listFiles])
        let system = try escaped(systemPrompt + "\n\nSecond system.")
        assertGolden(try json(request), Self.ollamaNative.replacingOccurrences(of: "§SYSTEM§", with: system), name: "ollama_native")
    }

    func testOllama_promptTaught() throws {
        let request = OllamaClient.buildRequest(
            config: config(.ollama, .promptTaught), messages: conversation, tools: [readFile, listFiles])
        let system = try escaped(systemPrompt + "\n\nSecond system.")
        assertGolden(try json(request), Self.ollamaPromptTaught.replacingOccurrences(of: "§SYSTEM§", with: system), name: "ollama_prompt_taught")
    }

    func testLMStudioNativeEndpoint_promptTaught() throws {
        let request = NativeLMStudioClient.buildRequest(
            config: config(.lmStudio, .promptTaught), messages: conversation, tools: [readFile, listFiles])
        let system = try escaped(systemPrompt + "\n\nSecond system.")
        assertGolden(try json(request), Self.lmStudioNativeEndpoint.replacingOccurrences(of: "§SYSTEM§", with: system), name: "lmstudio_native_endpoint")
    }

    // MARK: - The appended tool block

    func testToolBlock_isAppendedByEveryBuilder_whenTheMarkerIsAbsent() throws {
        let messages = [ChatMessage(role: .system, content: "Plain."), ChatMessage(role: .user, content: "go")]
        let tools = [readFile]
        func expected(_ mode: ToolCallingMode) -> String {
            TemplateResolver.appendingToolCallingSection(
                NativeLMStudioClient.buildToolSchemaSection(tools: tools, mode: mode), to: "Plain.")
        }

        let openAI = OpenAICompatLMStudioClient.buildRequest(
            config: config(.lmStudio, .native), messages: messages, tools: tools)
        XCTAssertEqual(openAI.messages.first?.content.text, expected(.native))

        let ollamaNative = OllamaClient.buildRequest(
            config: config(.ollama, .native), messages: messages, tools: tools)
        XCTAssertEqual(ollamaNative.messages.first?.content, expected(.native))

        let ollamaTaught = OllamaClient.buildRequest(
            config: config(.ollama, .promptTaught), messages: messages, tools: tools)
        XCTAssertEqual(ollamaTaught.messages.first?.content, expected(.promptTaught))

        let lmStudio = NativeLMStudioClient.buildRequest(
            config: config(.lmStudio, .promptTaught), messages: messages, tools: tools)
        XCTAssertEqual(lmStudio.systemPrompt, expected(.promptTaught))
    }

    func testNoToolBlock_onAToolLessRequest() throws {
        let messages = [ChatMessage(role: .system, content: "Plain."), ChatMessage(role: .user, content: "go")]
        XCTAssertEqual(
            OpenAICompatLMStudioClient.buildRequest(config: config(.lmStudio, .native), messages: messages, tools: [])
                .messages.first?.content.text, "Plain.")
        XCTAssertEqual(
            OllamaClient.buildRequest(config: config(.ollama, .promptTaught), messages: messages, tools: [])
                .messages.first?.content, "Plain.")
        XCTAssertEqual(
            NativeLMStudioClient.buildRequest(config: config(.lmStudio, .promptTaught), messages: messages, tools: [])
                .systemPrompt, "Plain.")
    }

    // MARK: - Recorded bytes (`§SYSTEM§` = the joined system prompt, JSON-escaped)

    private static let openAINative =
        #"{"messages":[{"content":"§SYSTEM§","role":"system"},{"content":[{"text":"Look at this","type":"text"},{"image_url":{"url":"data:image/png;base64,QUJD"},"type":"image_url"}],"role":"user"},{"content":"Reading.","reasoning_content":"I should read.","role":"assistant","tool_calls":[{"function":{"arguments":"{\"path\":\"A.swift\"}","name":"read_file"},"id":"c1","type":"function"},{"function":{"arguments":"{}","name":"list_files"},"id":"c2","type":"function"}]},{"content":"{\"ok\":true}","role":"tool","tool_call_id":"c1"},{"content":"listing","role":"tool","tool_call_id":"c2"},{"content":"shot","role":"tool","tool_call_id":"c3"},{"content":[{"image_url":{"url":"data:image/jpeg;base64,REVG"},"type":"image_url"}],"role":"user"},{"content":"thanks","role":"user"},{"content":"and more","role":"user"},{"content":"Done.","role":"assistant"}],"model":"m","stream":true,"stream_options":{"include_usage":true},"tools":[{"function":{"description":"Read a file.","name":"read_file","parameters":{"properties":{"path":{"description":"Path","type":"string"}},"required":["path"],"type":"object"}},"type":"function"},{"function":{"description":"List files.","name":"list_files","parameters":{"properties":{},"type":"object"}},"type":"function"}]}"#

    private static let ollamaNative =
        #"{"messages":[{"content":"§SYSTEM§","role":"system"},{"content":"Look at this","images":["QUJD"],"role":"user"},{"content":"Reading.","role":"assistant","thinking":"I should read.","tool_calls":[{"function":{"arguments":{"path":"A.swift"},"index":0,"name":"read_file"}},{"function":{"arguments":{},"index":1,"name":"list_files"}}]},{"content":"{\"ok\":true}","role":"tool","tool_name":"read_file"},{"content":"listing","role":"tool","tool_name":"list_files"},{"content":"shot","images":["REVG"],"role":"tool"},{"content":"thanks\n\nand more","role":"user"},{"content":"Done.","role":"assistant"}],"model":"m","stream":true,"tools":[{"function":{"description":"Read a file.","name":"read_file","parameters":{"properties":{"path":{"description":"Path","type":"string"}},"required":["path"],"type":"object"}},"type":"function"},{"function":{"description":"List files.","name":"list_files","parameters":{"properties":{},"type":"object"}},"type":"function"}]}"#

    private static let ollamaPromptTaught =
        #"{"messages":[{"content":"§SYSTEM§","role":"system"},{"content":"Look at this","images":["QUJD"],"role":"user"},{"content":"Reading.\n<|call|>{\"name\":\"read_file\",\"arguments\":{\"path\":\"A.swift\"}}<|end|>\n<|call|>{\"name\":\"list_files\",\"arguments\":{}}<|end|>","role":"assistant"},{"content":"[Tool Result]\n{\"ok\":true}\n\n[Tool Result]\nlisting\n\n[Tool Result]\nshot\n\nthanks\n\nand more","images":["REVG"],"role":"user"},{"content":"Done.","role":"assistant"}],"model":"m","stream":true}"#

    private static let lmStudioNativeEndpoint =
        #"{"input":[{"content":"Look at this\n\n[Assistant]\nReading.\n<|call|>{\"name\":\"read_file\",\"arguments\":{\"path\":\"A.swift\"}}<|end|>\n<|call|>{\"name\":\"list_files\",\"arguments\":{}}<|end|>\n\n[Tool Result]\n{\"ok\":true}\n\n[Tool Result]\nlisting\n\n[Tool Result]\nshot\n\nthanks\n\nand more\n\n[Assistant]\nDone.","type":"text"},{"data_url":"data:image/png;base64,QUJD","type":"image"},{"data_url":"data:image/jpeg;base64,REVG","type":"image"}],"model":"m","store":false,"stream":true,"system_prompt":"§SYSTEM§"}"#
}
