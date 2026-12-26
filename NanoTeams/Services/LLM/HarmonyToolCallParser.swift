import Foundation

// MARK: - Strategy Protocol

/// Strategy for parsing tool calls from a specific marker format.
/// Implement this protocol to add new marker-based parsing formats (OCP).
nonisolated protocol ToolCallParsingStrategy: Sendable {
    /// - Parameter knownNames: every name that IS a tool on this call. A step that
    ///   advertised MCP tools passes the union of the registry and its own schema names —
    ///   `ToolNames.allNames` is a compile-time list and cannot hold a tool an external
    ///   server published a moment ago, so without the union those calls parse as "not a
    ///   tool" and are dropped silently.
    func parse(from text: String, knownNames: Set<String>) -> [StepToolCall]
}

nonisolated extension ToolCallParsingStrategy {
    /// The registry-only reading, for a caller with no schema array in hand. A protocol
    /// requirement cannot carry a default, so the default lives here.
    func parse(from text: String) -> [StepToolCall] {
        parse(from: text, knownNames: ToolNames.allNames)
    }
}

nonisolated fileprivate func scanMarkedToolCalls(
    in text: String,
    marker: String,
    handle: (Substring, String.Index, inout [StepToolCall]) -> String.Index?
) -> [StepToolCall] {
    guard let firstMarkerRange = text.range(of: marker) else { return [] }
    let tail = text[firstMarkerRange.lowerBound...]
    var cursor = tail.startIndex
    var results: [StepToolCall] = []
    while let markerRange = tail.range(of: marker, range: cursor..<tail.endIndex) {
        let index = ToolCallParsingHelpers.skipWhitespace(in: tail, from: markerRange.upperBound)
        guard let nextCursor = handle(tail, index, &results) else { break }
        cursor = nextCursor
    }
    return results
}

// MARK: - Call Marker Strategy

/// Parses `<|call|>` format: `<|call|>{JSON}<|end|>` or `<|call|>tool_name {JSON}<|end|>`
nonisolated struct CallMarkerStrategy: ToolCallParsingStrategy {
    static let callMarker = "<|call|>"
    static let endMarker = "<|end|>"

    func parse(from text: String, knownNames: Set<String>) -> [StepToolCall] {
        scanMarkedToolCalls(in: text, marker: Self.callMarker) { tail, index, results in
            if index >= tail.endIndex { return nil }
            if tail[index] == "{" {
                let (call, nextCursor) = parseBraceCall(in: tail, from: index, knownNames: knownNames)
                if let call { results.append(call) }
                if let nextCursor { return nextCursor }
            }
            if let (call, nextCursor) = parseNamedCall(in: tail, from: index) {
                results.append(call)
                return nextCursor
            }
            return ToolCallParsingHelpers.advanceCursor(
                in: tail, from: index, endMarker: Self.endMarker)
        }
    }

    private func parseBraceCall(
        in tail: Substring, from index: String.Index, knownNames: Set<String>
    ) -> (call: StepToolCall?, nextCursor: String.Index?) {
        if let (jsonText, endIndex, skippedEmptyObjects) = ToolCallParsingHelpers.extractCallObject(
            in: tail, from: index, endMarker: Self.endMarker)
        {
            if var call = ToolCallParsingHelpers.parseToolCallFromJSON(jsonText, knownNames: knownNames) {
                call.argumentRepairNote = ToolCallParsingHelpers.mergedRepairNote(
                    [call.argumentRepairNote,
                     ToolCallParsingHelpers.leadingEmptyObjectsNote(count: skippedEmptyObjects)]
                        .compactMap { $0 })
                return (call, ToolCallParsingHelpers.advanceCursor(
                    in: tail, from: endIndex, endMarker: Self.endMarker))
            }
            guard tail.range(of: Self.endMarker, range: index..<tail.endIndex) != nil else {
                return (nil, ToolCallParsingHelpers.advanceCursor(
                    in: tail, from: endIndex, endMarker: Self.endMarker))
            }
        }
        guard let (rawBody, afterMarker) = ToolCallParsingHelpers.endMarkerBoundedBody(
            in: tail, from: index, endMarker: Self.endMarker) else {
            return (nil, nil)
        }
        let call = ToolCallParsingHelpers.parseToolCallFromJSON(rawBody, knownNames: knownNames)
            ?? ToolCallParsingHelpers.parseAfterRepairAndRewalk(rawBody, knownNames: knownNames)
        return (call, afterMarker)
    }

    private func parseNamedCall(
        in tail: Substring, from index: String.Index
    ) -> (call: StepToolCall, nextCursor: String.Index)? {
        guard let (name, nameEnd) = ToolCallParsingHelpers.extractIdentifier(in: tail, from: index),
              !ChannelMarkerStrategy.reservedChannelNames.contains(name.lowercased()) else {
            return nil
        }
        let argsIndex = ToolCallParsingHelpers.skipWhitespace(in: tail, from: nameEnd)
        guard argsIndex < tail.endIndex, tail[argsIndex] == "{",
              let (jsonText, endIndex) = ToolCallParsingHelpers.extractJSONBracedValue(
                  in: tail, from: argsIndex) else {
            return nil
        }
        let args = ToolCallParsingHelpers.normalizeArgumentsJSONString(
            JSONUtilities.sanitizeJSONControlCharacters(jsonText))
        let call = StepToolCall(providerID: nil, name: name, argumentsJSON: args)
        return (call, ToolCallParsingHelpers.advanceCursor(
            in: tail, from: endIndex, endMarker: Self.endMarker))
    }
}

