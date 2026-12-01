import XCTest

@testable import NanoTeams

/// `ChatWireProjection` — the rules every chat request builder applies before its own server's
/// spelling: the joined system prompt and its tool block, which wire a request rides, and the
/// prompt-taught fold. The builders' whole-request bytes are held by `WireBuilderGoldenTests`;
/// this is the rules on their own, corner cases included.
final class ChatWireProjectionTests: XCTestCase {

    private let readFile = ToolSchema(
        name: "read_file", description: "Read a file.",
        parameters: JSONSchema(type: "object", properties: ["path": JSONSchema.string("Path")], required: ["path"]))

    /// The rule reads the mode, the catalog and the transcript — never the provider.
    private func config(_ mode: ToolCallingMode) -> LLMConfig {
        LLMConfig(modelName: "m", toolCallingMode: mode)
    }

    // MARK: - System prompt

    func testJoinedSystemPrompt_joinsEverySystemMessage_whereverItStands() {
        let messages = [
            ChatMessage(role: .system, content: "A"),
            ChatMessage(role: .user, content: "u"),
            ChatMessage(role: .system, content: "B"),
            ChatMessage(role: .system, content: nil),
        ]
        XCTAssertEqual(ChatWireProjection.joinedSystemPrompt(messages), "A\n\nB")
    }

    func testJoinedSystemPrompt_isEmpty_withoutSystemMessages() {
        XCTAssertEqual(ChatWireProjection.joinedSystemPrompt([ChatMessage(role: .user, content: "u")]), "")
        XCTAssertEqual(ChatWireProjection.joinedSystemPrompt([]), "")
    }

    func testSystemPrompt_appendsTheBlockOfTheGivenMode() {
        let messages = [ChatMessage(role: .system, content: "Base.")]
        for mode in [ToolCallingMode.native, .promptTaught] {
            let prompt = ChatWireProjection.systemPrompt(messages: messages, tools: [readFile], mode: mode)
            XCTAssertEqual(
                prompt,
                TemplateResolver.appendingToolCallingSection(
                    NativeLMStudioClient.buildToolSchemaSection(tools: [readFile], mode: mode), to: "Base."))
            XCTAssertTrue(prompt.contains(NativeLMStudioClient.toolBlockMarker))
        }
        // The two bodies differ: only the prompt-taught one teaches the format and the catalog.
        let taught = ChatWireProjection.systemPrompt(messages: messages, tools: [readFile], mode: .promptTaught)
        let native = ChatWireProjection.systemPrompt(messages: messages, tools: [readFile], mode: .native)
        XCTAssertTrue(taught.contains(NativeLMStudioClient.harmonyBodyMarker))
        XCTAssertFalse(native.contains(NativeLMStudioClient.harmonyBodyMarker))
    }

    func testSystemPrompt_appendsNothing_whenTheMarkerIsAlreadyThere() {
        let body = "Base.\n\n" + NativeLMStudioClient.toolBlockMarker + "not instructions."
        let prompt = ChatWireProjection.systemPrompt(
            messages: [ChatMessage(role: .system, content: body)], tools: [readFile], mode: .promptTaught)
        XCTAssertEqual(prompt, body, "the sentence IS the claim that the block is already there")
    }

    func testSystemPrompt_appendsNothing_withoutTools() {
        let prompt = ChatWireProjection.systemPrompt(
            messages: [ChatMessage(role: .system, content: "Base.")], tools: [], mode: .promptTaught)
        XCTAssertEqual(prompt, "Base.")
    }

    func testSystemPrompt_isTheBlockAlone_whenThereIsNoSystemMessage() {
        let prompt = ChatWireProjection.systemPrompt(
            messages: [ChatMessage(role: .user, content: "u")], tools: [readFile], mode: .promptTaught)
        XCTAssertEqual(
            prompt,
            TemplateResolver.appendingToolCallingSection(
                NativeLMStudioClient.buildToolSchemaSection(tools: [readFile], mode: .promptTaught), to: ""))
        XCTAssertFalse(prompt.hasPrefix("\n"), "no leading separator before a block that opens the prompt")
    }

    // MARK: - Which wire

    func testUsesNativeWire_needsNativeMode() {
        let nativeTurn = ChatMessage(
            role: .assistant, content: nil,
            toolCalls: [ChatToolCall(id: "c1", name: "read_file", argumentsJSON: "{}")])
        XCTAssertFalse(ChatWireProjection.usesNativeWire(
            config: config(.promptTaught), tools: [readFile], messages: [nativeTurn]))
    }

    func testUsesNativeWire_withTools() {
        XCTAssertTrue(ChatWireProjection.usesNativeWire(
            config: config(.native), tools: [readFile], messages: [ChatMessage(role: .user, content: "u")]))
    }

    /// A context-compaction summary of a native step may arrive with no catalog; its
    /// transcript still holds native calls and must not be re-spelled as Harmony text.
    func testUsesNativeWire_withoutTools_whenTheTranscriptHoldsNativeCalls() {
        let nativeTurn = ChatMessage(
            role: .assistant, content: nil,
            toolCalls: [ChatToolCall(id: "c1", name: "read_file", argumentsJSON: "{}")])
        XCTAssertTrue(ChatWireProjection.usesNativeWire(config: config(.native), tools: [], messages: [nativeTurn]))
    }

    func testUsesNativeWire_isFalse_forAToolLessOneShot() {
        let messages = [
            ChatMessage(role: .system, content: "Judge."),
            ChatMessage(role: .user, content: "u"),
            ChatMessage(role: .assistant, content: "plain", toolCalls: []),
            ChatMessage(role: .assistant, content: "plain", toolCalls: nil),
        ]
        XCTAssertFalse(ChatWireProjection.usesNativeWire(config: config(.native), tools: [], messages: messages))
        XCTAssertFalse(ChatWireProjection.usesNativeWire(config: config(.native), tools: [], messages: []))
    }

