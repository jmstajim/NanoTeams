import Foundation

/// Pure resolution of "what conversation should a RE-ENTERING step continue from".
///
/// A step suspends whenever it needs the Supervisor (an `ask_supervisor` question, the
/// Autovisor's `wait_for_events` idle park, a pause) and re-enters once answered. The
/// in-memory conversation array dies with the step's `Task`, so re-entry has to recover
/// it from disk.
///
/// Recovering it by re-synthesizing through `PromptBuilder` — what the code did before —
/// is wrong twice over. `PromptBuilder` reads `step.messages` and never
/// `step.llmConversation` or `step.toolCalls`, and in a Harmony tool loop almost every
/// assistant turn is envelope-only, so no `StepMessage` is written for it and tool
/// results are not written there at all: the model wakes with no memory of the work it
/// already did. And the synthesized prompt diverges from the one already processed
/// within the first message or two, so the server's prompt-prefix cache misses and the
/// whole context is re-evaluated (measured on this project's models: ~7 s instead of
/// ~350 ms at 13k tokens).
///
/// `nonisolated` because the app target defaults types to `@MainActor`; this is pure
/// value-in / value-out (house pattern: `PlanningPhasePolicy`, `LoopRecoveryPolicy`,
/// `TeamResolution`).
nonisolated enum ConversationReplay {

    /// Where a replayed conversation came from. Reported so callers can tell a faithful
    /// replay from a degraded one without re-deriving the condition.
    enum Source: Equatable {
        /// Byte-faithful: exactly the `[ChatMessage]` array last sent. Prefix cache hits.
        case wireTranscript
        /// Best-effort rebuild from the display record, for steps persisted before
        /// `wireTranscript` existed. Semantically complete — `llmConversation` does carry
        /// every tool call and result — but not byte-identical to what was sent, so the
        /// prefix cache will miss once. Self-heals: the next suspend writes a real
        /// transcript.
        case legacyConversation
    }

    /// The conversation to continue from, or `nil` when the step has no history and the
    /// caller should build a fresh prompt.
    ///
    /// A display record holding nothing a MODEL produced — no assistant turn, no tool result —
    /// is no history either: it is what the app wrote before any request was answered (the
    /// seeded prompt, the role-override pre-flight's note), and a fresh build renders the same
    /// prompt anew, under a mode resolved for the model the server serves now. Replayed, such a
    /// record became the whole conversation of a step that failed before its first answer — the
    /// served-model check right after a pre-flight fallback left the note ALONE on the record,
    /// and it was sent with no role prompt and no brief, under `.promptTaught` for the life of
    /// the step (2026-11-30).
    static func resume(from step: StepExecution) -> (messages: [ChatMessage], source: Source)? {
        if !step.wireTranscript.isEmpty {
            return (step.wireTranscript, .wireTranscript)
        }
        let rebuilt = rebuildFromDisplayRecord(step.llmConversation)
        guard rebuilt.contains(where: { $0.role == .assistant || $0.role == .tool }) else { return nil }
        return (rebuilt, .legacyConversation)
    }

    /// Maps the display record onto wire messages for the legacy path.
    ///
    /// Display-only entries are dropped — they were never sent, so replaying them would
    /// both mislead the model and guarantee a prefix miss:
    /// - every turn the app wrote for the person alone (`LLMMessage.isForThePersonOnly` — its
    ///   context's answer, plus the pre-flight's notes an earlier build wrote untagged):
    ///   the `.serverError` retry notices (`TaskMutationService.appendOrReplaceRetryNotice`),
    ///   the `.compaction` record (its wire counterpart is the seed turn `CompactionPolicy`
    ///   already wrote INTO the transcript, so replaying the record would state the epoch
    ///   twice), the `update_scratchpad` acknowledgement, and the app's notices to the person —
    ///   the role-override pre-flight's notes, which name an address a model must never read;
    /// - the delegation Q/A pairs recorded purely for activity-feed visibility.
    /// `.tool` entries keep their `[CALL] … Arguments: … [RESULT] …` composite verbatim.
    /// It is self-describing, so a model reading it recovers which call produced which
    /// result — which matters because `providerID` is nil in essentially all production
    /// traffic (a record this rebuild reads predates the native routes, and the Harmony parser hard-codes nil), so
    /// there is no `tool_call_id` to pair on and never was.
    static func rebuildFromDisplayRecord(_ conversation: [LLMMessage]) -> [ChatMessage] {
        var out: [ChatMessage] = []
        var index = conversation.startIndex
        while index < conversation.endIndex {
            let message = conversation[index]
            index = conversation.index(after: index)
            if message.isForThePersonOnly { continue }
            switch message.sourceContext {
            case .delegatedQuestion, .delegationEscalation:
                continue
            default:
                break
            }
            guard let role = MessageRole(rawValue: message.role.rawValue) else { continue }

            // An assistant turn that carried only a tool-call envelope persists with empty
            // content: the streaming path truncates at the Harmony marker and files the calls
            // under `ChatMessage.toolCalls`, which `LLMMessage` has no field for.
            //
            // This used to DROP the turn, to keep the replay from showing a run of blank
            // assistant turns — and the following `.tool` composite does still name the call.
            // But the composite names it in the `[CALL] name` / `Arguments: {…}` shape, which
            // is not the shape the model must EMIT, and after the drop the wire carries tool
            // results for calls the model has no record of making. That is the history loss
            // this type's own doc comment says it exists to prevent, one level down: measured
            // on a production wire (`ornith-1.0-35b`, CastleSurvivors 2026-09-08) as 21
            // `[Tool Result]` blocks with ZERO `[Assistant]` turns, in a step whose nudges
            // told the model to compare against an attempt that was not there.
            //
            // So re-materialize instead: the consecutive `.tool` composites that follow ARE
            // the calls, and `HarmonyToolCallEnvelope` renders them back to the byte-identical
            // envelope the live path writes.
            if role == .assistant, message.content.isEmpty {
                let calls = Self.leadingToolCalls(of: conversation, from: index)
                if calls.isEmpty { continue }
                out.append(ChatMessage(role: .assistant, content: nil, toolCalls: calls))
                continue
            }
            out.append(ChatMessage(role: role, content: message.content))
        }
        return out
    }

    /// The calls named by the run of `.tool` composites starting at `index` — the batch the
    /// assistant turn just before them made.
    ///
    /// Reads, never consumes: the composites are emitted as `.tool` turns by the loop above,
    /// exactly as before, because the model needs both the call and its result.
    private static func leadingToolCalls(
        of conversation: [LLMMessage], from index: Int
    ) -> [ChatToolCall] {
        var calls: [ChatToolCall] = []
        var i = index
        while i < conversation.endIndex, conversation[i].role.rawValue == "tool" {
            if let parsed = TaskMutationService.parseToolResultComposite(conversation[i].content) {
                calls.append(
                    ChatToolCall(
                        // The legacy record carries no id to restore. This rebuild resolves to
                        // `.promptTaught` by `replayToolCallingMode` (a transcript-less step is
                        // pre-native), so no native renderer ever reads the id; it is minted
                        // ONCE here, at re-entry, not per request.
                        id: UUID().uuidString,
                        name: parsed.toolName,
                        argumentsJSON: parsed.argumentsJSON))
            }
            i += 1
        }
        return calls
    }
}