// MARK: - Start Marker Strategy

/// Parses two `<|start|>`-opened formats:
///   1. `<|start|>functions.TOOL_NAME<|message|>{JSON}` — canonical Harmony form.
///   2. `<|start|>commentary|final … to=NAME … <|constrain|>… <|message|>{JSON}` —
///      malformed variant emitted by `gpt-oss-20b` and similar models that mix
///      the `<|start|>` opening marker with channel-style framing. Without
///      this branch the envelope parses as zero tool calls, the engine sends
///      a "did not call any tools" retry, and `ModelTokenCleaner` strips the
///      `<|…|>` markers leaving residue like `commentary to=read_file json{…}`
///      visible in the activity feed.
///
/// Role markers (`<|start|>user…`, `<|start|>assistant…`, etc.) are also
/// emitted by buggy models — they're inlined next-turn content, NOT tool
/// calls. We skip them so they don't get mis-parsed.
nonisolated struct StartMarkerStrategy: ToolCallParsingStrategy {
    static let startMarker = "<|start|>"
    static let messageMarker = "<|message|>"
    static let endMarker = "<|end|>"

    /// Identifiers that mark an inlined role turn rather than a tool call.
    /// When `<|start|>` is followed by one of these, advance past and continue —
    /// never parse as a tool envelope.
    static let roleMarkers: Set<String> = [
        "user", "assistant", "system", "developer", "tool",
    ]

    /// Returns true if the content immediately after a `<|start|>` marker
    /// begins with one of the role identifiers. Looks at a bounded prefix
    /// because models inline next-turn content with no separator (e.g.
    /// `<|start|>userI've examined…`), so full-identifier equality on
    /// `extractIdentifier`'s output would miss the role token.
    static func remainderBeginsWithRoleMarker(_ remainder: Substring) -> Bool {
        let lowered = remainder.prefix(16).lowercased()
        return roleMarkers.contains(where: { lowered.hasPrefix($0) })
    }

    func parse(from text: String, knownNames: Set<String>) -> [StepToolCall] {
        // Forward progress is guaranteed by the `range(of: startMarker)` lookup
        // returning strictly later occurrences, NOT by `advanceCursor` moving
        // the cursor (which can no-op when `<|end|>` is absent).
        scanMarkedToolCalls(in: text, marker: Self.startMarker) { tail, index, results in
            // Path 1: <|start|>functions.NAME<|message|>{JSON}
            let prefix = "functions."
            if tail[index...].hasPrefix(prefix) {
                let afterPrefix = tail.index(index, offsetBy: prefix.count)
                if let next = parseFunctionsEnvelope(in: tail, from: afterPrefix) {
                    results.append(next.call)
                    return next.nextCursor
                }
                return ToolCallParsingHelpers.advanceCursor(
                    in: tail, from: afterPrefix, endMarker: Self.endMarker)
            }

            // Path 2a: role markers (user/assistant/system/developer/tool) — skip.
            // Path 2b: channel-style envelope (commentary/final/...) — delegate
            // to ChannelEnvelopeParser, bounded by the next <|start|> marker.
            if Self.remainderBeginsWithRoleMarker(tail[index...]) {
                return ToolCallParsingHelpers.advanceCursor(
                    in: tail, from: index, endMarker: Self.endMarker)
            }

            let blockEnd =
                tail.range(of: Self.startMarker, range: index..<tail.endIndex)?.lowerBound
                    ?? tail.endIndex
            if let envelope = ChannelEnvelopeParser.parseEnvelope(
                in: tail, cursorAfterOpening: index, blockEnd: blockEnd)
            {
                results.append(envelope.call)
                return envelope.nextStart
            }

            return ToolCallParsingHelpers.advanceCursor(
                in: tail, from: index, endMarker: Self.endMarker)
        }
    }

    /// Parses the post-`functions.` portion of a canonical envelope. Caller
    /// has already advanced past `<|start|>functions.`.
    private func parseFunctionsEnvelope(in tail: Substring, from index: String.Index)
        -> (call: StepToolCall, nextCursor: String.Index)?
    {
        guard let (name, nameEnd) = ToolCallParsingHelpers.extractIdentifier(in: tail, from: index),
              let messageRange = tail.range(of: Self.messageMarker, range: nameEnd..<tail.endIndex)
        else { return nil }

        var argsIndex = messageRange.upperBound
        argsIndex = ToolCallParsingHelpers.skipWhitespace(in: tail, from: argsIndex)
        guard argsIndex < tail.endIndex, tail[argsIndex] == "{" else { return nil }

        guard let (jsonText, endIndex) = ToolCallParsingHelpers.extractJSONBracedValue(
            in: tail, from: argsIndex)
        else { return nil }

        let args = ToolCallParsingHelpers.normalizeArgumentsJSONString(
            JSONUtilities.sanitizeJSONControlCharacters(jsonText))
        let call = StepToolCall(providerID: nil, name: name, argumentsJSON: args)
        let nextCursor = ToolCallParsingHelpers.advanceCursor(
            in: tail, from: endIndex, endMarker: Self.endMarker)
        return (call, nextCursor)
    }
}

