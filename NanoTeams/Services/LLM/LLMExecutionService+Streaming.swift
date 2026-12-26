import Foundation

/// Extension containing LLM streaming call logic, token collection, and post-stream processing.
extension LLMExecutionService {

    // MARK: - Streaming Result

    /// Encapsulates the result of a single LLM streaming call.
    struct StreamingResult {
        var assistantContent: String
        var thinkingContent: String
        var resolvedToolCalls: [StepToolCall]
        var sawHarmonyMarker: Bool
        var harmonyBuffer: String
        var tokenUsage: TokenUsage?
        /// What the server reported about how it processed this request's prompt. Used to tell
        /// a prompt-prefix cache hit from a silent re-prefill; absent on providers or versions
        /// that report nothing, which is never treated as evidence either way.
        var serverPrefill: ServerPrefillReport?
        /// What THIS APP did to the model's residency for this request — the complement of
        /// `serverPrefill` on the provider whose residency the app manages. See
        /// `ClientResidencyFacts`.
        var clientResidency: ClientResidencyFacts?
        /// Non-nil iff the stream was broken by an in-stream thinking loop on a
        /// TOP-LEVEL task. Drives `handleStreamLoopBreak` (clean-retry / terminal).
        /// The looping generation is discarded — `assistantContent`/`thinkingContent`/
        /// `resolvedToolCalls` are empty when this is set.
        var thinkingLoopSignal: LoopSignal?
        /// Why the server stopped — `stop`, `tool_calls`, `length` — when it said. `length`
        /// is the one `handleNoToolCalls` acts on: a turn cut off at the output ceiling made
        /// no call BECAUSE it was cut off, which is a different defect from every other
        /// no-call turn (a reasoning loop, measured 2026-09-13 on `gemma-4-26b`: 599 tokens
        /// of reasoning about a tool name the schema does not carry, then `length`).
        var serverDoneReason: String?
        /// The server's own words when it could not parse the model's NATIVE call
        /// (`LLMClientError.nativeToolCallRejected`). The stream is over, the turn resolved
        /// nothing, and `handleNoToolCalls` treats it as a malformed-call turn — the native
        /// twin of a Harmony envelope that failed to parse.
        var nativeCallRejection: String?
        /// Under a rejection: the call the accumulator had absorbed before the server refused
        /// it (the OpenAI-compat route streams the pieces first; Ollama's grammar refuses
        /// before any delta), rendered `name arguments` per line — for the card's envelope,
        /// never for the wire.
        var nativeCallAttempt: String?
        /// The mode this request ran under, so the no-call branches can word a correction in
        /// the protocol the model is actually using.
        var toolCallingMode: ToolCallingMode = .promptTaught
        /// Non-nil when the client resolved or replaced `config.modelName` before opening the
        /// 2xx stream (e.g. Splash blank resolution or one-shot `404 model_not_found` retry).
        var resolvedModelName: String?
    }

    // MARK: - Stream-content helpers

    /// Drops leading Unicode whitespace. Callers gate on
    /// `assistantCollected.isEmpty` so internal and trailing whitespace
    /// are preserved once the first non-whitespace char has been recorded.
    /// Post-commit cleanup (`ModelTokenCleaner.clean`) trims both ends.
    ///
    /// Wire-side: keeps `assistantCollected` free of the `[/reasoning]\n\n\n\n…`
    /// gap so the loop scanner, the tokens-only-retry diagnostic
    /// (`!assistantContent.isEmpty && clean(assistantContent).isEmpty`) and a
    /// partial commit see prose, not a whitespace prefix. The PREVIEW no longer
    /// depends on it: `StreamingPreviewManager` keeps `.content`
    /// `clean`-normal at both ends itself (2026-09-14).
    ///
    /// The GROWTH path only. A buffer that is still growing may legitimately
    /// end in whitespace the next delta continues from, so the tail is not
    /// this function's business: on the wire it is `clean`'s at commit, on
    /// the screen it is the manager's, which HOLDS it and delivers it with
    /// the next visible delta — see `stripSurroundingWhitespace` for the
    /// rewind, where the content is final.
    ///
    /// `ModelTokenCleaner.edgeWhitespace` on Unicode SCALARS — the set and the
    /// unit `clean` trims by, so the wire agrees with commit on exactly which
    /// scalars are edge whitespace. `Character.isWhitespace` (what stood here
    /// until 2026-09-14) reads the first scalar of a cluster and differs from
    /// the set on U+200B: a reply of one zero-width space stayed "content"
    /// here while `clean` emptied it, and the tokens-only nudge fired with no
    /// token in sight; and `" \u{301}"` (space + combining acute, one
    /// Character) was dropped whole where `clean` keeps the mark.
    static func stripLeadingWhitespace(_ text: String) -> String {
        String(text.unicodeScalars.drop(while: { ModelTokenCleaner.edgeWhitespace.contains($0) }))
    }