    /// The LM Studio router predicate is this rule plus "the provider is LM Studio". Expected
    /// values are LITERALS: comparing the predicate with `usesNativeWire` would hold for any
    /// defect in the rule, since one is defined as the other.
    func testRouterPredicate_onLMStudio_followsTheRule_andIsFalseElsewhere() {
        let nativeTurn = ChatMessage(
            role: .assistant, content: nil,
            toolCalls: [ChatToolCall(id: "c1", name: "read_file", argumentsJSON: "{}")])
        let cases: [(ToolCallingMode, [ToolSchema], [ChatMessage], expected: Bool)] = [
            (.native, [readFile], [], true), (.native, [], [nativeTurn], true), (.native, [], [], false),
            (.promptTaught, [readFile], [nativeTurn], false),
        ]
        for (mode, tools, messages, expected) in cases {
            let lm = LLMConfig(provider: .lmStudio, toolCallingMode: mode)
            XCTAssertEqual(
                LLMClientRouter.usesOpenAICompatEndpoint(config: lm, tools: tools, messages: messages),
                expected, "\(mode), \(tools.count) tools, \(messages.count) messages")
            for other in LLMProvider.allCases where other != .lmStudio {
                XCTAssertFalse(LLMClientRouter.usesOpenAICompatEndpoint(
                    config: LLMConfig(provider: other, toolCallingMode: mode), tools: tools, messages: messages))
            }
        }
    }

    // MARK: - Prompt-taught turns

    func testToolResultText_labelsTheResult_evenWhenEmpty() {
        XCTAssertEqual(ChatWireProjection.toolResultText("{\"ok\":true}"), "[Tool Result]\n{\"ok\":true}")
        XCTAssertEqual(ChatWireProjection.toolResultText(nil), "[Tool Result]\n")
    }

    func testAssistantText_rematerialisesTheCallsAsHarmonyText() {
        let turn = ChatMessage(
            role: .assistant, content: "Reading.",
            toolCalls: [ChatToolCall(id: "c1", name: "read_file", argumentsJSON: #"{"path":"A.swift"}"#)])
        XCTAssertEqual(
            ChatWireProjection.assistantText(turn),
            "Reading." + HarmonyToolCallEnvelope.appendedWireText(for: turn))
        XCTAssertTrue(ChatWireProjection.assistantText(turn).contains("<|call|>"))
        XCTAssertEqual(ChatWireProjection.assistantText(ChatMessage(role: .assistant, content: nil)), "")
    }

    func testPromptTaughtTurns_mergeUserSideRuns_andKeepAssistantTurnsApart() {
        let png = ImageContent(base64Data: "QUJD", mimeType: "image/png")
        let jpeg = ImageContent(base64Data: "REVG", mimeType: "image/jpeg")
        let call = ChatMessage(
            role: .assistant, content: "Reading.",
            toolCalls: [ChatToolCall(id: "c1", name: "read_file", argumentsJSON: "{}")],
            reasoning: "thinking is not replayed on this wire")
        let turns = ChatWireProjection.promptTaughtTurns([
            ChatMessage(role: .system, content: "ignored here"),
            ChatMessage(role: .user, content: "Look", imageContent: [png]),
            call,
            ChatMessage(role: .tool, content: "one", toolCallID: "c1"),
            ChatMessage(role: .tool, content: "shot", imageContent: [jpeg]),
            ChatMessage(role: .user, content: "thanks"),
            ChatMessage(role: .assistant, content: "Done."),
        ])
        XCTAssertEqual(turns, [
            .init(role: .user, text: "Look", images: [png]),
            .init(role: .assistant, text: ChatWireProjection.assistantText(call), images: []),
            .init(role: .user, text: "[Tool Result]\none\n\n[Tool Result]\nshot\n\nthanks", images: [jpeg]),
            .init(role: .assistant, text: "Done.", images: []),
        ])
        XCTAssertFalse(turns.contains { $0.text.contains("thinking is not replayed") })
    }

    func testPromptTaughtTurns_keepAnEmptyUserMessageAsAPart() {
        let turns = ChatWireProjection.promptTaughtTurns([
            ChatMessage(role: .user, content: nil),
            ChatMessage(role: .user, content: "b"),
        ])
        XCTAssertEqual(turns, [.init(role: .user, text: "\n\nb", images: [])])
    }

    func testPromptTaughtTurns_assistantImagesAreNotCarried() {
        let turns = ChatWireProjection.promptTaughtTurns([
            ChatMessage(
                role: .assistant, content: "a",
                imageContent: [ImageContent(base64Data: "QUJD", mimeType: "image/png")]),
        ])
        XCTAssertEqual(turns, [.init(role: .assistant, text: "a", images: [])])
    }

    func testPromptTaughtTurns_twoAssistantTurnsInARow_stayTwo() {
        let turns = ChatWireProjection.promptTaughtTurns([
            ChatMessage(role: .assistant, content: "a"), ChatMessage(role: .assistant, content: "b"),
        ])
        XCTAssertEqual(turns.map(\.role), [.assistant, .assistant])
    }

    func testPromptTaughtTurns_emptyAndSystemOnly_yieldNothing() {
        XCTAssertEqual(ChatWireProjection.promptTaughtTurns([]), [])
        XCTAssertEqual(ChatWireProjection.promptTaughtTurns([ChatMessage(role: .system, content: "s")]), [])
    }
}
