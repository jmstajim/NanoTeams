import Foundation

/// The one extra LLM call a compaction epoch spends: asks the model to summarise its own
/// conversation, and streams the answer into the step's live bubble as it is written.
///
/// **Why not `performStreamingCall`,** the tool loop's own send:
/// - it resolves the reply's Harmony envelope into `resolvedToolCalls` and the caller then
///   DISPATCHES them — a summary that mentions a tool would run it;
/// - it feeds `LoopScanner`, which can break the stream mid-summary as a repetition;
/// - on cancellation it COMMITS the partial text as a turn, and this reply must never
///   become a turn: the wire it summarises is about to be replaced by it;
/// - it registers the call against the step's own prefix chain, while this one is a
///   one-shot interleave that deliberately owns nothing.
///
/// So this is the shape `SupervisorAutoAnswerService` uses — `client.streamChat` with an
/// empty tool array, both channels collected, `CancellationClassifier` separating a Pause
/// from a failure — plus the streaming delegate call that makes the write VISIBLE.
///
/// Visible as a DISCLOSURE, never as prose: the caller has exactly one buffer to write into,
/// the one the "Compacting…" row opens, so this service hands it a single joined delta rather
/// than two channels. The bubble is discarded when the epoch ends, because the durable record
/// is the collapsed feed row and the seed on the wire, not a turn the model never took.
///
/// `nonisolated` because the app target defaults types to `@MainActor` and the delegate
/// calls are individually awaited on it.
nonisolated enum ContextCompactionSummaryService {

    /// What the epoch got back.
    struct Outcome {
        /// The summary prose, or `nil` when the model produced nothing usable.
        let summary: String?
        /// True when the call was CANCELLED rather than failed — the caller must then leave
        /// the wire alone and post no banner, exactly as a Pause requires.
        let wasCancelled: Bool
    }

    /// Output-budget headroom reserve below which a throwaway one-shot summary call strips
    /// replayed `reasoning` (`reasoning_content`) from its input copy so a thinking model has room
    /// to emit the summary instead of starving inside `[reasoning]` until `finish_reason: length`.
    /// Never applied to the live conversation loop (R2.3.1 / R5.4.2).
    static let minimumHeadroomTokens = 32_768

    /// Returns a copy of `wire` with every message's `reasoning` cleared (`nil`), or `nil` when
    /// no message carried reasoning (avoiding a byte-identical retry).
    static func strippingReasoning(from wire: [ChatMessage]) -> [ChatMessage]? {
        var strippedAny = false
        let cleaned = wire.map { message -> ChatMessage in
            guard message.reasoning != nil else { return message }
            strippedAny = true
            var copy = message
            copy.reasoning = nil
            return copy
        }
        return strippedAny ? cleaned : nil
    }

    /// Streams one summary request (with at most one reasoning-stripped retry if starved).
    ///
    /// - Parameters:
    ///   - wire: the conversation to summarise. Sent as-is with the rubric appended; never
    ///     mutated, and the reply is never appended to it.
    ///   - onDelta: called on the main actor with the epoch's DISCLOSURE delta — reasoning
    ///     and summary joined in arrival order — so the caller can drive the live bubble with
    ///     one append. Joined HERE because the channel flip is only detectable against the
    ///     accumulators, which live here; a caller doing it would need state of its own. Not
    ///     called for an event carrying neither channel. The caller owns the epoch gate — this
    ///     service does not know whether its epoch is still the current one.
    ///   - tools: the STEP's own schemas, not `[]`. The wire being summarised is the step's
    ///     conversation, and under `.native` it carries `tool_calls` turns that only make
    ///     sense against the schemas they were made with — an OpenAI-shaped provider refuses
    ///     an assistant `tool_calls` turn whose tools it was never told about, and the router
    ///     picks the client by them (`LLMClientRouter`). Under `.promptTaught` a step wire
    ///     already holds the catalog in its system prompt, so the builders append nothing and
    ///     the request is byte-identical to what it was with `[]`.
    ///   - remainingHeadroomTokens: server-measured headroom (`window - promptTokens`) before
    ///     sending, when known. Below `minimumHeadroomTokens`, the throwaway input copy drops
    ///     replayed `reasoning` up front so the summary call does not burn the remaining window
    ///     thinking.
    static func summarize(
        wire: [ChatMessage],
        client: any LLMClient,
        config: LLMConfig,
        tools: [ToolSchema],
        logger: NetworkLogger?,
        stepID: String?,
        roleName: String?,
        remainingHeadroomTokens: Int? = nil,
        onDelta: @MainActor @Sendable (_ disclosureDelta: String) async -> Void
    ) async -> Outcome {
        let effectiveConfig: LLMConfig
        do {
            effectiveConfig = try await client.resolvingServedModel(for: config)
        } catch {
            if CancellationClassifier.isCancellation(error) {
                return Outcome(summary: nil, wasCancelled: true)
            }
            return Outcome(summary: nil, wasCancelled: false)
        }

        let strippedWire = strippingReasoning(from: wire)
        let lowHeadroom = remainingHeadroomTokens.map { $0 < minimumHeadroomTokens } ?? false
        let preStripped = lowHeadroom && strippedWire != nil
        let initialWire = preStripped ? (strippedWire ?? wire) : wire
        let first = await runSingleAttempt(
            wire: initialWire,
            client: client,
            effectiveConfig: effectiveConfig,
            tools: tools,
            logger: logger,
            stepID: stepID,
            roleName: roleName,
            onDelta: onDelta)
        if first.wasCancelled || first.hadContentLoop {
            return Outcome(summary: nil, wasCancelled: first.wasCancelled)
        }
        guard shouldRetryWithoutReasoning(first: first, preStripped: preStripped),
              let retryWire = strippedWire else {
            return Outcome(summary: first.summary, wasCancelled: false)
        }
        return await retryAttemptWithoutReasoning(
            first: first,
            retryWire: retryWire,
            client: client,
            effectiveConfig: effectiveConfig,
            tools: tools,
            logger: logger,
            stepID: stepID,
            roleName: roleName,
            onDelta: onDelta)
    }

    private static func shouldRetryWithoutReasoning(first: AttemptResult, preStripped: Bool) -> Bool {
        (first.wasCut || first.threwOverflow) && !preStripped
    }

    private static func retryAttemptWithoutReasoning(
        first: AttemptResult,
        retryWire: [ChatMessage],
        client: any LLMClient,
        effectiveConfig: LLMConfig,
        tools: [ToolSchema],
        logger: NetworkLogger?,
        stepID: String?,
        roleName: String?,
        onDelta: @MainActor @Sendable (_ disclosureDelta: String) async -> Void
    ) async -> Outcome {
        if first.emittedDisclosure { await onDelta("\n\n") }
        let retry = await runSingleAttempt(
            wire: retryWire,
            client: client,
            effectiveConfig: effectiveConfig,
            tools: tools,
            logger: logger,
            stepID: stepID,
            roleName: roleName,
            onDelta: onDelta)
        if retry.wasCancelled || retry.hadContentLoop {
            return Outcome(summary: nil, wasCancelled: retry.wasCancelled)
        }
        return Outcome(summary: retry.summary ?? first.summary, wasCancelled: false)
    }

    private static func absorbStreamEvent(
        _ event: StreamEvent,
        collected: inout String,
        reasoning: inout String,
        nativeCalls: inout ToolCallAccumulator
    ) -> String {
        var disclosure = event.thinkingDelta
        if !event.contentDelta.isEmpty {
            if collected.isEmpty && !(reasoning.isEmpty && event.thinkingDelta.isEmpty) {
                disclosure += "\n\n"
            }
            disclosure += event.contentDelta
            collected += event.contentDelta
        }
        if !event.thinkingDelta.isEmpty { reasoning += event.thinkingDelta }
        if !event.toolCallDeltas.isEmpty { nativeCalls.absorb(event.toolCallDeltas) }
        return disclosure
    }

    private static func failedAttemptResult(for error: Error, emittedDisclosure: Bool) -> AttemptResult {
        if CancellationClassifier.isCancellation(error) {
            return AttemptResult(
                summary: nil, wasCancelled: true, wasCut: false,
                hadContentLoop: false, threwOverflow: false, emittedDisclosure: emittedDisclosure)
        }
        return AttemptResult(
            summary: nil, wasCancelled: false, wasCut: false, hadContentLoop: false,
            threwOverflow: ContextOverflowClassifier.isContextOverflow(error),
            emittedDisclosure: emittedDisclosure)
    }

    private struct AttemptResult {
        let summary: String?
        let wasCancelled: Bool
        let wasCut: Bool
        let hadContentLoop: Bool
        let threwOverflow: Bool
        let emittedDisclosure: Bool
    }

    private static func runSingleAttempt(
        wire: [ChatMessage],
        client: any LLMClient,
        effectiveConfig: LLMConfig,
        tools: [ToolSchema],
        logger: NetworkLogger?,
        stepID: String?,
        roleName: String?,
        onDelta: @MainActor @Sendable (_ disclosureDelta: String) async -> Void
    ) async -> AttemptResult {
        let messages =
            wire + [ChatMessage(role: .user, content: CompactionPolicy.summaryRequestTurn())]

        var collected = ""
        var reasoning = ""
        var ending = ModelReplyEnding()
        var contentLoop = OneShotContentLoopGuard()
        var emittedDisclosure = false
        // A native-mode provider answers a call as structured deltas rather than text; the
        // resolver reads them first, and `summaryText` digs the prose out of the arguments.
        var nativeCalls = ToolCallAccumulator()
        // prefix-cache-owner: registered by the caller —
        // `LLMExecutionService+ContextCompaction` notes `.oneShot("context compaction")`.
        // An interleave rather than an owner: the step's own chain must survive the
        // epoch, and this request's prefix is thrown away with the wire it carries.
        do {
            for try await event in client.streamChat(
                config: effectiveConfig, messages: messages, tools: tools,
                logger: logger, stepID: stepID, roleName: roleName)
            {
                guard ending.note(event), contentLoop.note(event.contentDelta) else { break }
                let disclosure = absorbStreamEvent(
                    event,
                    collected: &collected,
                    reasoning: &reasoning,
                    nativeCalls: &nativeCalls)
                if !disclosure.isEmpty {
                    emittedDisclosure = true
                    await onDelta(disclosure)
                }
            }
        } catch {
            return failedAttemptResult(for: error, emittedDisclosure: emittedDisclosure)
        }

        guard !contentLoop.hasLoop else {
            return AttemptResult(
                summary: nil, wasCancelled: false, wasCut: ending.wasCut,
                hadContentLoop: true, threwOverflow: false, emittedDisclosure: emittedDisclosure)
        }

        // Cleaned for the reason every one-shot reply is: this string is written into a
        // `.user` turn that is resent on every remaining request of the step, and a stray
        // `<|channel|>` token there is read by the next request as a malformed envelope.
        let reply = ModelReplyChannels.answer(
            content: collected,
            reasoning: reasoning,
            ending: ending,
            prepare: { ConversationRepairService.cleanHarmonyTokens(ModelTokenCleaner.clean($0)) })

        // A model told "write prose, do not call a tool" still sometimes calls one — its
        // system prompt carries the whole catalog. The resolver recovers the prose the model
        // wrote before the envelope; `summaryText` then digs into the call's arguments when
        // it wrote nothing else, rather than discarding a summary that exists.
        let resolution = FinishedReplyToolCallResolver.resolve(
            content: reply, nativeCalls: nativeCalls.finalize(), advertised: tools)
        return AttemptResult(
            summary: CompactionPolicy.summaryText(from: resolution),
            wasCancelled: false,
            wasCut: ending.wasCut,
            hadContentLoop: false,
            threwOverflow: false,
            emittedDisclosure: emittedDisclosure)
    }
}