// MARK: - Channel Envelope Parser (shared helper)

/// Parses a single channel-style envelope from `cursorAfterOpening` up to
/// `blockEnd` (exclusive). Shared between `ChannelMarkerStrategy` (called
/// after `<|channel|>`) and `StartMarkerStrategy`'s Path 2b (called after
/// `<|start|>` when content isn't `functions.NAME` or a role marker).
///
/// Recognised shapes (any opening marker — bounded by caller):
///   - `commentary|final to=NAME … <|message|>{JSON}`
///   - `commentary|final to="NAME" … <|message|>{JSON}` (quoted name)
///   - `commentary|final <|constrain|>NAME<|message|>{JSON}` (constrain-as-name fallback)
///   - `commentary|final to=NAME … {JSON}` (no `<|message|>`, plain `{` fallback)
///   - `commentary|final to=NAME <|message|>` (nothing after the marker → zero-arg `{}`)
///
/// The recipient is read from the HEADER only — the span before `<|message|>` — so body
/// text can never supply the tool name.
///
/// Returns nil when no tool name resolves, or when a name resolved but the body is
/// neither valid JSON nor empty.
nonisolated enum ChannelEnvelopeParser {
    static func parseEnvelope(
        in text: Substring, cursorAfterOpening: String.Index, blockEnd: String.Index
    ) -> (call: StepToolCall, nextStart: String.Index)? {
        // 0. Split header from body. The Harmony recipient (`to=NAME`) and the
        //    `<|constrain|>` hint both live in the HEADER — the span between the opening
        //    marker and `<|message|>`. Searching past it lets text inside the BODY supply
        //    the tool name, which stayed harmless only while both strategies below still
        //    required a `{`. The zero-argument arm added in step 2b removes that accident,
        //    so the search is bounded now: `<|channel|>final<|message|>… to=… ` prose is
        //    gpt-oss's single most common non-tool emission and must never mint a call.
        let messageRange = text.range(
            of: ChannelMarkerStrategy.messageMarker, range: cursorAfterOpening..<blockEnd)
        let headerEnd = messageRange?.lowerBound ?? blockEnd
        guard let (resolvedName, nameEnd) = resolveHeaderToolName(
            in: text, from: cursorAfterOpening, headerEnd: headerEnd) else {
            return nil
        }
        if let messageRange,
           let parsed = parseMessageBodyCall(
               in: text, messageRange: messageRange, blockEnd: blockEnd, resolvedName: resolvedName) {
            return parsed
        }
        return parseFallbackBraceCall(
            in: text, nameEnd: nameEnd, blockEnd: blockEnd, resolvedName: resolvedName)
    }

    private static func resolveHeaderToolName(
        in text: Substring, from cursorAfterOpening: String.Index, headerEnd: String.Index
    ) -> (name: String, nameEnd: String.Index)? {
        if let toRange = text.range(of: "to=", range: cursorAfterOpening..<headerEnd) {
            let nameSearchStart = ToolCallParsingHelpers.skipWhitespace(
                in: text, from: toRange.upperBound)
            if let (name, end) = ToolCallParsingHelpers.extractIdentifierOrQuoted(
                in: text, from: nameSearchStart) {
                return (name, end)
            }
        }
        guard let constrainRange = text.range(
            of: ChannelMarkerStrategy.constrainMarker, range: cursorAfterOpening..<headerEnd),
              let (candidate, end) = ToolCallParsingHelpers.extractIdentifier(
                  in: text, from: constrainRange.upperBound) else {
            return nil
        }
        let lowered = candidate.lowercased()
        guard !ChannelMarkerStrategy.isConstrainFormatKeyword(lowered),
              !ToolCallParsingHelpers.reservedChannelNames.contains(lowered) else {
            return nil
        }
        return (candidate, end)
    }

    private static func parseMessageBodyCall(
        in text: Substring,
        messageRange: Range<String.Index>,
        blockEnd: String.Index,
        resolvedName: String
    ) -> (call: StepToolCall, nextStart: String.Index)? {
        let jsonStart = ToolCallParsingHelpers.skipWhitespace(in: text, from: messageRange.upperBound)
        if jsonStart < text.endIndex, text[jsonStart] == "{",
           let (jsonText, endIndex) = ToolCallParsingHelpers.extractJSONBracedValue(
               in: text, from: jsonStart) {
            let (dispatchName, dispatchArgs) = ChannelMarkerStrategy.resolveDispatch(
                channelName: resolvedName, innerJSON: jsonText)
            return (StepToolCall(providerID: nil, name: dispatchName, argumentsJSON: dispatchArgs), endIndex)
        }
        if text[messageRange.upperBound..<blockEnd].allSatisfy(\.isWhitespace),
           !ToolCallParsingHelpers.reservedChannelNames.contains(resolvedName.lowercased()) {
            return (StepToolCall(providerID: nil, name: resolvedName, argumentsJSON: "{}"), blockEnd)
        }
        return nil
    }

    private static func parseFallbackBraceCall(
        in text: Substring,
        nameEnd: String.Index,
        blockEnd: String.Index,
        resolvedName: String
    ) -> (call: StepToolCall, nextStart: String.Index)? {
        let fallbackSearchStart = ToolCallParsingHelpers.skipWhitespace(
            in: text[nameEnd..<blockEnd], from: nameEnd)
        guard let firstBrace = text[fallbackSearchStart..<blockEnd].firstIndex(of: "{"),
              let (jsonText, endIndex) = ToolCallParsingHelpers.extractJSONBracedValue(
                  in: text, from: firstBrace) else {
            return nil
        }
        let (dispatchName, dispatchArgs) = ChannelMarkerStrategy.resolveDispatch(
            channelName: resolvedName, innerJSON: jsonText)
        return (StepToolCall(providerID: nil, name: dispatchName, argumentsJSON: dispatchArgs), endIndex)
    }
}