    /// Trims BOTH ends, for the marker rewind only.
    ///
    /// At the rewind the prose is FINAL for the rest of the turn — every later
    /// delta routes to the thinking pipe — so a trailing `\n\n` is not
    /// "formatting between paragraphs" that the next token will continue, it
    /// is a hanging tail before an envelope the user never sees.
    ///
    /// For the WIRE: `assistantCollected` is what the turn's content and the
    /// tokens-only-retry diagnostic read. The screen's edges are enforced by
    /// `StreamingPreviewManager.replaceContent` (`clean`), so this trim and the
    /// manager's agree by construction and the preview stays byte-identical
    /// to the value commit will produce — the bubble cannot shift when the
    /// turn lands. The blank band that motivated the trim (a trailing `\n\n`
    /// rendered by `SelectableMessageText` as empty line fragments for the
    /// whole envelope-assembly window, ~29 s on a 4-call Harmony turn) was
    /// fixed here first and generalized to every route on 2026-09-14, when
    /// native tool calls on LM Studio produced the same band with no marker
    /// to rewind at (MeditationApp task 113 run 6: `calls + 1` newlines per
    /// turn).
    ///
    /// Deliberately the SAME character set `ModelTokenCleaner.clean` uses
    /// (`ModelTokenCleaner.edgeWhitespace`, one definition for all three seams).
    /// Widening it past whitespace would eat the prose's own last character —
    /// `testRewind_noWhitespaceBeforeEnvelope_isUnchanged` is that guard.
    ///
    /// Internal whitespace is untouched — `testInternalNewlines_preservedAfterFirstNonWhitespaceChar`
    /// pins that paragraph breaks inside the body still round-trip.
    ///
    /// Safe against `StreamingPreviewManager.replaceContent`, whose empty-guard
    /// covers only the CREATE branch (an existing preview is overwritten
    /// unconditionally): this can never empty a non-empty `preMarker`, because
    /// the leading strip already ran, so the value either is empty or starts
    /// with a non-whitespace character. Both ends of that are pinned end-to-end —
    /// `testHarmonyEnvelope_pureToolCallAfterReasoning_stripsGapToEmpty` for the
    /// all-whitespace case, `testRewind_tokensOnlyProse_staysDetectableAsTokensOnly`
    /// for the all-tokens one.
    static func stripSurroundingWhitespace(_ text: String) -> String {
        text.trimmingCharacters(in: ModelTokenCleaner.edgeWhitespace)
    }

    // MARK: - LLM Streaming

    /// Executes a single LLM streaming call and collects assistant content, thinking, and tool calls.
    /// Uses inline streaming: pre-creates an LLMMessage at stream start, streams content into it,
    /// and commits final content on completion (or partial content on cancellation).
    func performStreamingCall(
        stepID: String,
        taskID: Int,
        roleForMessage: Role,
        client: any LLMClient,
        config: LLMConfig,
        tools: [ToolSchema],
        conversationMessages: [ChatMessage],
        networkLogger: NetworkLogger?,
        roleName: String? = nil,
        onResolvedModel: ((String) -> Void)? = nil
    ) async throws -> StreamingResult {
        guard let delegate else {
            return StreamingResult(
                assistantContent: "", thinkingContent: "",
                resolvedToolCalls: [], sawHarmonyMarker: false, harmonyBuffer: "",
                toolCallingMode: config.toolCallingMode)
        }

        let loopScanTask = delegate.loadedTask(taskID)
        var state = StreamCallState(
            stepID: stepID,
            taskID: taskID,
            roleForMessage: roleForMessage,
            streamingMessageID: UUID(),
            knownNames: HarmonyToolCallParser.knownNames(advertising: tools),
            delegate: delegate,
            config: config,
            tools: tools,
            loopScanEnabled: loopScanTask != nil,
            loopScanIsTopLevel: loopScanTask?.parentTaskID == nil,
            onResolvedModel: onResolvedModel
        )

        await beginStreamingMessageIfLive(state: state)

        do {
            try await consumeStreamingEvents(
                client: client,
                config: config,
                messages: conversationMessages,
                tools: tools,
                logger: networkLogger,
                stepID: stepID,
                roleName: roleName,
                state: &state
            )
            delegate.clearStreamingProcessingStatus(stepID: stepID, taskID: taskID)
            state.resolvedToolCalls = resolveStreamToolCalls(state: &state)
            await finalizeStreamTurn(state: state)
        } catch is CancellationError {
            delegate.clearStreamingProcessingStatus(stepID: stepID, taskID: taskID)
            await commitStreamedContent(state: state)
            throw CancellationError()
        } catch LLMClientError.nativeToolCallRejected(let reason) {
            delegate.clearStreamingProcessingStatus(stepID: stepID, taskID: taskID)
            state.nativeCallRejection = reason
            state.nativeCallAttempt = Self.renderedAttempt(state.toolAccumulator.finalize())
            state.resolvedToolCalls = []
            await commitStreamedContent(state: state)
        } catch {
            delegate.clearStreamingProcessingStatus(stepID: stepID, taskID: taskID)
            throw error
        }

        return makeStreamingResult(state: state)
    }

