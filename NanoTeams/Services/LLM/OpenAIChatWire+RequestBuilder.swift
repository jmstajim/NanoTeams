import Foundation

// MARK: - Request Building

nonisolated extension OpenAIChatWire {

    /// Builds one stateless `/v1/chat/completions` request: the full conversation every call in
    /// the OpenAI message shape. `mode` is the WIRE the request rides, decided by the caller —
    /// always native for LM Studio's compat endpoint (the router sends it nothing else), and
    /// `ChatWireProjection.usesNativeWire` for a server whose one endpoint carries both.
    ///
    /// **Native** — the tool catalog on `tools`. Mirrors `NativeLMStudioClient.buildRequest`
    /// where the two agree — every system message joins into one, the tool block auto-appends
    /// when the prompt lacks it (here the NATIVE block: the one-tool rule and the injection
    /// boundary, never the catalog), images ride the request — and departs where the
    /// endpoint's own shape does:
    ///
    /// - Assistant turns carry `tool_calls` as OpenAI objects (`arguments` a string), never
    ///   Harmony text. The streaming path files the calls under `ChatMessage.toolCalls` and
    ///   truncates nothing here — a native turn has no envelope in its content.
    /// - Every tool result is its own `role: tool` message with the `tool_call_id` of the call
    ///   it answers, paired by `NativeToolTurnPairing` when the message carries no id.
    /// - `content` is `""` rather than absent on an assistant turn that only made calls —
    ///   measured as what the server accepts (2026-09-13).
    /// - An assistant turn's `reasoning` rides `reasoning_content`, verbatim (2026-09-14). The
    ///   turn goes back as the model generated it — think block, calls, content — so a server
    ///   whose cache cannot be trimmed finds the request a byte-identical continuation of what
    ///   it already holds; the template's gate decides what of it the model sees again. See
    ///   `ChatMessage.reasoning` for the measurement and `docs/architecture/prefix-cache.md`.
    /// - Images: a user turn with images becomes the parts array; a TOOL turn with images
    ///   (a screenshot result) keeps its text and is followed by a user turn holding only the
    ///   image parts, because the OpenAI tool role takes a string. Position is preserved,
    ///   which is what the single-use image strip depends on.
    ///
    /// **Prompt-taught** — no `tools`, no `tool_calls`, no `tool_call_id`, no
    /// `reasoning_content`: the house `<|call|>` protocol in plain text, as the two other
    /// builders send it. The turns are `ChatWireProjection.promptTaughtTurns` — tool results
    /// labelled on the user channel, user-side runs merged, calls re-materialised as Harmony
    /// text — so a step taught the protocol on one server reads the same conversation on
    /// another.
    static func buildRequest(
        config: LLMConfig,
        messages: [ChatMessage],
        tools: [ToolSchema],
        mode: ToolCallingMode
    ) -> ChatCompletionRequest {
        let systemPrompt = ChatWireProjection.systemPrompt(messages: messages, tools: tools, mode: mode)

        var out: [ChatCompletionRequest.Message] = []
        if !systemPrompt.isEmpty {
            out.append(.init(role: "system", content: .text(systemPrompt)))
        }

        switch mode {
        case .native:
            out += nativeTurns(messages)
        case .promptTaught:
            out += ChatWireProjection.promptTaughtTurns(messages).map { turn in
                .init(role: turn.role.rawValue, content: content(text: turn.text, images: turn.images))
            }
        }

        return ChatCompletionRequest(
            model: config.modelName,
            messages: out,
            tools: (mode == .native && !tools.isEmpty) ? tools.map(NativeToolDeclaration.init) : nil,
            stream: true,
            streamOptions: .init(includeUsage: true),
            temperature: config.temperature,
            maxTokens: config.maxOutputTokens
        )
    }

    private static func nativeTurns(_ messages: [ChatMessage]) -> [ChatCompletionRequest.Message] {
        var accumulator = OpenAITurnAccumulator(pairs: NativeToolTurnPairing.pairs(in: messages))
        for (index, message) in messages.enumerated() {
            accumulator.append(message, at: index)
        }
        accumulator.flushUser()
        return accumulator.out
    }

    private struct OpenAITurnAccumulator {
        let pairs: [Int: NativeToolTurnPairing.Pair]
        var out: [ChatCompletionRequest.Message] = []
        private var pendingUserParts: [String] = []

        mutating func flushUser() {
            guard !pendingUserParts.isEmpty else { return }
            out.append(.init(role: "user", content: .text(pendingUserParts.joined(separator: "\n\n"))))
            pendingUserParts = []
        }

        mutating func append(_ message: ChatMessage, at index: Int) {
            let images = message.imageContent ?? []
            switch message.role {
            case .system:
                return
            case .user:
                appendUser(message, images: images)
            case .tool:
                appendTool(message, at: index, images: images)
            case .assistant:
                flushUser()
                let calls = (message.toolCalls ?? []).map(ChatCompletionRequest.ToolCall.init)
                out.append(.init(
                    role: "assistant",
                    content: .text(message.content ?? ""),
                    toolCalls: calls.isEmpty ? nil : calls,
                    reasoningContent: message.reasoning))
            }
        }

        private mutating func appendUser(_ message: ChatMessage, images: [ImageContent]) {
            guard !images.isEmpty else {
                pendingUserParts.append(message.content ?? "")
                return
            }
            flushUser()
            out.append(.init(role: "user", content: OpenAIChatWire.content(text: message.content ?? "", images: images)))
        }

        private mutating func appendTool(
            _ message: ChatMessage, at index: Int, images: [ImageContent]
        ) {
            flushUser()
            out.append(.init(
                role: "tool",
                content: .text(message.content ?? ""),
                toolCallID: pairs[index]?.id ?? message.toolCallID ?? "unpaired_tool_\(index)"))
            if !images.isEmpty {
                out.append(.init(
                    role: "user",
                    content: .parts(images.map { .imageURL(OpenAIChatWire.dataURL(for: $0)) })))
            }
        }
    }

    private static func content(
        text: String, images: [ImageContent]
    ) -> ChatCompletionRequest.Content {
        guard !images.isEmpty else { return .text(text) }
        var parts: [ChatCompletionRequest.Part] = []
        if !text.isEmpty { parts.append(.text(text)) }
        parts += images.map { .imageURL(dataURL(for: $0)) }
        return .parts(parts)
    }

    private static func dataURL(for image: ImageContent) -> String {
        "data:\(image.mimeType);base64,\(image.base64Data)"
    }
}
