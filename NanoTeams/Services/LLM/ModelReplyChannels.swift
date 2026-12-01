import Foundation

/// Which channel of a one-shot LLM reply carries the answer.
///
/// A model returns text on TWO channels and the app sees them as two separate delta
/// streams. `contentDelta` is the visible reply; `thinkingDelta` is the reasoning
/// channel — and a reasoning model routinely puts its ENTIRE answer there and leaves
/// `content` empty. Nothing merges them on the way in and nothing can: `SSEEventParser`
/// maps LM Studio's `reasoning.delta` to `.thinkingDelta`, and both parsers'
/// `ThinkTagSplitter` actively pulls inline `<think>…</think>` OUT of content. So a
/// caller that accumulates only `contentDelta` does not see a degraded answer — it sees
/// no answer at all, and reports that as the model's fault.
///
/// The rule is three lines, which is exactly why it had five spellings and four
/// omissions before this type existed:
///
/// | site | before |
/// |---|---|
/// | `+TeammateConsultation` | correct, `clean(trim(x))` then select |
/// | `BashJudgeService` / `ComputerUseJudgeService` | correct, `whitespaceTrimmed(clean(x))` then select |
/// | `SupervisorAutoAnswerService` | correct since wave 20, `cleanHarmonyTokens` then select |
/// | `WorkFolderContextService` | reasoning dropped |
/// | `VisionAnalysisService` | reasoning dropped |
/// | `TeamGenerationService` | reasoning dropped |
/// | `DelegatedSupervisorAnswerService` | reasoning dropped |
/// | `MeetingStreamingService` → `TeamMeetingService.completeTurn` | reasoning COLLECTED by the streamer, then ignored at the commit — the seam is called in `completeTurn`, not in the streamer |
/// | `PromptImprovementService` | reasoning dropped (the whole rewrite, on a reasoning model) — through the seam since 2026-09-07 |
/// | `BashExplainService` | correct, but as a hand-rolled ternary the census could not see — through the seam since 2026-09-07 |
///
/// The meeting row is the one that argues for a named seam rather than another copy of
/// the idiom: that site had the value in hand and still answered with `""`, because
/// nothing said out loud what the pair is FOR. Eleven consumers in ten rows (the two
/// judges share one); `grep -rn ModelReplyChannels NanoTeams` returns exactly their
/// call sites plus this declaration — a call site with no row here is a finding
/// (playbook R2.3.6), and `Ratchet/ReasoningChannelSeamPinTests` holds the other
/// direction: a one-shot that reads `thinkingDelta` and never reaches this seam.
nonisolated enum ModelReplyChannels {

    /// The usable answer from a one-shot reply: prepared `content` when it carries
    /// anything, otherwise prepared `reasoning` — unless the reply was CUT (`ending`) —
    /// otherwise `""`.
    ///
    /// - Parameter prepare: applied to each channel BEFORE the emptiness test, so a
    ///   channel holding nothing but model tokens or whitespace counts as empty and
    ///   correctly yields to the other one. Callers differ here on purpose — the judges
    ///   must trim with the same predicate their parser rejects on, the Supervisor
    ///   answer needs `cleanHarmonyTokens`' glued-keyword handling — and there is
    ///   deliberately **no default**: every spelling is silently wrong for somebody
    ///   else's call site, so the compiler asks.
    ///
    /// Content wins when both channels speak. The reasoning channel is a fallback, not
    /// a second source: a model that thinks out loud and then answers must not have its
    /// deliberation delivered as the decision.
    ///
    /// **And only a FINISHED deliberation is a fallback.** A reply the server or the loop
    /// detector cut (`ModelReplyEnding.wasCut`) with nothing in `content` is a model that never got to its
    /// answer, and its reasoning is the thinking it was still doing — not a decision. Adopted,
    /// it was delivered whole: measured on Splash 2026-11-30 (run pt1), a Supervisor
    /// auto-answer looped inside its reasoning for 445.7 s and 130,695 tokens, stopped at
    /// `finish_reason: length` with empty content, and the 506 KB of reasoning became the
    /// Supervisor's answer — the role's next request overflowed the window and the step
    /// failed. A cut reply with CONTENT still answers with it: the visible channel is the
    /// answer even when it is short of its end.
    ///
    /// **Not to be swept together with the role tool loop.** `performStreamingCall` refuses
    /// to read reasoning at all, because there a `<|call|>` envelope is a rehearsal and
    /// dispatching it acts on a thought; the turn resolves nothing and the next iteration
    /// nudges. The callers here have no next iteration: they are ONE-SHOT exchanges whose
    /// whole reply is the answer (a `create_team` config, a Supervisor's decision), so the
    /// envelope is the transport for that answer, not an action on the work folder.
    /// Applying the tool-loop rule here would not stop an action — it would discard the
    /// answer and surface the raw envelope as the reply, which is the regression each
    /// caller's own comment records.
    ///
    /// - Parameter ending: how the reply ended, read off the same events. Deliberately no
    ///   default, like `prepare`: "assume it finished" is the very assumption that delivered a
    ///   cut deliberation as an answer.
    static func answer(
        content: String,
        reasoning: String,
        ending: ModelReplyEnding,
        prepare: (String) -> String
    ) -> String {
        let preparedContent = prepare(content)
        if !preparedContent.isEmpty { return preparedContent }
        return prepare(fallback(reasoning: reasoning, ending: ending))
    }

    /// The reasoning channel as a FALLBACK source: all of it when the reply finished, nothing
    /// when it was cut (`ModelReplyEnding.wasCut`).
    ///
    /// The one spelling of the rule for every reader that may fall back to reasoning — `answer`
    /// above and the judges' asymmetric `JudgeReplyChannelPolicy`, which reads reasoning for a
    /// DENY. A cut deliberation is not a verdict in either direction.
    static func fallback(reasoning: String, ending: ModelReplyEnding) -> String {
        ending.wasCut ? "" : reasoning
    }
}