    private func consumeStreamingEvents(
        client: any LLMClient,
        config: LLMConfig,
        messages: [ChatMessage],
        tools: [ToolSchema],
        logger: NetworkLogger?,
        stepID: String,
        roleName: String?,
        state: inout StreamCallState
    ) async throws {
        // prefix-cache-owner: the role step itself — `runOneLLMToolIteration` records
        // `.step(taskID:stepID:)` before this send and resolves the verdict after it.
        for try await event in client.streamChat(
            config: config, messages: messages, tools: tools,
            logger: logger, stepID: stepID, roleName: roleName)
        {
            if Task.isCancelled { throw CancellationError() }
            if handleStreamingEvent(event, state: &state) { break }
        }
        if Task.isCancelled { throw CancellationError() }
    }

    private func finalizeStreamTurn(state: StreamCallState) async {
        if state.thinkingLoopSignal != nil {
            // Top-level thinking-loop break: discard the looping generation instead of committing.
            await state.delegate.discardStreaming(
                stepID: state.stepID, messageID: state.streamingMessageID, taskID: state.taskID)
        } else {
            await commitStreamedContent(state: state)
        }
    }

    private struct StreamCallState {
        let stepID: String
        let taskID: Int
        let roleForMessage: Role
        let streamingMessageID: UUID
        let knownNames: Set<String>
        let delegate: LLMExecutionDelegate
        let config: LLMConfig
        let tools: [ToolSchema]
        let loopScanEnabled: Bool
        let loopScanIsTopLevel: Bool
        let onResolvedModel: ((String) -> Void)?

        var assistantCollected = ""
        var thinkingCollected = ""
        var loopScanGate = StreamProbeGate(
            cadence: .everyChars(LLMConstants.streamLoopScanCadenceChars))
        var toolDeltaScanGate = StreamProbeGate(
            cadence: .geometric(growthNumerator: 3, growthDenominator: 2, firstAtUnits: 0))
        var harmonyProbeGate = StreamProbeGate(
            cadence: .geometric(growthNumerator: 3, growthDenominator: 2, firstAtUnits: 2))
        var toolAccumulator = ToolCallAccumulator()
        var sawHarmonyMarker = false
        var harmonyBuffer = ""
        var uiBuffer = ""
        var capturedUsage: TokenUsage?
        var capturedPrefill: ServerPrefillReport?
        var capturedResidency: ClientResidencyFacts?
        var capturedDoneReason: String?
        var capturedResolvedModelName: String?
        var nativeCallRejection: String?
        var nativeCallAttempt: String?
        var duplicateNativeCallsSeen = false
        var processingProgressCleared = false
        var resolvedToolCalls: [StepToolCall] = []
        var thinkingLoopSignal: LoopSignal?
    }

    private enum StreamContentAction {
        case append(String)
        case consumed
        case breakStream
    }

    private func beginStreamingMessageIfLive(state: StreamCallState) async {
        guard isExecutionLive(stepID: state.stepID, taskID: state.taskID) else { return }
        await state.delegate.beginStreaming(
            stepID: state.stepID, taskID: state.taskID,
            messageID: state.streamingMessageID, role: state.roleForMessage, isCompacting: false)
        #if DEBUG
        SubmitLatencyProbe.markStream()
        #endif
        state.delegate.updateStreamingProcessingStatus(
            stepID: state.stepID, taskID: state.taskID, status: .indeterminate)
    }

    private func clearProcessingProgressIfNeeded(state: inout StreamCallState) {
        guard !state.processingProgressCleared else { return }
        state.delegate.clearStreamingProcessingStatus(stepID: state.stepID, taskID: state.taskID)
        state.processingProgressCleared = true
    }

