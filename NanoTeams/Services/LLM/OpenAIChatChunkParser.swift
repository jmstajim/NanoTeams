import Foundation

// MARK: - OpenAI Chat Chunk Parser

/// Stateful parser for the OpenAI-shaped `/v1/chat/completions` stream LM Studio and Splash
/// serve: SSE frames whose every payload is `data: <json>` and whose terminator is
/// `data: [DONE]`. There are no `event:` lines — the chunk's own fields say what it carries.
///
/// Chunk shapes, all measured on LM Studio 0.4.21 (2026-09-13, `probes/*.sse`):
///   `{"choices":[{"delta":{"role":"assistant","reasoning_content":"…"}}]}` — reasoning
///   `{"choices":[{"delta":{"content":"…"}}]}` — prose
///   `{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"…","type":"function","function":{"name":"…","arguments":""}}]}}]}`
///   `{"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"{…}"}}]}}]}` — the pieces
///   `{"choices":[{"delta":{},"finish_reason":"tool_calls"}]}` — or `"stop"` / `"length"`
///   `{"choices":[],"usage":{"prompt_tokens":…,"completion_tokens":…,"completion_tokens_details":{"reasoning_tokens":…}}}`
///
/// Splash 1.7.4 (measured 2026-11-29) sends the same shapes with four differences, all read:
/// the first tool-call piece is a header with NO `arguments` key; the finishing chunk carries a
/// top-level `timings`; the usage chunk adds `prompt_tokens_details` and a top-level
/// `metrics`; and a keep-alive is either an SSE comment (`: splash-keepalive`, not a `data:`
/// line, so framing) or a chunk with an empty delta (no event).
///
/// Reasoning routing: the server puts reasoning on `reasoning_content` (LM Studio's own default
/// app setting, and Splash's only spelling) or `reasoning` (gpt-oss-class models) — both read.
/// When it puts NONE there — the setting off, or a model the build has no parser for —
/// reasoning arrives inline in `content` wrapped in `<think>…</think>`, and `ThinkTagSplitter`
/// re-routes it exactly as the two sibling parsers do (`ThinkTagRoutingParityTests` holds all
/// three side by side).
nonisolated struct OpenAIChatChunkParser {

    enum ParsedEvent: Equatable {
        case contentDelta(String)
        case thinkingDelta(String)
        case toolCallDeltas([StreamEvent.ToolCallDelta])
        /// `finish_reason`, verbatim — `stop`, `tool_calls`, `length`.
        case finish(reason: String)
        /// `cachedPromptTokens` — `prompt_tokens_details.cached_tokens`, verbatim, nil when the
        /// server sent no such member; `cacheStatement` — its `lost_state` / `reuse_end`, nil when
        /// it sent neither.
        case usage(
            TokenUsage, reasoningTokens: Int?, cachedPromptTokens: Int?,
            cacheStatement: ServerCacheStatement? = nil)
        /// `timings.predicted_per_second`, when the chunk carried a positive, finite one. A
        /// server that could not compute its rate sends `0.0`, which is not a rate.
        case timings(predictedPerSecond: Double)
        /// `metrics.request_latency.wall_ms`, when positive.
        case serverWallMs(Double)
        /// The `error` member of a frame. Typed, not flattened to its message: after the
        /// response has opened with 200 the frame's `code` and `type` are all that is left to
        /// classify the refusal by.
        case error(OpenAIChatWire.ErrorDetail)
        /// `data: [DONE]`.
        case done
    }

    private let decoder = JSONCoderFactory.makeWireDecoder()
    private var splitter = ThinkTagSplitter()
    /// Stream-wide fallback slot counter for tool-call deltas that omit `index`.
    /// Advanced past every explicit `index` too so numbered and unnumbered chunks never collide.
    private var nextToolCallIndex = 0

    /// Parse one line of the stream. Blank lines and non-`data:` lines are SSE framing and
    /// yield nothing; a `data:` payload that does not decode is transport noise and yields
    /// nothing either, exactly as the NDJSON parser treats an undecodable line.
    mutating func parse(line: String) -> [ParsedEvent] {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("data:") else { return [] }
        let payload = trimmed.dropFirst(5).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !payload.isEmpty else { return [] }
        if payload == "[DONE]" {
            return route(splitter.flush()) + [.done]
        }
        guard let chunk = try? decoder.decode(
            OpenAIChatWire.ChatCompletionChunk.self, from: Data(payload.utf8))
        else { return [] }

        if let error = chunk.error {
            return [.error(error)]
        }

        var events: [ParsedEvent] = []
        for choice in chunk.choices {
            events.append(contentsOf: eventsForChoice(choice))
        }
        events.append(contentsOf: metadataEvents(for: chunk))
        return events
    }

    private mutating func eventsForChoice(
        _ choice: OpenAIChatWire.ChatCompletionChunk.Choice
    ) -> [ParsedEvent] {
        var events: [ParsedEvent] = []
        if let delta = choice.delta {
            events.append(contentsOf: eventsForDelta(delta))
        }
        if let reason = choice.finishReason, !reason.isEmpty {
            events.append(contentsOf: route(splitter.flush()))
            events.append(.finish(reason: reason))
        }
        return events
    }

    private mutating func eventsForDelta(
        _ delta: OpenAIChatWire.ChatCompletionChunk.Delta
    ) -> [ParsedEvent] {
        var events: [ParsedEvent] = []
        if let reasoning = delta.reasoningDelta, !reasoning.isEmpty {
            events.append(.thinkingDelta(reasoning))
        }
        if let content = delta.content, !content.isEmpty {
            events.append(contentsOf: route(splitter.feed(content)))
        }
        if let calls = delta.toolCalls, !calls.isEmpty {
            events.append(.toolCallDeltas(calls.map { resolveToolCallDelta($0) }))
        }
        return events
    }

    private mutating func resolveToolCallDelta(
        _ call: OpenAIChatWire.ChatCompletionChunk.ToolCallDelta
    ) -> StreamEvent.ToolCallDelta {
        let resolvedIndex: Int
        if let index = call.index {
            resolvedIndex = index
            nextToolCallIndex = max(nextToolCallIndex, index + 1)
        } else if !(call.id ?? "").isEmpty || !(call.function?.name ?? "").isEmpty {
            resolvedIndex = nextToolCallIndex
            nextToolCallIndex += 1
        } else {
            resolvedIndex = max(0, nextToolCallIndex - 1)
        }
        return StreamEvent.ToolCallDelta(
            index: resolvedIndex,
            id: call.id,
            name: call.function?.name,
            argumentsDelta: call.function?.arguments)
    }

    private func metadataEvents(for chunk: OpenAIChatWire.ChatCompletionChunk) -> [ParsedEvent] {
        var events: [ParsedEvent] = []
        if let usage = chunk.usage,
           usage.promptTokens != nil || usage.completionTokens != nil
        {
            events.append(.usage(
                TokenUsage(
                    inputTokens: usage.promptTokens ?? 0,
                    outputTokens: usage.completionTokens ?? 0),
                reasoningTokens: usage.reasoningTokens,
                cachedPromptTokens: usage.cachedPromptTokens,
                cacheStatement: usage.cacheStatement))
        }
        if let rate = chunk.timings?.predictedPerSecond, rate > 0, rate.isFinite {
            events.append(.timings(predictedPerSecond: rate))
        }
        if let wallMs = chunk.metrics?.wallMs, wallMs > 0, wallMs.isFinite {
            events.append(.serverWallMs(wallMs))
        }
        return events
    }

    /// Drain at transport end — a stream that dies without `[DONE]` must not lose the
    /// splitter's held-back tag prefix.
    mutating func finalize() -> [ParsedEvent] {
        route(splitter.flush())
    }

    private func route(_ split: ThinkTagSplitter.Output) -> [ParsedEvent] {
        split.routeEvents(thinking: ParsedEvent.thinkingDelta, content: ParsedEvent.contentDelta)
    }
}
