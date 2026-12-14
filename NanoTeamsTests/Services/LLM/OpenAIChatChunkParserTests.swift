import XCTest

@testable import NanoTeams

/// The `/v1/chat/completions` stream, replayed from chunks RECORDED on LM Studio 0.4.21
/// (2026-09-13, `gemma-4-26b-a4b-qat` and `qwen3.8-27b`) and on Splash 1.7.4 (2026-11-29) —
/// not from the OpenAI spec.
final class OpenAIChatChunkParserTests: XCTestCase {

    private var parser: OpenAIChatChunkParser!

    override func setUp() {
        super.setUp()
        parser = OpenAIChatChunkParser()
    }

    override func tearDown() {
        parser = nil
        super.tearDown()
    }

    private func line(_ json: String) -> [OpenAIChatChunkParser.ParsedEvent] {
        parser.parse(line: "data: " + json)
    }

    private static let head = #"{"id":"chatcmpl-x","object":"chat.completion.chunk","created":1,"model":"m","system_fingerprint":"m","#

    // MARK: - The recorded gemma stream, in order

    func testGemmaStream_reasoningThenCallPiecesThenFinishThenUsage() {
        XCTAssertEqual(
            line(Self.head + #""choices":[{"index":0,"delta":{"role":"assistant","reasoning_content":"\n"},"logprobs":null,"finish_reason":null}]}"#),
            [.thinkingDelta("\n")])
        XCTAssertEqual(
            line(Self.head + #""choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"268992578","type":"function","function":{"name":"list_files","arguments":""}}]},"logprobs":null,"finish_reason":null}]}"#),
            [.toolCallDeltas([.init(index: 0, id: "268992578", name: "list_files", argumentsDelta: "")])])
        XCTAssertEqual(
            line(Self.head + #""choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"type":"function","function":{"arguments":"{\"path\":\".\"}"}}]},"logprobs":null,"finish_reason":null}]}"#),
            [.toolCallDeltas([.init(index: 0, id: nil, name: nil, argumentsDelta: #"{"path":"."}"#)])])
        XCTAssertEqual(
            line(Self.head + #""choices":[{"index":0,"delta":{},"logprobs":null,"finish_reason":"tool_calls"}]}"#),
            [.finish(reason: "tool_calls")])
        XCTAssertEqual(
            line(Self.head + #""choices":[],"usage":{"prompt_tokens":163,"completion_tokens":19,"total_tokens":182,"completion_tokens_details":{"reasoning_tokens":1}}}"#),
            [.usage(TokenUsage(inputTokens: 163, outputTokens: 19), reasoningTokens: 1, cachedPromptTokens: nil)])
        XCTAssertEqual(parser.parse(line: "data: [DONE]"), [.done])
    }

    /// The pieces fold to one call through the app's accumulator — the same fold the step
    /// applies, so the parser's contract is "pieces in order", nothing more.
    func testPieces_foldToOneCallInTheAccumulator() {
        var accumulator = ToolCallAccumulator()
        accumulator.absorb([.init(index: 0, id: "268992578", name: "list_files", argumentsDelta: "")])
        accumulator.absorb([.init(index: 0, id: nil, name: nil, argumentsDelta: #"{"path":"."}"#)])
        let calls = accumulator.finalize()
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls.first?.providerID, "268992578")
        XCTAssertEqual(calls.first?.name, "list_files")
        XCTAssertEqual(calls.first?.argumentsJSON, #"{"path":"."}"#)
    }

    /// The template's newlines around NATIVE calls are ordinary content, and they arrive as
    /// their own events — never folded into the call. Shape reconstructed from the accumulated
    /// content of 101 LM Studio records (tasks 111–113, 2026-09-13/14, `ornith-1.5-35b-a3b-mlx`):
    /// every turn's content ended with exactly `calls + 1` newlines, i.e. `\n\n` before the
    /// first `<tool_call>` and one `\n` at each `</tool_call>` → `<tool_call>` boundary. The
    /// parser's contract is to say what the server said; keeping the newlines off the bubble
    /// is `StreamingPreviewManager`'s (`StreamingPreviewManagerTrailingWhitespaceTests`).
    func testNewlinesAroundNativeCalls_areContentDeltas_separateFromTheCalls() {
        XCTAssertEqual(
            line(Self.head + #""choices":[{"index":0,"delta":{"content":"\n\n"},"logprobs":null,"finish_reason":null}]}"#),
            [.contentDelta("\n\n")])
        XCTAssertEqual(
            line(Self.head + #""choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"a1","type":"function","function":{"name":"read_file","arguments":"{\"path\":\"A.swift\"}"}}]},"logprobs":null,"finish_reason":null}]}"#),
            [.toolCallDeltas([.init(index: 0, id: "a1", name: "read_file", argumentsDelta: #"{"path":"A.swift"}"#)])])
        XCTAssertEqual(
            line(Self.head + #""choices":[{"index":0,"delta":{"content":"\n"},"logprobs":null,"finish_reason":null}]}"#),
            [.contentDelta("\n")])
        XCTAssertEqual(
            line(Self.head + #""choices":[{"index":0,"delta":{"tool_calls":[{"index":1,"id":"a2","type":"function","function":{"name":"read_file","arguments":"{\"path\":\"B.swift\"}"}}]},"logprobs":null,"finish_reason":null}]}"#),
            [.toolCallDeltas([.init(index: 1, id: "a2", name: "read_file", argumentsDelta: #"{"path":"B.swift"}"#)])])
    }

    // MARK: - Reasoning under both names, and the inline fallback

    func testReasoning_underEitherFieldName() {
        XCTAssertEqual(line(#"{"choices":[{"delta":{"reasoning_content":"a"}}]}"#), [.thinkingDelta("a")])
        XCTAssertEqual(line(#"{"choices":[{"delta":{"reasoning":"b"}}]}"#), [.thinkingDelta("b")])
    }

    func testContent_afterReasoning() {
        XCTAssertEqual(line(#"{"choices":[{"delta":{"content":"\n\n"}}]}"#), [.contentDelta("\n\n")])
    }

    /// No reasoning field at all — a build with no parser for the loaded model — puts the
    /// reasoning inline; the splitter re-routes it exactly as the two sibling parsers do.
    func testInlineThinkTag_isReroutedToThinking() {
        XCTAssertEqual(line(#"{"choices":[{"delta":{"content":"<think>r</think>a"}}]}"#),
                       [.thinkingDelta("r"), .contentDelta("a")])
    }

    func testThinkTagSplitAcrossChunks() {
        XCTAssertEqual(line(#"{"choices":[{"delta":{"content":"<th"}}]}"#), [])
        XCTAssertEqual(line(#"{"choices":[{"delta":{"content":"ink>abc</th"}}]}"#), [.thinkingDelta("abc")])
        XCTAssertEqual(line(#"{"choices":[{"delta":{"content":"ink>ok"}}]}"#), [.contentDelta("ok")])
    }

    func testHeldBackPrefix_isDrainedAtFinishAndAtTransportEnd() {
        XCTAssertEqual(line(#"{"choices":[{"delta":{"content":"<thi"}}]}"#), [])
        XCTAssertEqual(line(#"{"choices":[{"delta":{},"finish_reason":"stop"}]}"#),
                       [.contentDelta("<thi"), .finish(reason: "stop")])
        XCTAssertEqual(parser.finalize(), [])
        var fresh = OpenAIChatChunkParser()
        _ = fresh.parse(line: #"data: {"choices":[{"delta":{"content":"<thi"}}]}"#)
        XCTAssertEqual(fresh.finalize(), [.contentDelta("<thi")])
    }

    // MARK: - Length, errors, framing

    /// The gemma reasoning loop (2026-09-13): 599 tokens of reasoning about a tool the
    /// schema lacks, then `length` — the reason `handleNoToolCalls` acts on.
    func testFinishLength_isReportedVerbatim() {
        XCTAssertEqual(line(#"{"choices":[{"delta":{},"finish_reason":"length"}]}"#), [.finish(reason: "length")])
    }

    func testErrorChunk_inEitherEnvelopeShape() {
        XCTAssertEqual(line(#"{"error":{"message":"Model not loaded"}}"#), [.error(.init(message: "Model not loaded"))])
        XCTAssertEqual(line(#"{"error":"boom"}"#), [.error(.init(message: "boom"))])
        XCTAssertEqual(line(#"{"error":{}}"#), [.error(.init(message: nil))])
    }

    func testNonDataLines_andBlankLines_areFraming() {
        XCTAssertEqual(parser.parse(line: ""), [])
        XCTAssertEqual(parser.parse(line: "event: ping"), [])
        XCTAssertEqual(parser.parse(line: ": keep-alive"), [])
    }

    func testUndecodablePayload_isNoise() {
        XCTAssertEqual(parser.parse(line: "data: {not json"), [])
    }

    func testUsageWithNoCounts_emitsNothing() {
        XCTAssertEqual(line(#"{"choices":[],"usage":{}}"#), [])
    }

    /// A mistyped count must not cost the chunk its delta (the lenient-telemetry rule).
    func testMalformedUsage_doesNotDiscardTheDelta() {
        XCTAssertEqual(line(#"{"choices":[{"delta":{"content":"x"}}],"usage":"fast"}"#), [.contentDelta("x")])
    }

    func testMalformedToolCallPiece_doesNotDiscardTheContentBesideIt() {
        XCTAssertEqual(line(#"{"choices":[{"delta":{"content":"x","tool_calls":"nope"}}]}"#), [.contentDelta("x")])
    }

    func testToolCallDelta_withoutIndex_fallsBackToPosition() {
        XCTAssertEqual(
            line(#"{"choices":[{"delta":{"tool_calls":[{"id":"a","function":{"name":"f","arguments":"{}"}},{"id":"b","function":{"name":"g","arguments":"{}"}}]}}]}"#),
            [.toolCallDeltas([.init(index: 0, id: "a", name: "f", argumentsDelta: "{}"),
                              .init(index: 1, id: "b", name: "g", argumentsDelta: "{}")])])
    }

    func testToolCallDelta_withoutIndexAcrossMultipleChunks_tracksStreamWideSlotsAndContinuations() {
        var events: [OpenAIChatChunkParser.ParsedEvent] = []
        events += line(#"{"choices":[{"delta":{"tool_calls":[{"id":"c0","function":{"name":"read_file","arguments":""}}]}}]}"#)
        events += line(#"{"choices":[{"delta":{"tool_calls":[{"function":{"arguments":"{\"path\":\"A.swift\"}"}}]}}]}"#)
        events += line(#"{"choices":[{"delta":{"tool_calls":[{"id":"c1","function":{"name":"read_file","arguments":""}}]}}]}"#)
        events += line(#"{"choices":[{"delta":{"tool_calls":[{"function":{"arguments":"{\"path\":\"B.swift\"}"}}]}}]}"#)

        XCTAssertEqual(events, [
            .toolCallDeltas([.init(index: 0, id: "c0", name: "read_file", argumentsDelta: "")]),
            .toolCallDeltas([.init(index: 0, id: nil, name: nil, argumentsDelta: #"{"path":"A.swift"}"#)]),
            .toolCallDeltas([.init(index: 1, id: "c1", name: "read_file", argumentsDelta: "")]),
            .toolCallDeltas([.init(index: 1, id: nil, name: nil, argumentsDelta: #"{"path":"B.swift"}"#)]),
        ])

        var accumulator = ToolCallAccumulator()
        for case .toolCallDeltas(let deltas) in events { accumulator.absorb(deltas) }
        let calls = accumulator.finalize()
        XCTAssertEqual(calls.count, 2)
        XCTAssertEqual(calls.map(\.providerID), ["c0", "c1"])
        XCTAssertEqual(calls.map(\.argumentsJSON), [#"{"path":"A.swift"}"#, #"{"path":"B.swift"}"#])
    }

    func testToolCallDelta_explicitIndexAdvancesFallbackCounter() {
        XCTAssertEqual(
            line(#"{"choices":[{"delta":{"tool_calls":[{"index":2,"id":"c2","function":{"name":"f","arguments":"{}"}}]}}]}"#),
            [.toolCallDeltas([.init(index: 2, id: "c2", name: "f", argumentsDelta: "{}")])])
        XCTAssertEqual(
            line(#"{"choices":[{"delta":{"tool_calls":[{"id":"c3","function":{"name":"g","arguments":"{}"}}]}}]}"#),
            [.toolCallDeltas([.init(index: 3, id: "c3", name: "g", argumentsDelta: "{}")])])
    }
    // MARK: - Splash 1.7.4 (recorded 2026-11-29, `unsloth/Qwen3.6-35B-A3B-GGUF:UD-Q4_K_M`)

    private static let splashHead = #"{"id":"chatcmpl-022816d0","object":"chat.completion.chunk","created":1795990312,"model":"unsloth/Qwen3.6-35B-A3B-GGUF:UD-Q4_K_M","#

    func testSplash_openingChunk_andEmptyDeltaKeepAlive_areNoEvents() {
        XCTAssertEqual(line(Self.splashHead + #""choices":[{"index":0,"delta":{"role":"assistant","content":""},"finish_reason":null}]}"#), [])
        XCTAssertEqual(line(Self.splashHead + #""choices":[{"index":0,"delta":{},"finish_reason":null}]}"#), [])
    }

    /// Before the engine admits the request the keep-alive is an SSE comment, not a `data:`
    /// line: framing, like a blank line.
    func testSplash_keepAliveComment_isFraming() {
        XCTAssertEqual(parser.parse(line: ": splash-keepalive"), [])
    }

    func testSplash_reasoningRidesReasoningContent() {
        XCTAssertEqual(
            line(Self.splashHead + #""choices":[{"index":0,"delta":{"reasoning_content":"Thinking"},"finish_reason":null}]}"#),
            [.thinkingDelta("Thinking")])
    }

    /// The first piece of a call is a HEADER — id and name, no `arguments` key at all — and
    /// the arguments follow as fragments. Two calls in one turn carry their own index.
    func testSplash_callHeaderWithoutArguments_thenFragments_foldToWholeCalls() {
        var events: [OpenAIChatChunkParser.ParsedEvent] = []
        events += line(Self.splashHead + #""choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"call_022816d0_0","type":"function","function":{"name":"read_file"}}]},"finish_reason":null}]}"#)
        events += line(Self.splashHead + #""choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"function":{"arguments":"{"}}]},"finish_reason":null}]}"#)
        events += line(Self.splashHead + #""choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"function":{"arguments":"\"path\":\"README.md\"}"}}]},"finish_reason":null}]}"#)
        events += line(Self.splashHead + #""choices":[{"index":0,"delta":{"tool_calls":[{"index":1,"id":"call_022816d0_1","type":"function","function":{"name":"read_file"}}]},"finish_reason":null}]}"#)
        events += line(Self.splashHead + #""choices":[{"index":0,"delta":{"tool_calls":[{"index":1,"function":{"arguments":"{\"path\":\"Package.swift\"}"}}]},"finish_reason":null}]}"#)

        XCTAssertEqual(events.first, .toolCallDeltas([
            .init(index: 0, id: "call_022816d0_0", name: "read_file", argumentsDelta: nil)
        ]))
        var accumulator = ToolCallAccumulator()
        for case .toolCallDeltas(let deltas) in events { accumulator.absorb(deltas) }
        let calls = accumulator.finalize()
        XCTAssertEqual(calls.map(\.name), ["read_file", "read_file"])
        XCTAssertEqual(calls.map(\.providerID), ["call_022816d0_0", "call_022816d0_1"])
        XCTAssertEqual(calls.map(\.argumentsJSON), [#"{"path":"README.md"}"#, #"{"path":"Package.swift"}"#])
    }

    /// The finishing chunk carries `timings` beside `finish_reason`; only the rate is read.
    func testSplash_finishChunk_reportsTheReasonAndTheServersOwnRate() {
        XCTAssertEqual(
            line(Self.splashHead + #""choices":[{"index":0,"delta":{},"finish_reason":"tool_calls"}],"timings":{"prompt_n":344,"prompt_ms":155.52,"prompt_per_second":2211.9,"predicted_n":160,"predicted_ms":1062.767,"predicted_per_second":149.60946284557198,"cache_n":0,"draft_n":339,"draft_n_accepted":117}}"#),
            [.finish(reason: "tool_calls"), .timings(predictedPerSecond: 149.60946284557198)])
    }

    /// A rate the server could not compute is `0.0` on the wire, and is not a rate.
    func testSplash_zeroNegativeOrMistypedRate_isNotARate() {
        for rate in ["0.0", "0", "-3.5", "\"fast\"", "null"] {
            XCTAssertEqual(
                line(Self.splashHead + #""choices":[{"index":0,"delta":{},"finish_reason":"stop"}],"timings":{"predicted_per_second":\#(rate)}}"#),
                [.finish(reason: "stop")], "rate \(rate)")
        }
    }

    /// The usage chunk: `choices` is EMPTY, the cached count rides `prompt_tokens_details`,
    /// and the server's own wall clock rides `metrics.request_latency`.
    func testSplash_usageChunk_carriesCachedTokensAndTheServerClock() {
        XCTAssertEqual(
            line(Self.splashHead + #""choices":[],"usage":{"prompt_tokens":719,"completion_tokens":182,"total_tokens":901,"prompt_tokens_details":{"cached_tokens":640,"prefix_tokens":672,"state_source":"memory","lost_state":false,"reuse_end":"kv_without_state","reuse_end_tokens":32},"completion_tokens_details":{"reasoning_tokens":154}},"metrics":{"prefill":{"tokens":79},"decode":{"tokens":181},"request_latency":{"start_to_first_token_ms":86.816,"first_token_to_done_ms":1062.767,"wall_ms":1218.47,"ttft_ms":87.0,"queue_to_start_ms":0.18,"stream_tokens_per_second":149.6},"cache":{"status":"hit","matched_tokens":640,"deduplicated_tokens":32,"lane":0}}}"#),
            [
                .usage(
                    TokenUsage(inputTokens: 719, outputTokens: 182), reasoningTokens: 154, cachedPromptTokens: 640,
                    cacheStatement: ServerCacheStatement(lostState: false, reuseEnd: "kv_without_state")),
                .serverWallMs(1218.47),
            ])
    }

    /// `lost_state` and `reuse_end` are read verbatim beside the count — the server's statement
    /// that it lost reuse it had — and a detail object carrying neither states nothing.
    ///
    /// RED: drop `lostState` / `reuseEnd` from `Usage`'s `PromptDetailKeys` → the statement is nil.
    func testSplash_usageChunk_carriesTheServersCacheStatement() {
        XCTAssertEqual(
            line(#"{"choices":[],"usage":{"prompt_tokens":5040,"completion_tokens":3,"prompt_tokens_details":{"cached_tokens":640,"prefix_tokens":5024,"state_source":"memory","lost_state":true,"reuse_end":"kv_without_state","reuse_end_tokens":4384}}}"#),
            [.usage(
                TokenUsage(inputTokens: 5040, outputTokens: 3), reasoningTokens: nil, cachedPromptTokens: 640,
                cacheStatement: ServerCacheStatement(lostState: true, reuseEnd: "kv_without_state"))])
        XCTAssertEqual(
            line(#"{"choices":[],"usage":{"prompt_tokens":16,"completion_tokens":1,"prompt_tokens_details":{"cached_tokens":0,"lost_state":"yes","reuse_end":7}}}"#),
            [.usage(TokenUsage(inputTokens: 16, outputTokens: 1), reasoningTokens: nil, cachedPromptTokens: 0)],
            "a mistyped statement is no statement")
    }

    /// A cold request says so with an explicit zero — which is a count, not an absence.
    func testSplash_zeroCachedTokens_isReportedAsZero_andAbsenceAsNil() {
        XCTAssertEqual(
            line(#"{"choices":[],"usage":{"prompt_tokens":16,"completion_tokens":64,"prompt_tokens_details":{"cached_tokens":0}}}"#),
            [.usage(TokenUsage(inputTokens: 16, outputTokens: 64), reasoningTokens: nil, cachedPromptTokens: 0)])
        XCTAssertEqual(
            line(#"{"choices":[],"usage":{"prompt_tokens":16,"completion_tokens":64,"prompt_tokens_details":{}}}"#),
            [.usage(TokenUsage(inputTokens: 16, outputTokens: 64), reasoningTokens: nil, cachedPromptTokens: nil)])
        XCTAssertEqual(
            line(#"{"choices":[],"usage":{"prompt_tokens":16,"completion_tokens":64,"prompt_tokens_details":{"cached_tokens":"many"}}}"#),
            [.usage(TokenUsage(inputTokens: 16, outputTokens: 64), reasoningTokens: nil, cachedPromptTokens: nil)])
    }

    func testSplash_nonPositiveWallClock_isNotReported() {
        XCTAssertEqual(line(#"{"choices":[],"metrics":{"request_latency":{"wall_ms":0}}}"#), [])
        XCTAssertEqual(line(#"{"choices":[],"metrics":{"request_latency":{}}}"#), [])
        XCTAssertEqual(line(#"{"choices":[],"metrics":{}}"#), [])
    }

    /// A refusal that arrives after the response opened with 200: the frame is typed, and its
    /// `code` is what the refusal is classified by.
    func testSplash_errorFrame_keepsItsTypeAndCode() {
        XCTAssertEqual(
            line(#"{"error":{"message":"prompt does not fit in this server's memory: 90000 tokens > 60000 tokens it holds for this request now","type":"invalid_request_error","code":"context_length_exceeded"}}"#),
            [.error(.init(
                message: "prompt does not fit in this server's memory: 90000 tokens > 60000 tokens it holds for this request now",
                type: "invalid_request_error", code: "context_length_exceeded"))])
        XCTAssertEqual(
            line(#"{"error":{"message":"engine is restarting","type":"server_error","code":"engine_recovering"}}"#),
            [.error(.init(message: "engine is restarting", type: "server_error", code: "engine_recovering"))])
    }

    func testErrorFrame_withANumericOrNullCode_stillReadsItsMessage() {
        XCTAssertEqual(
            line(#"{"error":{"message":"boom","type":"server_error","code":503}}"#),
            [.error(.init(message: "boom", type: "server_error", code: "503"))])
        XCTAssertEqual(
            line(#"{"error":{"message":"boom","type":null,"code":null}}"#),
            [.error(.init(message: "boom"))])
        XCTAssertEqual(
            line(#"{"error":{"message":"boom","type":7,"code":{"nested":true}}}"#),
            [.error(.init(message: "boom"))])
    }

    /// A stream that dies after the usage chunk, with no `[DONE]`, has lost nothing: every event
    /// the lines carried, then whatever `finalize()` releases, is the whole stream.
    /// RED: drop the content delta in `parse` → the concatenation lacks `.contentDelta("Hi")`.
    func testSplash_streamWithoutDone_losesNothing() {
        var events: [OpenAIChatChunkParser.ParsedEvent] = []
        events += line(Self.splashHead + #""choices":[{"index":0,"delta":{"content":"Hi"},"finish_reason":null}]}"#)
        events += line(#"{"choices":[],"usage":{"prompt_tokens":16,"completion_tokens":2,"prompt_tokens_details":{"cached_tokens":0}}}"#)
        events += parser.finalize()
        XCTAssertEqual(events, [
            .contentDelta("Hi"),
            .usage(TokenUsage(inputTokens: 16, outputTokens: 2), reasoningTokens: nil, cachedPromptTokens: 0),
        ])
    }

    /// Content that ends on a partial `<think` prefix is HELD by the splitter — it may be the
    /// start of a reasoning block — and a stream that dies there must release it as content at
    /// `finalize()`, not swallow it.
    /// RED: make `finalize()` return `[]` → the held "<thi" is lost.
    func testSplash_streamWithoutDone_releasesAHeldTagPrefix() {
        var events: [OpenAIChatChunkParser.ParsedEvent] = []
        events += line(Self.splashHead + #""choices":[{"index":0,"delta":{"content":"answer <thi"},"finish_reason":null}]}"#)
        XCTAssertFalse(
            events.contains(.contentDelta("answer <thi")),
            "anti-vacuum: the splitter must hold the prefix back, or this test checks nothing: \(events)")
        events += parser.finalize()
        let content = events.compactMap { event -> String? in
            if case .contentDelta(let text) = event { return text }
            return nil
        }.joined()
        XCTAssertEqual(content, "answer <thi")
        XCTAssertEqual(parser.finalize(), [], "a second finalize releases nothing twice")
    }
}