    private func appendAssistantDelta(_ text: String, state: inout StreamCallState) {
        guard !text.isEmpty else { return }
        let delta = state.assistantCollected.isEmpty ? Self.stripLeadingWhitespace(text) : text
        guard !delta.isEmpty else { return }
        state.assistantCollected += delta
        state.loopScanGate.noteDelta(count: delta.count)
        state.delegate.appendStreamingPreview(
            stepID: state.stepID, taskID: state.taskID,
            messageID: state.streamingMessageID, role: state.roleForMessage, content: delta)
    }

    private func handleStreamingEvent(_ event: StreamEvent, state: inout StreamCallState) -> Bool {
        if !event.thinkingDelta.isEmpty {
            handleThinkingDelta(event.thinkingDelta, state: &state)
        }
        if !state.processingProgressCleared, let progress = event.processingProgress {
            state.delegate.updateStreamingProcessingStatus(
                stepID: state.stepID, taskID: state.taskID, status: .fraction(progress))
        }
        if !event.contentDelta.isEmpty {
            switch handleContentDelta(event.contentDelta, state: &state) {
            case .breakStream:
                return true
            case .consumed:
                return false
            case .append(let delta):
                appendAssistantDelta(delta, state: &state)
            }
        }
        if !event.toolCallDeltas.isEmpty, !state.duplicateNativeCallsSeen {
            handleToolCallDeltas(event.toolCallDeltas, state: &state)
        }
        captureStreamMetadata(event, state: &state)
        return scanForStreamLoop(state: &state)
    }

    private func handleThinkingDelta(_ delta: String, state: inout StreamCallState) {
        state.thinkingCollected += delta
        state.loopScanGate.noteDelta(count: delta.count)
        state.delegate.appendStreamingThinking(stepID: state.stepID, taskID: state.taskID, content: delta)
        state.delegate.markStreamActivity(stepID: state.stepID, taskID: state.taskID)
        clearProcessingProgressIfNeeded(state: &state)
    }

    private func handleContentDelta(_ delta: String, state: inout StreamCallState) -> StreamContentAction {
        clearProcessingProgressIfNeeded(state: &state)
        state.delegate.markStreamActivity(stepID: state.stepID, taskID: state.taskID)
        if state.sawHarmonyMarker {
            return handleHarmonyContinuationDelta(delta, state: &state)
        }
        return handleProseOrMarkerDelta(delta, state: &state)
    }

    private func handleHarmonyContinuationDelta(_ delta: String, state: inout StreamCallState) -> StreamContentAction {
        state.harmonyBuffer += delta
        state.harmonyProbeGate.noteDelta(count: delta.count)
        state.delegate.appendStreamingThinking(stepID: state.stepID, taskID: state.taskID, content: delta)
        if delta.contains(HarmonyToolCallParser.callMarker) || delta.contains("<|end|>") {
            state.harmonyProbeGate.noteUnit()
            if state.harmonyProbeGate.probeIsDue() {
                let extracted = harmonyParser.extractAllToolCalls(
                    from: state.harmonyBuffer, knownNames: state.knownNames)
                if Self.containsDuplicateToolCalls(extracted) {
                    return .breakStream
                }
            }
        }
        return .consumed
    }

    private func handleProseOrMarkerDelta(_ delta: String, state: inout StreamCallState) -> StreamContentAction {
        state.uiBuffer += delta
        guard StreamMarkerWindow.harmonyNeedleArrived(
            buffer: state.uiBuffer, newDeltaCount: delta.count
        ) else {
            return .append(delta)
        }
        state.uiBuffer = HarmonySentinelNormalizer.normalize(state.uiBuffer, knownNames: state.knownNames)
        state.sawHarmonyMarker = true
        state.delegate.markStreamingToolCall(stepID: state.stepID, taskID: state.taskID)
        state.harmonyBuffer = state.uiBuffer
        state.harmonyProbeGate.seed(
            adoptedLength: state.harmonyBuffer.count,
            units: Self.closeMarkerCount(in: state.harmonyBuffer))
        if state.harmonyProbeGate.probeIsDue(),
           Self.containsDuplicateToolCalls(
               harmonyParser.extractAllToolCalls(from: state.harmonyBuffer, knownNames: state.knownNames)) {
            return .breakStream
        }
        rewindPreviewToEarliestMarker(state: &state)
        return .consumed
    }