/// Bounded-window, cadence-gated `LoopScanner` guard for the visible `contentDelta`
/// channel of one-shot LLM calls (`ContextCompactionSummaryService`,
/// `SupervisorAutoAnswerService`, `JudgeCall`). Complements `ModelReplyEnding`, which
/// scans `thinkingDelta` only, so runaway repetition loops in visible content abort
/// cleanly without setting `maxOutputTokens` (R2.4.1 / R2.5.8 / REC.2).
nonisolated struct OneShotContentLoopGuard {
    private var chunks: [String] = []
    private var chunkStart = 0
    private var bufferedBytes = 0
    private var scanGate = StreamProbeGate(
        cadence: .everyChars(LLMConstants.streamLoopScanCadenceChars))
    private(set) var detectedLoop: LoopSignal?

    var hasLoop: Bool { detectedLoop != nil }

    /// Feeds one `contentDelta`. Returns `false` once repetition is detected so the
    /// caller can `break` out of the stream immediately.
    mutating func note(_ delta: String) -> Bool {
        guard detectedLoop == nil else { return false }
        let byteCount = delta.utf8.count
        guard byteCount > 0 else { return true }
        chunks.append(delta)
        bufferedBytes += byteCount
        scanGate.noteDelta(count: byteCount)
        let windowBytes = LoopScanner.streamingWindowChars
        while chunkStart + 1 < chunks.count {
            let headBytes = chunks[chunkStart].utf8.count
            guard bufferedBytes - headBytes >= windowBytes else { break }
            bufferedBytes -= headBytes
            chunkStart += 1
        }
        if chunkStart >= 64, chunkStart * 2 >= chunks.count {
            chunks.removeFirst(chunkStart)
            chunkStart = 0
        }
        guard scanGate.probeIsDue() else { return true }
        let snapshot = chunks[chunkStart...].joined()
        detectedLoop = LoopScanner.scanStreaming(
            thinking: "", content: snapshot, scope: .thinkingAndContent)
        return detectedLoop == nil
    }
}