// MARK: - Channel Marker Strategy

/// Parses `<|channel|>` tool call formats:
/// - `<|channel|>commentary to=TOOL_NAME ...<|message|>{JSON}` (with optional quotes around TOOL_NAME)
/// - `<|channel|>final <|constrain|>TOOL_NAME<|message|>{JSON}` (tool name in constrain marker)
nonisolated struct ChannelMarkerStrategy: ToolCallParsingStrategy {
    static let channelMarker = "<|channel|>"
    static let messageMarker = "<|message|>"
    static let constrainMarker = "<|constrain|>"

    /// Format keywords that appear after `<|constrain|>` but are NOT tool names.
    private static let constrainFormatKeywords: Set<String> = [
        "json", "text", "markdown", "xml", "html", "yaml",
    ]

    static func isConstrainFormatKeyword(_ lowered: String) -> Bool {
        constrainFormatKeywords.contains(lowered)
    }

    fileprivate static var reservedChannelNames: Set<String> {
        ToolCallParsingHelpers.reservedChannelNames
    }

    func parse(from text: String, knownNames: Set<String>) -> [StepToolCall] {
        guard text.contains(Self.channelMarker) else { return [] }

        var results: [StepToolCall] = []
        var searchStart = text.startIndex
        let tail = Substring(text)

        while let channelRange = tail.range(
            of: Self.channelMarker, range: searchStart..<tail.endIndex)
        {
            let afterChannel = channelRange.upperBound

            // Determine the boundary for this channel block (next channel marker or end)
            let blockEnd =
                tail.range(of: Self.channelMarker, range: afterChannel..<tail.endIndex)?
                    .lowerBound ?? tail.endIndex

            if let envelope = ChannelEnvelopeParser.parseEnvelope(
                in: tail, cursorAfterOpening: afterChannel, blockEnd: blockEnd)
            {
                results.append(envelope.call)
                searchStart = envelope.nextStart
                continue
            }

            searchStart = afterChannel
        }

        return results
    }

    /// When the inner `<|message|>` JSON is a canonical tool-call envelope
    /// (`{"name":X,"arguments":{…}}`), the inner `name` reflects intent more
    /// reliably than the channel `to=` header — `arguments` being explicitly
    /// present signals "I'm calling tool X with these args", whereas `to=` is a
    /// routing header that some models populate from the *previously discussed*
    /// tool. Discriminator is the SHAPE of inner JSON, not just presence of
    /// `name`:
    /// - canonical envelope (`name` AND `arguments` both top-level) → inner name
    ///   wins, args are the unwrapped `arguments` sub-object
    /// - flat payload (`{"name":"X","content":"..."}`, e.g. real `create_artifact`
    ///   emission) → inner `name` is a parameter value, channel `to=` still wins,
    ///   the full JSON becomes the args
    ///
    /// The shape gate protects flat-payload tests (see
    /// `testChannelMarker_flatPayloadWithoutArguments_usesChannelName` and the
    /// `create_artifact` family) from regressing — without the gate, every
    /// `to=create_artifact <|message|>{"name":"X",…}` would dispatch as `X`.
    static func resolveDispatch(channelName: String, innerJSON: String) -> (
        name: String, argsJSON: String
    ) {
        if let envelope = canonicalEnvelope(in: innerJSON) {
            return (envelope.name, envelope.argsJSON)
        }
        let args = ToolCallParsingHelpers.normalizeArgumentsJSONString(
            JSONUtilities.sanitizeJSONControlCharacters(innerJSON))
        return (channelName, args)
    }

    /// Returns (innerName, serialised-arguments-object) iff `innerJSON` decodes to
    /// a dictionary with BOTH a non-empty string `name` AND a dictionary
    /// `arguments` at the top level. Reserved channel names (commentary, analysis,
    /// …) are rejected — same guard `parseToolCallFromJSON` uses, so a stray
    /// `{"name":"commentary","arguments":{}}` never resolves to a fake tool.
    /// Returns nil for any other shape (e.g. `arguments` as string or array,
    /// reserved name, missing `name`), signalling the caller to fall back to
    /// channel `to=` dispatch — pinned by the `argumentsAsString` /
    /// `argumentsAsArray` / `rejectsReservedInnerName` tests.
    private static func canonicalEnvelope(in innerJSON: String) -> (name: String, argsJSON: String)?
    {
        let sanitized = JSONUtilities.sanitizeJSONControlCharacters(innerJSON)
        // `data(using: .utf8)` on a Swift String is structurally non-failing
        // (Swift strings are valid Unicode by construction). The guard arm is
        // defensive — JSON parse failure is the only realistic miss.
        guard let data = sanitized.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        guard let name = dict["name"] as? String, !name.isEmpty,
              !ToolCallParsingHelpers.reservedChannelNames.contains(name.lowercased()),
              let argumentsObject = dict["arguments"] as? [String: Any]
        else { return nil }
        // `argumentsObject` came from `JSONSerialization.jsonObject` so
        // `stableJSONString` should always succeed. Defensive fallback returns
        // the raw inner JSON (envelope wrapper included) so downstream
        // `INVALID_ARGS` quotes the offending payload — beats silent `{}`
        // which would dispatch the right tool with no args and confuse the log.
        let argsJSON = ToolCallParsingHelpers.stableJSONString(from: argumentsObject) ?? innerJSON
        return (name, argsJSON)
    }
}