    private func rewindPreviewToEarliestMarker(state: inout StreamCallState) {
        guard let lower = Self.earliestHarmonyMarkerIndex(in: state.uiBuffer) else { return }
        let preMarker = Self.stripSurroundingWhitespace(String(state.uiBuffer[..<lower]))
        state.loopScanGate.noteReplacement(
            oldCount: state.assistantCollected.count,
            newCount: preMarker.count)
        state.assistantCollected = preMarker
        state.delegate.replaceStreamingPreview(
            stepID: state.stepID,
            taskID: state.taskID,
            messageID: state.streamingMessageID,
            role: state.roleForMessage,
            content: preMarker
        )
        state.delegate.appendStreamingThinking(
            stepID: state.stepID, taskID: state.taskID, content: String(state.uiBuffer[lower...]))
    }

    private nonisolated static func earliestHarmonyMarkerIndex(in buffer: String) -> String.Index? {
        var earliestLower: String.Index?
        for marker in HarmonyToolCallParser.harmonyMarkers {
            guard let range = buffer.range(of: marker) else { continue }
            if let current = earliestLower {
                if range.lowerBound < current { earliestLower = range.lowerBound }
            } else {
                earliestLower = range.lowerBound
            }
        }
        return earliestLower
    }

    private func handleToolCallDeltas(_ deltas: [StreamEvent.ToolCallDelta], state: inout StreamCallState) {
        state.toolAccumulator.absorb(deltas)
        clearProcessingProgressIfNeeded(state: &state)
        state.delegate.markStreamActivity(stepID: state.stepID, taskID: state.taskID)
        state.delegate.markStreamingToolCall(stepID: state.stepID, taskID: state.taskID)
        for toolDelta in deltas {
            let fragment = (toolDelta.name ?? "") + (toolDelta.argumentsDelta ?? "")
            if !fragment.isEmpty {
                state.delegate.appendStreamingThinking(
                    stepID: state.stepID, taskID: state.taskID, content: fragment)
            }
        }
        if state.toolAccumulator.hasRawDuplicate {
            state.duplicateNativeCallsSeen = true
            return
        }
        let deltaChars = deltas.reduce(0) {
            $0 + ($1.argumentsDelta?.count ?? 0) + ($1.name?.count ?? 0)
        }
        state.toolDeltaScanGate.noteDelta(count: deltaChars)
        if state.toolDeltaScanGate.probeIsDue(),
           Self.containsDuplicateToolCalls(state.toolAccumulator.finalize()) {
            state.duplicateNativeCallsSeen = true
        }
    }

    private func captureStreamMetadata(_ event: StreamEvent, state: inout StreamCallState) {
        if let usage = event.tokenUsage { state.capturedUsage = usage }
        if let prefill = event.serverPrefill { state.capturedPrefill = prefill }
        if let residency = event.clientResidency { state.capturedResidency = residency }
        if let doneReason = event.serverDoneReason { state.capturedDoneReason = doneReason }
        guard let modelName = event.resolvedModelName else { return }
        state.capturedResolvedModelName = modelName
        if !modelName.isEmpty, modelName != state.config.modelName {
            state.onResolvedModel?(modelName)
        }
    }

    /// Returns `true` when the caller should break the stream (top-level loop).
    private func scanForStreamLoop(state: inout StreamCallState) -> Bool {
        guard state.loopScanEnabled, state.loopScanGate.isDue else { return false }
        if state.loopScanIsTopLevel {
            guard let signal = LoopScanner.scanStreaming(
                thinking: state.thinkingCollected, content: "", scope: .thinkingOnly
            ) else {
                state.loopScanGate.recordProbe()
                return false
            }
            state.thinkingLoopSignal = signal
            return true
        }
        guard let signal = LoopScanner.scanStreaming(
            thinking: state.thinkingCollected, content: state.assistantCollected, scope: .thinkingAndContent
        ) else {
            state.loopScanGate.recordProbe()
            return false
        }
        if state.delegate.noteStreamLoop(taskID: state.taskID, stepID: state.stepID, signal: signal) {
            state.loopScanGate.recordProbe()
        }
        return false
    }

