import Foundation

/// What every chat request builder does to a conversation BEFORE it spells the result in its
/// own server's JSON: join the system messages, append the tool block when the prompt does not
/// already carry it, and — on a prompt-taught wire — fold the turns into the alternating
/// user/assistant text the house `<|call|>` protocol reads.
///
/// These rules were copied into each builder as it was written (`NativeLMStudioClient`, then
/// `OllamaClient`, then the OpenAI shape), which is how a rule changed in one of them stops
/// being the rule: `d2391833` re-materialised the tool-call envelope on Ollama only, and LM
/// Studio shipped bare `[Assistant]` turns ahead of every tool result. One owner here; the
/// builders keep only their server's spelling. `WireBuilderGoldenTests` holds all of them to
/// the byte.
nonisolated enum ChatWireProjection {

    // MARK: - System prompt

    /// Every `.system` message, joined. A request carries ONE system message: nothing persists
    /// it server-side between stateless calls, and it anchors the byte-identical prefix the
    /// server's cache keys on.
    static func joinedSystemPrompt(_ messages: [ChatMessage]) -> String {
        messages.filter { $0.role == .system }.compactMap(\.content).joined(separator: "\n\n")
    }

    /// The system prompt a request sends: the joined system text, plus the tool block when the
    /// request declares tools and the text does not already hold it.
    ///
    /// Self-detection anchors on `NativeLMStudioClient.toolBlockMarker`, a sentence only
    /// `buildToolSchemaBody` emits — never on the `## Tool Calling` heading, which a user may
    /// write in their own template. `PromptBuilder` places the block itself through the
    /// `{toolCalling}` chip, so a role step arrives here with the marker present; the one-shot
    /// services (team generation, vision, the judges) build a static prompt and rely on the
    /// append. `mode` picks the block's body: the Harmony format and the catalog when the
    /// prompt teaches the calls, the one-tool rule and the injection boundary alone when the
    /// catalog rides the request's `tools` field.
    static func systemPrompt(
        messages: [ChatMessage], tools: [ToolSchema], mode: ToolCallingMode
    ) -> String {
        systemPrompt(text: joinedSystemPrompt(messages), tools: tools, mode: mode)
    }

    /// The same rule over system text already joined — the entry the Settings wire preview
    /// calls, so the prompt a person reads there is built by the function that builds the one
    /// the server receives (the preview carried its own copy until 2026-11-30, which appended
    /// the block AFTER a trailing `## Final reminder` where this splices it before).
    static func systemPrompt(text: String, tools: [ToolSchema], mode: ToolCallingMode) -> String {
        guard !tools.isEmpty, !text.contains(NativeLMStudioClient.toolBlockMarker) else {
            return text
        }
        return TemplateResolver.appendingToolCallingSection(
            NativeLMStudioClient.buildToolSchemaSection(tools: tools, mode: mode), to: text)
    }

    // MARK: - Which wire a request is

    /// Whether a request rides the NATIVE wire — the tool catalog on `tools`, calls as
    /// `tool_calls` objects, results as `role: tool` — on a server whose one endpoint carries
    /// both protocols.
    ///
    /// Native mode AND either a non-empty catalog or a transcript that already holds native
    /// calls. The second clause is why this is not just "has tools": a context-compaction
    /// summary of a native step may be asked with no catalog, and re-spelling that step's
    /// calls as Harmony text would send the server a prompt that is no longer a continuation
    /// of the one it cached. A tool-less one-shot under a native config has neither, and is a
    /// plain conversation either way.
    ///
    /// `LLMClientRouter.usesOpenAICompatEndpoint` is this predicate plus "the provider is LM
    /// Studio", where the two protocols are two endpoints.
    static func usesNativeWire(
        config: LLMConfig, tools: [ToolSchema], messages: [ChatMessage]
    ) -> Bool {
        guard config.toolCallingMode == .native else { return false }
        if !tools.isEmpty { return true }
        return messages.contains { $0.role == .assistant && !($0.toolCalls ?? []).isEmpty }
    }

    // MARK: - Prompt-taught turns

    /// One turn of a prompt-taught wire. Only two roles exist on it: everything the model
    /// reads between two of its own turns is one user turn.
    struct Turn: Equatable {
        enum Role: String, Equatable {
            case user, assistant
        }
        var role: Role
        var text: String
        /// Images carried by the messages folded into this turn, in order. Always empty on an
        /// assistant turn.
        var images: [ImageContent]
    }

    /// A tool result as the prompt-taught wire labels it. There is no tool role on that wire —
    /// the result rides the user channel — so the label is the only thing telling the model
    /// this text came from a tool and not from a person.
    static func toolResultText(_ content: String?) -> String {
        "[Tool Result]\n\(content ?? "")"
    }

    /// An assistant turn's text with its calls re-materialised as the Harmony text the model
    /// originally wrote. The streaming path truncates the envelope out of the persisted content
    /// and files the calls under `ChatMessage.toolCalls`, so a stateless full-history resend
    /// without this would show the model empty assistant turns followed by orphan
    /// `[Tool Result]` blocks. `HarmonyToolCallEnvelope` owns those bytes.
    static func assistantText(_ message: ChatMessage) -> String {
        (message.content ?? "") + HarmonyToolCallEnvelope.appendedWireText(for: message)
    }

    /// The non-system messages as prompt-taught turns: consecutive user-side messages — user
    /// text and labelled tool results alike — merge into ONE user turn joined by a blank line
    /// (chat templates behave best with alternating roles), and each assistant message is its
    /// own turn. Images of the merged messages collect on the merged turn, in order.
    ///
    /// A message contributes its part even when its content is empty: an empty user message
    /// still separates its neighbours by the join, exactly as the builders this was lifted
    /// from spelled it.
    static func promptTaughtTurns(_ messages: [ChatMessage]) -> [Turn] {
        var out: [Turn] = []
        var pendingParts: [String] = []
        var pendingImages: [ImageContent] = []
        var hasPending = false
        func flushUser() {
            guard hasPending else { return }
            out.append(Turn(role: .user, text: pendingParts.joined(separator: "\n\n"), images: pendingImages))
            pendingParts = []
            pendingImages = []
            hasPending = false
        }

        for message in messages {
            switch message.role {
            case .system:
                // Joined into the one system prompt by `systemPrompt(messages:tools:mode:)`.
                continue
            case .user:
                pendingParts.append(message.content ?? "")
                pendingImages.append(contentsOf: message.imageContent ?? [])
                hasPending = true
            case .tool:
                pendingParts.append(toolResultText(message.content))
                pendingImages.append(contentsOf: message.imageContent ?? [])
                hasPending = true
            case .assistant:
                flushUser()
                out.append(Turn(role: .assistant, text: assistantText(message), images: []))
            }
        }
        flushUser()
        return out
    }
}
