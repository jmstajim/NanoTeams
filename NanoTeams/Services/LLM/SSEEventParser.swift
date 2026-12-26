import Foundation

// MARK: - SSE Event Parser

/// Stateful parser for Server-Sent Events from the LM Studio `/api/v1/chat` endpoint.
/// Tracks `event:` lines across SSE frames and decodes `data:` payloads into typed events.
///
/// Reasoning routing: LM Studio separates reasoning into `reasoning.delta` frames for a
/// model whose build ships a reasoning parser. For one that does not — a third-party
/// fine-tune the server has no parser for — reasoning arrives inline in `message.delta`
/// wrapped in `<think>…</think>`; `ThinkTagSplitter` re-routes those spans to the
/// thinking channel, the same splitter `OllamaChatStreamParser` runs on Ollama's
/// `message.content`. Until 2026-09-07 this parser passed `message.delta` through
/// untouched, so on such a build the reasoning reached the feed, the loop detector and
/// `HarmonyToolCallParser` as content, and the append-only wire replayed it as the
/// model's answer (playbook R2.3.1 / R2.3.3).
nonisolated struct SSEEventParser {

    enum ParsedEvent: Equatable {
        case contentDelta(String)
        case thinkingDelta(String)
        /// `generationTokensPerSecond` is LM Studio's `tokens_per_second` — server-measured
        /// DECODE rate, verbatim, the counterpart of Ollama's `generationNs` on the other side
        /// of the same fact. `reasoningOutputTokens` is how much of the output the server
        /// attributes to thinking. Both are recorded as sent; no threshold and no guard is
        /// applied here, exactly as none is applied to `modelLoadMs`.
        case chatEnd(
            usage: TokenUsage?,
            prefill: ServerPrefillReport?,
            generationTokensPerSecond: Double?,
            reasoningOutputTokens: Int?)
        case error(String)
        case processingProgress(Double)
        case ignored
    }

    private var currentEventType: String?
    private let decoder = JSONCoderFactory.makeWireDecoder()
    private var splitter = ThinkTagSplitter()

    /// Parse a single SSE line. Empty for a line that is not a `data:` payload (`event:`
    /// type headers, blanks); `[.ignored]` for a frame that yields nothing — an unhandled
    /// event type, an empty delta, or a delta held back whole because it ends in a viable
    /// `<think>` tag prefix. One `message.delta` can yield several events: a chunk that
    /// closes the leading think span is a thinking delta AND a content delta.
    mutating func parse(line: String) -> [ParsedEvent] {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)

        // Track SSE event type from `event: X` lines
        if trimmed.hasPrefix("event:") {
            currentEventType = trimmed
                .dropFirst(6)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return []
        }

        guard trimmed.hasPrefix("data:") else { return [] }

        let dataString = trimmed
            .dropFirst(5)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !dataString.isEmpty else { return [] }

        let data = Data(dataString.utf8)
        return parseEventData(data, eventType: currentEventType ?? "")
    }

    private mutating func parseEventData(_ data: Data, eventType: String) -> [ParsedEvent] {
        switch eventType {
        case "message.delta":
            return parseMessageDelta(data)
        case "reasoning.delta":
            return parseReasoningDelta(data)
        case "chat.end":
            return parseChatEnd(data)
        case "error":
            let event = try? decoder.decode(NativeLMStudioClient.ErrorEvent.self, from: data)
            return [.error(event?.message ?? "Stream error")]
        case "prompt_processing.start":
            return [.processingProgress(0.0)]
        case "prompt_processing.progress":
            return parseProcessingProgress(data)
        case "prompt_processing.end":
            return [.processingProgress(1.0)]
        default:
            return [.ignored]
        }
    }

    private mutating func parseMessageDelta(_ data: Data) -> [ParsedEvent] {
        guard let event = try? decoder.decode(NativeLMStudioClient.MessageDeltaEvent.self, from: data),
              let content = event.content, !content.isEmpty
        else { return [.ignored] }
        let routed = route(splitter.feed(content))
        return routed.isEmpty ? [.ignored] : routed
    }

    private func parseReasoningDelta(_ data: Data) -> [ParsedEvent] {
        guard let event = try? decoder.decode(NativeLMStudioClient.MessageDeltaEvent.self, from: data),
              let content = event.content, !content.isEmpty
        else { return [.ignored] }
        return [.thinkingDelta(content)]
    }

    private mutating func parseChatEnd(_ data: Data) -> [ParsedEvent] {
        guard let event = try? decoder.decode(NativeLMStudioClient.ChatEndEvent.self, from: data)
        else { return [.ignored] }
        let stats = event.stats
        let hasTokens = stats?.inputTokens != nil || stats?.outputTokens != nil
        let usage = hasTokens
            ? TokenUsage(inputTokens: stats?.inputTokens ?? 0, outputTokens: stats?.outputTokens ?? 0)
            : nil
        let prefill = stats.flatMap { statsValue -> ServerPrefillReport? in
            let report = ServerPrefillReport(
                modelLoadMs: statsValue.modelLoadTimeSeconds.map { $0 * 1000 },
                promptTokens: statsValue.inputTokens)
            return report.isEmpty ? nil : report
        }
        return route(splitter.flush()) + [.chatEnd(
            usage: usage,
            prefill: prefill,
            generationTokensPerSecond: stats?.tokensPerSecond,
            reasoningOutputTokens: stats?.reasoningOutputTokens)]
    }

    private func parseProcessingProgress(_ data: Data) -> [ParsedEvent] {
        guard let event = try? decoder.decode(
            NativeLMStudioClient.PromptProcessingProgressEvent.self, from: data)
        else { return [.ignored] }
        return [.processingProgress(event.progress)]
    }

    /// Drain at transport end — a stream that dies without `chat.end` (connection drop)
    /// must not lose the splitter's held-back tag prefix.
    mutating func finalize() -> [ParsedEvent] {
        route(splitter.flush())
    }

    private func route(_ split: ThinkTagSplitter.Output) -> [ParsedEvent] {
        split.routeEvents(thinking: ParsedEvent.thinkingDelta, content: ParsedEvent.contentDelta)
    }
}