    private func resolveStreamToolCalls(state: inout StreamCallState) -> [StepToolCall] {
        // 1. Provider-native `tool_calls` deltas always win.
        var resolvedToolCalls = state.toolAccumulator.finalize()
        // 2. Harmony envelope in the content channel (never from reasoning).
        if resolvedToolCalls.isEmpty, state.sawHarmonyMarker {
            resolvedToolCalls = harmonyParser.extractAllToolCalls(
                from: state.harmonyBuffer, knownNames: state.knownNames)
        }
        // 3. Last resort: unframed reply with no sentinel.
        if resolvedToolCalls.isEmpty, !state.sawHarmonyMarker,
           let salvaged = BareToolCallSalvage.salvage(
               from: state.assistantCollected, advertised: state.tools)
        {
            resolvedToolCalls = [salvaged]
            let promoted = state.assistantCollected
            state.assistantCollected = ""
            state.delegate.replaceStreamingPreview(
                stepID: state.stepID, taskID: state.taskID, messageID: state.streamingMessageID,
                role: state.roleForMessage, content: "")
            state.delegate.appendStreamingThinking(
                stepID: state.stepID, taskID: state.taskID, content: promoted)
        }
        resolvedToolCalls = Self.deduplicateToolCalls(resolvedToolCalls)
        return Self.assigningProviderIDs(resolvedToolCalls)
    }

    private func commitStreamedContent(state: StreamCallState) async {
        // Post-teardown barrier for both normal and cancellation commits.
        guard isExecutionLive(stepID: state.stepID, taskID: state.taskID) else { return }
        let cleanedContent = ModelTokenCleaner.clean(state.assistantCollected)
        let thinkingToCommit: String? =
            state.thinkingCollected.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? nil : state.thinkingCollected
        await state.delegate.commitStreaming(
            stepID: state.stepID, taskID: state.taskID,
            content: cleanedContent, thinking: thinkingToCommit)
    }

    private func makeStreamingResult(state: StreamCallState) -> StreamingResult {
        StreamingResult(
            assistantContent: state.assistantCollected,
            thinkingContent: state.thinkingCollected,
            resolvedToolCalls: state.resolvedToolCalls,
            sawHarmonyMarker: state.sawHarmonyMarker,
            harmonyBuffer: state.harmonyBuffer,
            tokenUsage: state.capturedUsage,
            serverPrefill: state.capturedPrefill,
            clientResidency: state.capturedResidency,
            thinkingLoopSignal: state.thinkingLoopSignal,
            serverDoneReason: state.capturedDoneReason,
            nativeCallRejection: state.nativeCallRejection,
            nativeCallAttempt: state.nativeCallAttempt,
            toolCallingMode: state.config.toolCallingMode,
            resolvedModelName: state.capturedResolvedModelName
        )
    }