/// How a one-shot reply ended — read off the same `StreamEvent`s its two channels are
/// accumulated from (`note(_:)`), and consulted by `ModelReplyChannels`.
///
/// A reply is CUT when something other than the model stopped it:
///
/// - the SERVER said so — `StreamEvent.serverDoneReason == "length"` (Ollama's `done_reason`,
///   every `/v1/chat/completions` route's `finish_reason`). No one-shot sets an output ceiling of
///   its own (`LLMConfig.maxOutputTokens` is the benchmark's alone), so "length" here is the
///   server's own limit — its configured maximum or the end of the window. LM Studio's native
///   `/api/v1/chat` states no stop reason, and nothing here guesses one for it;
/// - the app's repetition detector stopped reading — the same `LoopScanner.scanStreaming` the
///   step stream runs over its reasoning (`performStreamingCall`), on the same cadence
///   (`LLMConstants.streamLoopScanCadenceChars`). Until 2026-11-30 no one-shot was scanned: a
///   Supervisor auto-answer on Splash (run pt1) cycled through the same eight "Final Answer: …
///   Wait, I'll check if …" blocks for 445.7 s and 130,695 tokens, and only the window ended it.
///
/// Only the reasoning channel is scanned — the step stream's top-level scope (`.thinkingOnly`),
/// whose reason holds here too: a one-shot's visible reply can be a table or a JSON team
/// config, which repeats by design.
nonisolated struct ModelReplyEnding {
    /// The server's stated stop reason, verbatim, when it stated one.
    private(set) var doneReason: String?
    /// The loop the detector found in the reasoning, which ended the read.
    private(set) var loop: LoopSignal?

    /// The reasoning's tail — enough for `LoopScanner.scanStreaming`, which reads no more than
    /// `LoopScanner.streamingWindowChars` of it — kept here so a caller's own buffers stay its
    /// own. Trimmed back to the window once it reaches twice that, so keeping it is amortized
    /// O(delta).
    private var reasoningTail = ""
    /// `reasoningTail`'s length as a running sum of delta counts (CLAUDE.md #106): a `.count`
    /// of the buffer per event is the quadratic term the gate below exists to avoid.
    private var reasoningTailCount = 0
    private var loopScanGate = StreamProbeGate(
        cadence: .everyChars(LLMConstants.streamLoopScanCadenceChars))

    init() {}

    /// Reads what one event says about the reply's end.
    ///
    /// - Returns: `false` once the reasoning has started repeating itself — the caller stops
    ///   reading, which ends the request (`AsyncThrowingStream`'s termination cancels it).
    mutating func note(_ event: StreamEvent) -> Bool {
        if let reason = event.serverDoneReason { doneReason = reason }
        guard loop == nil else { return false }
        let delta = event.thinkingDelta
        guard !delta.isEmpty else { return true }

        let count = delta.count
        reasoningTail += delta
        reasoningTailCount += count
        loopScanGate.noteDelta(count: count)
        let window = LoopScanner.streamingWindowChars
        if reasoningTailCount >= window * 2 {
            // `suffix` walks from `endIndex`: O(window), once per `window` characters.
            reasoningTail = String(reasoningTail.suffix(window))
            reasoningTailCount = window
        }

        guard loopScanGate.probeIsDue() else { return true }
        loop = LoopScanner.scanStreaming(thinking: reasoningTail, content: "", scope: .thinkingOnly)
        return loop == nil
    }

    /// Whether something other than the model stopped the reply.
    var wasCut: Bool {
        doneReason == StreamEvent.lengthDoneReason || loop != nil
    }
}
