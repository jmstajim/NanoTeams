import Foundation

/// The OpenAI-shaped `POST /v1/chat/completions` wire: the request, its streaming chunk, the
/// error envelope. One spelling for every server that speaks it — LM Studio's compat endpoint
/// (`OpenAICompatLMStudioClient`) and Splash (`SplashClient`) — so a shape decision is made once
/// and neither client can drift from the other.
///
/// It lived inside `OpenAICompatLMStudioClient` until 2026-11-30, when a second server needed
/// the same bytes: the types moved here UNEDITED (`WireBuilderGoldenTests` holds the LM Studio
/// request to the byte), and what was added is decode-only.
///
/// Every key is spelled explicitly — the wire decoder has no snake_case strategy — and every
/// telemetry field decodes leniently, the rule both sibling clients' chunk types follow
/// (`OllamaClient.ChatChunk`, `ChatEndEvent.Stats`).
nonisolated enum OpenAIChatWire {

    /// The route, as path components under the server's base URL.
    static let chatCompletionsPath = ["v1", "chat", "completions"]

    // MARK: - Request

    /// `POST /v1/chat/completions`. Carries the SAME sampling policy as the two other request
    /// types: nothing beyond the optional `temperature` (the judge pin) and the benchmark's
    /// output cap, whose spelling here is `max_tokens` — the OpenAI name, distinct from the
    /// native endpoint's `max_output_tokens` (`NativeChatRequest`). Absent for every role step.
    struct ChatCompletionRequest: Encodable {
        var model: String
        var messages: [Message]
        /// The native tool catalog. Absent (not `[]`) on a tool-less request.
        var tools: [NativeToolDeclaration]?
        var stream: Bool
        /// `{"include_usage": true}` — without it the stream carries no token counts at all
        /// (measured 2026-09-13, LM Studio 0.4.21; Splash 1.7.4 the same, 2026-11-29).
        var streamOptions: StreamOptions?
        var temperature: Double?
        var maxTokens: Int?

        enum CodingKeys: String, CodingKey {
            case model, messages, tools, stream, temperature
            case streamOptions = "stream_options"
            case maxTokens = "max_tokens"
        }

        struct StreamOptions: Encodable, Equatable {
            var includeUsage: Bool
            enum CodingKeys: String, CodingKey { case includeUsage = "include_usage" }
        }

        /// One message. `content` is a string on every role but a multimodal user turn, where
        /// it is the parts array OpenAI defines (`text` / `image_url`).
        struct Message: Encodable, Equatable {
            var role: String
            var content: Content
            /// Assistant turns: the calls the model made, `arguments` as the STRING the model
            /// wrote — the OpenAI shape, and the one the server rendered into its template.
            var toolCalls: [ToolCall]?
            /// Tool turns: the id of the call this result answers.
            var toolCallID: String?
            /// Assistant turns: the reasoning the model generated on that turn, verbatim, in the
            /// field the OpenAI-compatible shape reserves for it — the same name both servers
            /// stream it back under. Absent (no key, never `""`) when the turn had none: a
            /// template that reads `message.reasoning_content is string` would render an empty
            /// think block for `""`. The template's replay gate decides what the model sees.
            var reasoningContent: String?

            enum CodingKeys: String, CodingKey {
                case role, content
                case toolCalls = "tool_calls"
                case toolCallID = "tool_call_id"
                case reasoningContent = "reasoning_content"
            }

            init(
                role: String, content: Content, toolCalls: [ToolCall]? = nil,
                toolCallID: String? = nil, reasoningContent: String? = nil
            ) {
                self.role = role
                self.content = content
                self.toolCalls = toolCalls
                self.toolCallID = toolCallID
                self.reasoningContent = reasoningContent
            }
        }

        enum Content: Encodable, Equatable {
            case text(String)
            case parts([Part])

            func encode(to encoder: Encoder) throws {
                var single = encoder.singleValueContainer()
                switch self {
                case .text(let text): try single.encode(text)
                case .parts(let parts): try single.encode(parts)
                }
            }

            /// The text half, whichever shape — for tests and the log.
            var text: String {
                switch self {
                case .text(let text): return text
                case .parts(let parts):
                    return parts.compactMap { if case .text(let t) = $0 { return t } else { return nil } }
                        .joined(separator: "\n\n")
                }
            }
        }

        enum Part: Encodable, Equatable {
            case text(String)
            case imageURL(String)

            func encode(to encoder: Encoder) throws {
                var container = encoder.container(keyedBy: PartKeys.self)
                switch self {
                case .text(let text):
                    try container.encode("text", forKey: .type)
                    try container.encode(text, forKey: .text)
                case .imageURL(let url):
                    try container.encode("image_url", forKey: .type)
                    try container.encode(ImageURL(url: url), forKey: .imageURL)
                }
            }

            private enum PartKeys: String, CodingKey {
                case type, text
                case imageURL = "image_url"
            }

            private struct ImageURL: Encodable { let url: String }
        }

        struct ToolCall: Encodable, Equatable {
            var id: String
            var type: String
            var function: Function

            struct Function: Encodable, Equatable {
                var name: String
                var arguments: String
            }

            init(_ call: ChatToolCall) {
                id = call.id
                type = "function"
                // The model's own bytes, verbatim: they are what the server rendered and cached.
                // An empty value is the one exception, as in `HarmonyToolCallEnvelope`.
                let trimmed = call.argumentsJSON.trimmingCharacters(in: .whitespacesAndNewlines)
                function = Function(name: call.name, arguments: trimmed.isEmpty ? "{}" : call.argumentsJSON)
            }
        }
    }

    // MARK: - Error envelope

    /// The `error` member of a refusal: `{"error":{"message":…,"type":…,"code":…}}` on a non-2xx
    /// response, and the same member inside a `data:` frame when the refusal arrives after the
    /// response has already opened with 200.
    ///
    /// `message` alone is what LM Studio's compat route sends, sometimes as a bare string — the
    /// two forms the type this replaced (`NativeLMStudioClient.LMStudioErrorEnvelope.ErrorDetail`)
    /// read. `type` and `code` are what a server with a typed vocabulary adds (Splash:
    /// `invalid_request_error` / `server_error`, `context_length_exceeded`, `model_not_found`, …);
    /// they are how a refusal is classified once its HTTP status is gone (CLAUDE.md #410).
    struct ErrorDetail: Decodable, Equatable, Sendable {
        var message: String?
        var type: String?
        var code: String?

        enum CodingKeys: String, CodingKey { case message, type, code }

        init(message: String?, type: String? = nil, code: String? = nil) {
            self.message = message
            self.type = type
            self.code = code
        }

        init(from decoder: Decoder) throws {
            if let single = try? decoder.singleValueContainer().decode(String.self) {
                self.init(message: single)
                return
            }
            let c = try decoder.container(keyedBy: CodingKeys.self)
            let message = try c.decodeIfPresent(String.self, forKey: .message)
            let type = (try? c.decodeIfPresent(String.self, forKey: .type)) ?? nil
            // OpenAI's own servers send `code` as a string or as null; a number is read too
            // rather than costing the envelope its message.
            var code = (try? c.decodeIfPresent(String.self, forKey: .code)) ?? nil
            if code == nil, let number = (try? c.decodeIfPresent(Int.self, forKey: .code)) ?? nil {
                code = String(number)
            }
            self.init(message: message, type: type, code: code)
        }
    }

    /// A non-2xx body: `{"error": …}`.
    struct ErrorEnvelope: Decodable {
        var error: ErrorDetail?
    }

    /// The `error.type` value this app acts on by name. The shape defines two: everything the
    /// client got wrong is `invalid_request_error`, and a 5xx is `server_error` — which is read
    /// as "anything else", so it has no constant (`SplashErrorMapper.disposition`).
    enum ErrorType {
        static let invalidRequest = "invalid_request_error"
    }

    /// The `error.code` values this app acts on by name.
    enum ErrorCode {
        static let contextLengthExceeded = "context_length_exceeded"
        static let modelNotFound = "model_not_found"
    }

    // MARK: - Streaming chunk

    /// One `data:` payload of the stream: `{"choices":[{"delta":{…},"finish_reason":…}],"usage":…}`.
    /// A mid-stream failure arrives as `{"error": …}` in the same envelope shape the REST
    /// routes use.
    struct ChatCompletionChunk: Decodable {
        var choices: [Choice]
        var usage: Usage?
        var error: ErrorDetail?
        /// llama-server-style timings some servers put on the finishing chunk (Splash). Read
        /// for one number; see `Timings`.
        var timings: Timings?
        /// Splash's own request metrics, on the usage chunk. Read for one number; see `Metrics`.
        var metrics: Metrics?

        enum CodingKeys: String, CodingKey { case choices, usage, error, timings, metrics }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            choices = try c.decodeIfPresent([Choice].self, forKey: .choices) ?? []
            // Telemetry: a mistyped count must not cost the chunk its delta.
            usage = (try? c.decodeIfPresent(Usage.self, forKey: .usage)) ?? nil
            error = (try? c.decodeIfPresent(ErrorDetail.self, forKey: .error)) ?? nil
            timings = (try? c.decodeIfPresent(Timings.self, forKey: .timings)) ?? nil
            metrics = (try? c.decodeIfPresent(Metrics.self, forKey: .metrics)) ?? nil
        }

        struct Choice: Decodable {
            var delta: Delta?
            var finishReason: String?

            enum CodingKeys: String, CodingKey {
                case delta
                case finishReason = "finish_reason"
            }

            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                delta = try c.decodeIfPresent(Delta.self, forKey: .delta)
                finishReason = (try? c.decodeIfPresent(String.self, forKey: .finishReason)) ?? nil
            }
        }

        struct Delta: Decodable {
            var content: String?
            /// The reasoning field — LM Studio's under its default app setting, and Splash's…
            var reasoningContent: String?
            /// …and the name gpt-oss-class models report it under on LM Studio.
            var reasoning: String?
            var toolCalls: [ToolCallDelta]?

            enum CodingKeys: String, CodingKey {
                case content, reasoning
                case reasoningContent = "reasoning_content"
                case toolCalls = "tool_calls"
            }

            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                content = try c.decodeIfPresent(String.self, forKey: .content)
                reasoningContent = try c.decodeIfPresent(String.self, forKey: .reasoningContent)
                reasoning = try c.decodeIfPresent(String.self, forKey: .reasoning)
                // Lenient: a call piece the server could not spell must not cost the content
                // piece beside it.
                toolCalls = (try? c.decodeIfPresent([ToolCallDelta].self, forKey: .toolCalls)) ?? nil
            }

            /// Whichever reasoning field the chunk carried. Both at once is not a shape any
            /// server sends; `reasoning_content` wins if it ever did.
            var reasoningDelta: String? { reasoningContent ?? reasoning }
        }

        struct ToolCallDelta: Decodable {
            var index: Int?
            var id: String?
            var function: Function?

            struct Function: Decodable {
                var name: String?
                var arguments: String?
            }
        }

        struct Usage: Decodable {
            var promptTokens: Int?
            var completionTokens: Int?
            var reasoningTokens: Int?
            /// `prompt_tokens_details.cached_tokens` — of the prompt, the tokens the server says
            /// it resumed from and did not read again. Decoded for every server; whether it is
            /// a statement about the cache is the CLIENT's to say
            /// (`OpenAIChatStreamPolicy.telemetry(from:)`), because a server that omits the
            /// accounting and a server that reports zero reuse look alike on other wires.
            var cachedPromptTokens: Int?
            /// `prompt_tokens_details.lost_state` / `.reuse_end` — what the server says about its
            /// cache beyond the count (`ServerCacheStatement`). Nil when it sent neither. Decoded
            /// for every server; whether it is a statement the app acts on is the client's to say,
            /// as for the count.
            var cacheStatement: ServerCacheStatement?

            enum CodingKeys: String, CodingKey {
                case promptTokens = "prompt_tokens"
                case completionTokens = "completion_tokens"
                case completionTokensDetails = "completion_tokens_details"
                case promptTokensDetails = "prompt_tokens_details"
            }

            enum DetailKeys: String, CodingKey {
                case reasoningTokens = "reasoning_tokens"
            }

            enum PromptDetailKeys: String, CodingKey {
                case cachedTokens = "cached_tokens"
                case lostState = "lost_state"
                case reuseEnd = "reuse_end"
            }

            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                promptTokens = (try? c.decodeIfPresent(Int.self, forKey: .promptTokens)) ?? nil
                completionTokens = (try? c.decodeIfPresent(Int.self, forKey: .completionTokens)) ?? nil
                if let details = try? c.nestedContainer(keyedBy: DetailKeys.self, forKey: .completionTokensDetails) {
                    reasoningTokens = (try? details.decodeIfPresent(Int.self, forKey: .reasoningTokens)) ?? nil
                } else {
                    reasoningTokens = nil
                }
                if let details = try? c.nestedContainer(keyedBy: PromptDetailKeys.self, forKey: .promptTokensDetails) {
                    cachedPromptTokens = (try? details.decodeIfPresent(Int.self, forKey: .cachedTokens)) ?? nil
                    let lostState = (try? details.decodeIfPresent(Bool.self, forKey: .lostState)) ?? nil
                    let reuseEnd = (try? details.decodeIfPresent(String.self, forKey: .reuseEnd)) ?? nil
                    cacheStatement = (lostState == nil && reuseEnd == nil)
                        ? nil : ServerCacheStatement(lostState: lostState, reuseEnd: reuseEnd)
                } else {
                    cachedPromptTokens = nil
                    cacheStatement = nil
                }
            }
        }

        /// `timings` — read for `predicted_per_second` alone.
        ///
        /// `prompt_ms` and `predicted_ms` are deliberately not decoded. On Splash `prompt_ms` is
        /// the interval from engine start to the first token — "not isolated GPU execution" in
        /// its own source — so it is a time-to-first-token, not a prefill window, and would
        /// poison a floor calibrated on real prefill windows. `predicted_ms` starts AFTER the
        /// first emission, which can hold a whole speculative block, so `tokens / predicted_ms`
        /// overstates the rate; the server's own `predicted_per_second` already subtracts that
        /// block (`metrics.py`, 1.7.4).
        struct Timings: Decodable {
            var predictedPerSecond: Double?

            enum CodingKeys: String, CodingKey { case predictedPerSecond = "predicted_per_second" }

            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                predictedPerSecond = (try? c.decodeIfPresent(Double.self, forKey: .predictedPerSecond)) ?? nil
            }
        }

        /// `metrics` — read for `request_latency.wall_ms` alone, the server's own clock on the
        /// whole request.
        struct Metrics: Decodable {
            var wallMs: Double?

            enum CodingKeys: String, CodingKey { case requestLatency = "request_latency" }
            enum LatencyKeys: String, CodingKey { case wallMs = "wall_ms" }

            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                if let latency = try? c.nestedContainer(keyedBy: LatencyKeys.self, forKey: .requestLatency) {
                    wallMs = (try? latency.decodeIfPresent(Double.self, forKey: .wallMs)) ?? nil
                } else {
                    wallMs = nil
                }
            }
        }
    }
}