    /// The calls a rejected turn had streamed, one `name arguments` line each, for the
    /// `rejected_tool_call` card; nil when the server refused before any delta.
    static func renderedAttempt(_ calls: [StepToolCall]) -> String? {
        let lines = calls.map { "\($0.name) \($0.argumentsJSON)".trimmingCharacters(in: .whitespaces) }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    /// Every call with an id — the provider's when it sent one, a fresh one otherwise.
    nonisolated static func assigningProviderIDs(_ calls: [StepToolCall]) -> [StepToolCall] {
        calls.map { call in
            guard call.providerID == nil else { return call }
            var minted = call
            minted.providerID = UUID().uuidString
            return minted
        }
    }

    // MARK: - Streaming-time loop detection helpers

    /// Canonical `(name, sortedKeysJSON(arguments))` signature for a streamed tool call.
    /// Returns `nil` if `argumentsJSON` is not yet valid JSON (during incremental streaming
    /// of a partial argument blob) — caller treats nil as "skip, not yet comparable".
    nonisolated static func canonicalToolCallSignature(_ call: StepToolCall) -> String? {
        guard let dict = ToolCallDataUtils.parseJSON(call.argumentsJSON),
              let data = try? JSONSerialization.data(
                  withJSONObject: dict, options: [.sortedKeys, .withoutEscapingSlashes]),
              let canonical = String(data: data, encoding: .utf8)
        else { return nil }
        return "\(call.name)\u{1F}\(canonical)"
    }

    /// Returns `true` if `calls` contains two distinct entries whose canonical signature
    /// matches. Calls whose arguments aren't yet parseable are ignored (incremental streaming).
    ///
    /// Cost note (2026-08-21): a single tool call's args can grow into the hundreds of
    /// KB, and the raw fast path below short-circuits only when a duplicate EXISTS — a
    /// healthy stream with two DISTINCT calls falls through to the canonical loop, a
    /// full JSON parse of every blob. That is why the streaming loop no longer calls
    /// this per `toolCallDeltas` event: byte-identical duplicates are caught per delta
    /// by `ToolCallAccumulator.hasRawDuplicate` (running hashes, O(#calls)), and this
    /// function runs behind `toolDeltaScanGate` — plus at the gated harmony re-extract
    /// sites and once post-stream, where the inputs are final.
    /// How many tool-call envelopes a buffer could hold, for the cheap gate in front of
    /// the (expensive) re-parse. `max` rather than a sum because one envelope commonly
    /// carries BOTH terminators — summing would report 2 for a single call and re-parse
    /// on every stream.
    nonisolated static func closeMarkerCount(in buffer: String) -> Int {
        max(buffer.components(separatedBy: HarmonyToolCallParser.callMarker).count - 1,
            buffer.components(separatedBy: "<|end|>").count - 1)
    }

    nonisolated static func containsDuplicateToolCalls(_ calls: [StepToolCall]) -> Bool {
        guard calls.count >= 2 else { return false }

        var rawSeen = Set<String>()
        for call in calls {
            let raw = "\(call.name)\u{1F}\(call.argumentsJSON)"
            if !rawSeen.insert(raw).inserted { return true }
        }

        var canonicalSeen = Set<String>()
        for call in calls {
            guard let sig = canonicalToolCallSignature(call) else { continue }
            if !canonicalSeen.insert(sig).inserted { return true }
        }
        return false
    }

    /// Drops later occurrences of any tool call whose canonical signature already appeared
    /// — preserves the FIRST occurrence per signature. Calls with non-parseable arguments
    /// pass through unchanged (we cannot prove they are duplicates).
    nonisolated static func deduplicateToolCalls(_ calls: [StepToolCall]) -> [StepToolCall] {
        var seen = Set<String>()
        var unique: [StepToolCall] = []
        for call in calls {
            guard let sig = canonicalToolCallSignature(call) else {
                unique.append(call)
                continue
            }
            if seen.insert(sig).inserted { unique.append(call) }
        }
        return unique
    }

    /// Longest unresolved Harmony buffer replayed back to the model. Big enough for any
    /// real tool call (the largest observed `create_artifact` envelope is well under it),
    /// small enough that a model stuck emitting a wall of text cannot pin a huge block
    /// into every subsequent request's prefix.
    nonisolated static let maxUnresolvedEnvelopeAnchorLength = 2000

    /// What an assistant turn carries when its Harmony envelope resolved to no tool call:
    /// the raw bytes, capped, or nil when there were none.
    ///
    /// Nil rather than `""` for an empty buffer — `content: nil` is the existing "the turn
    /// happened but said nothing" anchor, and fabricating content the model never emitted
    /// would be a different lie from the one this fixes.
    nonisolated static func unresolvedEnvelopeAnchor(_ harmonyBuffer: String) -> String? {
        let trimmed = harmonyBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard trimmed.count > maxUnresolvedEnvelopeAnchorLength else { return trimmed }
        return String(trimmed.prefix(maxUnresolvedEnvelopeAnchorLength)) + "… [truncated]"
    }

    // MARK: - Post-Stream Processing

    /// Appends the assistant/tool-call turn to the conversation and the persisted log.
    ///
    /// The turn is appended AS THE MODEL GENERATED IT: under `.native` the raw reasoning rides
    /// `ChatMessage.reasoning` beside the calls and the content, on every branch below — the
    /// tool-call turn, the prose turn, the empty anchor. The two structured wires replay it in
    /// the provider's own field (`reasoning_content`, `thinking`) and the template's gate decides
    /// what of it the model sees again; a server whose cache cannot be trimmed (Qwen3.5's
    /// recurrent layers under LM Studio's batching kit) continues its cache only on that
    /// byte-identical turn — 0.39 s vs 13.28 s to first token at 19.9k tokens (2026-09-14). Under
    /// `.promptTaught` the flattened wires have no slot for it, so the record carries none: the
    /// transcript is what was sent. Whitespace-only reasoning is the empty think block some
    /// models emit and is not a turn's reasoning — the rule `commitStreaming` applies above.
    ///
    /// Returns nothing, and used to claim otherwise: the signature was `-> LLMStepStop?` with the
    /// doc "returns `.completed` if the LLM signaled task completion", but the body's only
    /// function-level return was `return nil`, so the caller's `if let completionStop` could not
    /// fire on any input. There is no such signal to detect — a step ends through
    /// `checkArtifactCompleteness` after `create_artifact`, or through `handleNoToolCalls` — so
    /// the honest fix is to delete the promise rather than invent a producer for it. Removing the
    /// optional also turned two `XCTAssertNil(stop)` assertions into compile errors, which is what
    /// they deserved: they could never have failed.
    func processStreamingResult(
        _ result: StreamingResult,
        stepID: String,
        taskID: Int,
        conversationMessages: inout [ChatMessage]
    ) async {
        let stepKey = TaskStepKey(taskID: taskID, stepID: stepID)
        let hasContent = !result.assistantContent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasToolCalls = !result.resolvedToolCalls.isEmpty
        let isRejectedTurn = result.nativeCallRejection != nil
        let reasoning = Self.nativeModeReasoning(from: result)

        if hasContent || hasToolCalls || isRejectedTurn {
            if hasToolCalls {
                let cleanedContent = hasContent ? ModelTokenCleaner.clean(result.assistantContent) : nil
                let toolCallMessages = Self.mapChatToolCalls(from: result.resolvedToolCalls)
                appendAssistantTurn(
                    ChatMessage(
                        role: .assistant,
                        content: cleanedContent,
                        toolCalls: toolCallMessages,
                        reasoning: reasoning
                    ),
                    stepKey: stepKey, to: &conversationMessages)
            } else {
                let content = Self.contentWithUnresolvedAnchor(
                    hasContent: hasContent,
                    assistantContent: result.assistantContent,
                    harmonyBuffer: result.harmonyBuffer)
                appendAssistantTurn(
                    ChatMessage(role: .assistant, content: content, reasoning: reasoning),
                    stepKey: stepKey, to: &conversationMessages)
            }
        } else {
            appendAssistantTurn(
                ChatMessage(
                    role: .assistant,
                    content: Self.unresolvedEnvelopeAnchor(result.harmonyBuffer),
                    reasoning: reasoning),
                stepKey: stepKey, to: &conversationMessages)
        }
        await appendRestampedToolCallsIfNeeded(
            result.resolvedToolCalls, stepID: stepID, taskID: taskID)
    }

    private static func nativeModeReasoning(from result: StreamingResult) -> String? {
        guard result.toolCallingMode == .native,
              !result.thinkingContent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        return result.thinkingContent
    }

    private static func mapChatToolCalls(from calls: [StepToolCall]) -> [ChatToolCall] {
        calls.map { call in
            ChatToolCall(
                id: call.providerID ?? UUID().uuidString,
                name: call.name,
                argumentsJSON: call.argumentsJSON
            )
        }
    }

    private static func contentWithUnresolvedAnchor(
        hasContent: Bool, assistantContent: String, harmonyBuffer: String
    ) -> String? {
        let cleanedContent = hasContent ? ModelTokenCleaner.clean(assistantContent) : nil
        guard let anchor = unresolvedEnvelopeAnchor(harmonyBuffer) else { return cleanedContent }
        return [cleanedContent, anchor]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n")
    }

    private func appendRestampedToolCallsIfNeeded(
        _ calls: [StepToolCall], stepID: String, taskID: Int
    ) async {
        guard !calls.isEmpty else { return }
        let restamped = calls.map { call in
            var copy = call
            copy.createdAt = MonotonicClock.shared.now()
            return copy
        }
        await appendToolCalls(stepID: stepID, taskID: taskID, toolCalls: restamped)
    }

    /// Appends `turn` to the wire and, when it qualifies, pushes its WIRE content onto the
    /// step's message-loop ring.
    ///
    /// This is the only production site that appends a `.assistant` `ChatMessage` to the wire
    /// (grep-pinned by `ConversationAppendInvariantTests.testTheWireHasOneAssistantAppendSite`),
    /// which is what makes one push site sufficient (CLAUDE.md #51). Membership is decided by
    /// `ConversationRepairService.qualifiesForMessageLoop` on the message ACTUALLY appended —
    /// so the tool-call branch never qualifies, and the anchor-only branch does whenever the
    /// anchor is non-empty: an anchor turn has content and no tool calls, exactly what the
    /// detector's walk counted before the ring existed. The pushed string is the wire content
    /// (`cleanedContent` plus the optional anchor, or the anchor alone), never
    /// `result.assistantContent`, because the ring must equal the walk over the wire.
    private func appendAssistantTurn(
        _ turn: ChatMessage, stepKey: TaskStepKey, to conversationMessages: inout [ChatMessage]
    ) {
        conversationMessages.append(turn)
        if turn.role == .assistant, !(turn.toolCalls?.isEmpty ?? true) {
            executionStates[stepKey]?.recentNoToolAssistantContents = []
            return
        }
        guard ConversationRepairService.qualifiesForMessageLoop(turn),
              let content = turn.content,
              var ring = executionStates[stepKey]?.recentNoToolAssistantContents
        else { return }
        ConversationRepairService.pushMessageLoopContent(content, into: &ring)
        executionStates[stepKey]?.recentNoToolAssistantContents = ring
    }

}