// MARK: - Composite Parser

nonisolated struct HarmonyToolCallParser: Sendable {
    static let callMarker = CallMarkerStrategy.callMarker
    static let endMarker = CallMarkerStrategy.endMarker
    static let startMarker = StartMarkerStrategy.startMarker
    static let channelMarker = ChannelMarkerStrategy.channelMarker

    /// Single source of truth for "this content contains a Harmony tool-call
    /// envelope opening." Used by the streamer to flip into `harmonyBuffer` mode, and as
    /// the gate that decides whether recovery belongs to this parser or to
    /// `BareToolCallSalvage` — a marker present means the model committed to a call and
    /// the failure can be NAMED; absent, intent itself is what's in question. Keep bare
    /// `<|start|>` here — the function-prefix variant is a subset and adding both would
    /// be redundant.
    static let harmonyMarkers: [String] = [callMarker, startMarker, channelMarker]

    /// Longest verbatim marker, in characters — one input to
    /// `StreamMarkerWindow.harmonyNeedleSpan`, which bounds how far back the
    /// per-delta detection must look for a marker split across deltas.
    static let maxMarkerLength = harmonyMarkers.map(\.count).max() ?? 0

    private let strategies: [ToolCallParsingStrategy]

    static func defaultStrategies() -> [ToolCallParsingStrategy] {
        [CallMarkerStrategy(), StartMarkerStrategy(), ChannelMarkerStrategy()]
    }

    init(strategies: [ToolCallParsingStrategy] = HarmonyToolCallParser.defaultStrategies()) {
        self.strategies = strategies
    }

    /// Every name a parser may resolve on one call: the app's own tools plus whatever the
    /// caller advertised. Spelled once here so the seams that hold a schema array — the
    /// step's streaming call, a finished reply, the bare salvage — cannot disagree.
    static func knownNames(advertising tools: [ToolSchema]) -> Set<String> {
        tools.isEmpty ? ToolNames.allNames : ToolNames.allNames.union(tools.lazy.map(\.name))
    }

    func extractAllToolCalls(
        from text: String, knownNames: Set<String> = ToolNames.allNames
    ) -> [StepToolCall] {
        var results: [StepToolCall] = []

        // Repair a mangled OPENING sentinel first — every strategy below is gated on an
        // exact `<|call|>` / `<|start|>` / `<|channel|>` substring, so a spliced
        // `<|tool_call>call|>` reaches none of them. Normalizing at the parser (not only
        // at the streaming detection point) is what covers the callers that parse a
        // finished body with no marker-detection pass of their own: `TeamGenerationService`
        // and `DelegatedSupervisorAnswerService`. Idempotent, and a no-op for text without
        // the alien token.
        let text = HarmonySentinelNormalizer.normalize(text, knownNames: knownNames)

        func key(for call: StepToolCall) -> String {
            call.name.lowercased() + "|" + call.argumentsJSON
        }

        for strategy in strategies {
            let calls = strategy.parse(from: text, knownNames: knownNames)
            guard !calls.isEmpty else { continue }
            if results.isEmpty {
                results = calls
            } else {
                let existing = Set(results.map(key))
                for call in calls where !existing.contains(key(for: call)) {
                    results.append(call)
                }
            }
        }

        return results
    }
}
