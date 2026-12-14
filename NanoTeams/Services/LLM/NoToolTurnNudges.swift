import Foundation

/// Every model-facing text `handleNoToolCalls` appends after a turn that called no tool.
///
/// They lived as inline literals inside the branch that emits them, which cost two things.
/// `RuntimePromptRegistry` could not carry them, so their bytes rode every provenance record
/// under a `runtimePromptVersion` that said nothing had changed — measured on 2026-09-08,
/// when seven of these texts were rewritten and the fingerprint did not move (REC.9). And
/// `Ratchet/NudgeTextPinTests` could only SOURCE-scan them: its value scan runs over builders,
/// so the five rules it enforces — anchored to the note, names only tools the role holds, no
/// politeness, no exception clause, names a channel or nothing — never read these strings.
///
/// Pure functions of (defect facts, `allowedToolNames`), house pattern: `LoopRecoveryPolicy`,
/// `ToolErrorNotePolicy`, `CompactionPolicy`. `nonisolated` because the app target defaults
/// types to `@MainActor`.
///
/// The cap ESCALATION questions are not here: they are addressed to the Supervisor (a human,
/// or `SupervisorAutoAnswerService`), not to the role, and they stay beside the branch that
/// raises them as `LLMExecutionService` statics.
nonisolated enum NoToolTurnNudges {

    /// `" (e.g. \"read_file\", \"search\")"` for the role's own tools, or `""`.
    private static func examplesClause(allowedToolNames: Set<String>) -> String {
        LLMExecutionService.toolNameExamples(allowedToolNames: allowedToolNames)
            .map { " (e.g. \($0))" } ?? ""
    }

    /// runtime-prompt
    static func reasoningChannel(
        namedCalls: [String], allowedToolNames: Set<String>, mode: ToolCallingMode = .promptTaught
    ) -> String {
        let named = namedCalls.filter(allowedToolNames.contains)
        let wrote = named.isEmpty
            ? ""
            : " You wrote a call to \(named.map { "`\($0)`" }.joined(separator: ", ")) there."
        // Anchored on the STATE, not on "your previous turn": the reasoning channel is
        // stripped from the history the model is resent, so a nudge that opens by naming
        // what the model wrote there points at a turn it cannot see. What it CAN verify is
        // that nothing ran.
        //
        // "as a single envelope on its own line" is the prompt-taught shape; under `.native`
        // the model's own syntax has no envelope the app can describe, so the sentence ends
        // at the channel and the clause names a tool instead of a form.
        let shape = mode == .native ? "." : ", as a single envelope on its own line."
        return """
        This step received no callable output — the tool call was written inside your \
        reasoning, where nothing can run it.\(wrote) Write the call in your reply instead \
        of your reasoning\(shape)\
        \(LLMExecutionService.callShapeClause(allowedToolNames: allowedToolNames, mode: mode))
        """
    }

    /// runtime-prompt
    static func thinkingDrift(thousandsOfCharacters: Int) -> String {
        // Same re-anchor as the reasoning-channel nudge: the reasoning it measures is not in
        // the history the model is resent.
        """
        This step received ~\(thousandsOfCharacters)k characters of internal reasoning \
        and no tool call — reasoning alone cannot read files, write files, or submit \
        artifacts. Take one concrete action now: call the tool that advances your next step.
        """
    }

    /// runtime-prompt
    static func missingToolName(allowedToolNames: Set<String>, mode: ToolCallingMode = .promptTaught) -> String {
        if mode == .native { return missingToolNameNative(allowedToolNames: allowedToolNames) }
        // Examples filtered to the role's schema — an illustration naming a tool it doesn't
        // have teaches a vocabulary the runtime rejects. The `name` slot of the envelope was
        // the one place that was NOT filtered: it came from schema-blind shape inference, so a
        // producing role in the planning phase could be shown `create_artifact`, which that
        // phase withholds (R3.3.5, R3.8.3).
        return """
        The turn immediately before this note carried a tool call whose JSON parsed \
        but was missing the top-level `name` field, so no tool was identified and \
        nothing ran. The top-level `name` is the tool id\(examplesClause(allowedToolNames: allowedToolNames)); a `name` inside \
        `arguments` is a tool parameter. Put the id at the top level, beside \
        `arguments`, and keep the arguments you already wrote.\
        \(LLMExecutionService.callShapeClause(allowedToolNames: allowedToolNames))
        """
    }

    /// runtime-prompt
    static func toolNameInsideArguments(allowedToolNames: Set<String>, mode: ToolCallingMode = .promptTaught) -> String {
        if mode == .native { return toolNameInsideArgumentsNative(allowedToolNames: allowedToolNames) }
        // The id the model wrote is deliberately NOT echoed: it names no registered tool, and
        // a nudge that repeats it teaches a vocabulary the runtime rejects (R3.8.3). The feed
        // card carries it for the human.
        return """
        The turn immediately before this note put the tool id inside `arguments`, \
        where it is read as a parameter, and the id it carried names no tool this \
        role can call — so nothing ran. The top-level `name` is the tool id\(examplesClause(allowedToolNames: allowedToolNames)). \
        Put the id at the top level, beside `arguments`.\
        \(LLMExecutionService.callShapeClause(allowedToolNames: allowedToolNames))
        """
    }

    /// runtime-prompt
    static func malformedJSON(
        defect: String, allowedToolNames: Set<String>, failingToolName: String? = nil, mode: ToolCallingMode = .promptTaught
    ) -> String {
        if mode == .native { return malformedJSONNative(defect: defect, allowedToolNames: allowedToolNames, failingToolName: failingToolName) }
        // Anchored to this note's own position, never to the reader's present: the note is
        // never retired, and "your previous turn" is false the moment one more turn follows it
        // (R3.8.4).
        //
        // "quoted verbatim in that turn" was an assertion about the wire, and the wire does not
        // always carry it: a step that re-enters with an empty `wireTranscript` rebuilds from
        // the display record. That rebuild now re-materializes the envelope
        // (`ConversationReplay`), but a nudge is never retired, so it must stay true on a wire
        // written before this change too.
        //
        // It prescribed "with the two closing braces before `<|end|>`" UNCONDITIONALLY until
        // 2026-09-08 — advice true for one failure shape and a false diagnosis for its
        // neighbours (R1.8.5, R3.8.2). `ornith-1.0-35b` transposed a quote, was told to add
        // closers it had already written, and repeated "missing closing brace" in its next
        // reasoning (CastleSurvivors task 5 run 0). The defect is named once, by the parser,
        // in `defect`; this sentence asks only for a whole envelope (R3.8.7).
        //
        // The tool is NAMED when its name survived the defect: a read-only batch is several
        // calls in one turn, and "the tool call" then picks out none of them. The illustration
        // below stays the generic envelope on purpose — `HarmonyCallExample` synthesises
        // placeholders from the schema, and for a parameter carrying a JSON DOCUMENT that is
        // `{}`, which would teach the model to send an empty one.
        let subject = failingToolName.map { "The call to `\($0)`" } ?? "The tool call"
        return "\(subject) in the turn immediately before this note had malformed JSON and could not be parsed (\(defect)). Re-emit it as one complete envelope: the whole call object between `<|call|>` and `<|end|>`.\(LLMExecutionService.callShapeClause(allowedToolNames: allowedToolNames))"
    }

    /// runtime-prompt
    static func noCallEnvelope(allowedToolNames: Set<String>, mode: ToolCallingMode = .promptTaught) -> String {
        if mode == .native { return noCallEnvelopeNative(allowedToolNames: allowedToolNames) }
        // Names the shape the model ACTUALLY emits: gpt-oss reaches for the channel form and
        // may never emit `<|call|>` in a whole pass, so a nudge teaching only the canonical
        // form describes a syntax the model isn't using while saying nothing about the one it
        // is.
        let both = HarmonyCallExample.toolAndArguments(preferring: allowedToolNames)
        let forms = both.map {
            """
             Either as \
            `<|channel|>commentary to=\($0.name)<|message|>\($0.argumentsJSON)` or as \
            `<|call|>{"name":"\($0.name)","arguments":\($0.argumentsJSON)}<|end|>`.
            """
        } ?? ""
        return """
        The turn immediately before this note opened a Harmony channel but never made a tool call — \
        there was no recipient and no JSON body to dispatch. Name the tool and give it \
        arguments.\(forms)
        """
    }

    /// runtime-prompt
    static func tokensOnly(
        allowedToolNames: Set<String> = [], mode: ToolCallingMode = .promptTaught
    ) -> String {
        if mode == .native { return tokensOnlyNative(allowedToolNames: allowedToolNames) }
        return "The turn immediately before this note contained only model-internal tokens "
            + "(<|...|>) and no usable tool call, so nothing ran. Emit a tool call."
            + LLMExecutionService.callShapeClause(allowedToolNames: allowedToolNames)
    }

    /// runtime-prompt
    static func planningSalvage(
        allowedToolNames: Set<String>, mode: ToolCallingMode = .promptTaught
    ) -> String {
        // Anchored to the note, not to "That" — re-read on every later request, a
        // demonstrative points at whatever turn is nearest (R3.8.4). And a real id from the
        // phase's narrowed schema, in the one phase where the model most needs to be shown
        // which ids survive.
        //
        // The last two sentences are the prompt-taught SHAPE — the sentinels the house format
        // wraps a call in. Under `.native` the text the model wrote was JSON in its reply
        // instead of a call in its own syntax, and the only true correction is "make the call,
        // do not describe it": naming `<|call|>` there would teach a format the provider's
        // parser never reads (task 90's whole defect, one nudge over).
        switch mode {
        case .native:
            return """
            The turn immediately before this note looked like a tool call written out as \
            text, so nothing ran and nothing was recorded. Make the call itself rather \
            than describing it.\
            \(LLMExecutionService.callShapeClause(allowedToolNames: allowedToolNames, mode: mode))
            """
        case .promptTaught:
            return """
            The turn immediately before this note looked like a tool call but did not \
            parse as one, so nothing ran and nothing was recorded. Emit it as a single \
            envelope on its own line.\
            \(LLMExecutionService.callShapeClause(allowedToolNames: allowedToolNames))
            Nothing before the `<|call|>` and nothing after the `<|end|>`.
            """
        }
    }

    /// runtime-prompt
    ///
    /// The native twin of `malformedJSON`: the SERVER'S parser refused the model's call, and
    /// the server's own sentence is the only diagnosis there is — the app never saw the
    /// bytes (they stayed inside the provider's parser). Quoted for that reason, and only
    /// that reason; the model's own attempt is never quoted back (R3.8.3).
    static func nativeCallRejected(reason: String, allowedToolNames: Set<String>) -> String {
        let trimmed = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        let diagnosis = trimmed.isEmpty ? "" : " The server reported: \(trimmed)."
        return "The turn immediately before this note made a tool call the server could not "
            + "parse, so nothing ran and nothing was recorded.\(diagnosis) Make the call again "
            + "as one complete call with every argument inside it."
            + LLMExecutionService.callShapeClause(allowedToolNames: allowedToolNames, mode: .native)
    }

    /// runtime-prompt
    ///
    /// The server stopped the turn at its output ceiling before a call was made. Says the
    /// FACT and the one action — decide, then call — without naming a length, a token count
    /// or the reasoning that filled the budget: the model cannot see its own reasoning in the
    /// resent history, and a number would be an anchor for the wrong thing.
    static func outputTruncated(allowedToolNames: Set<String>, mode: ToolCallingMode) -> String {
        "The turn immediately before this note was cut off at the output limit before it "
            + "called any tool, so nothing ran. Decide in one step and make the call at once."
            + LLMExecutionService.callShapeClause(allowedToolNames: allowedToolNames, mode: mode)
    }

    /// runtime-prompt
    static func planRecorded() -> String {
        "Plan recorded from your text response. The implementation phase starts on your next turn with your full toolset."
    }

    /// runtime-prompt
    static func unrecognisedSentinel(sentinel: String, allowedToolNames: Set<String>, mode: ToolCallingMode = .promptTaught) -> String {
        if mode == .native { return unrecognisedSentinelNative(sentinel: sentinel, allowedToolNames: allowedToolNames) }
        // Names the form by OUR literal rather than quoting the model's bytes: a nudge is never
        // retired, so a quoted attempt rides the prefix of every later request and re-seeds the
        // loop it was meant to break (R3.8.3, R3.8.4).
        return """
        The turn immediately before this note opened a tool call with `\(sentinel)`, \
        which is not the call sentinel — so nothing ran and nothing was recorded. The \
        sentinel is `<|call|>`, closing `>` included, with the payload's `{` next.\
        \(LLMExecutionService.callShapeClause(allowedToolNames: allowedToolNames))
        Nothing before the `<|call|>` and nothing after the `<|end|>`.
        """
    }

    /// runtime-prompt
    ///
    /// Named `create_artifact` unconditionally until 2026-09-08. The branch that raises it
    /// only fires for a producing role, which holds the tool in practice — but "in practice"
    /// is what Rule 2 exists to stop being the argument, and this text was invisible to its
    /// value scan while it was an inline literal. A role without the tool now gets the
    /// instruction with no id, which Rule 5 allows and `tool_not_authorized` ping-pong does not.
    static func revisionArtifacts(
        allowedToolNames: Set<String>, mode: ToolCallingMode = .promptTaught
    ) -> String {
        let hasCreateArtifact = allowedToolNames.contains(ToolNames.createArtifact)
        let base = hasCreateArtifact
            ? "Address the supervisor's feedback and submit updated artifacts via create_artifact."
            : "Address the supervisor's feedback and submit the updated deliverables."
        let shapeTools: Set<String> = hasCreateArtifact ? [ToolNames.createArtifact] : allowedToolNames
        let shape = mode == .promptTaught
            ? LLMExecutionService.callShapeClause(allowedToolNames: shapeTools, mode: .promptTaught)
            : ""
        return base + shape
    }

    // MARK: - Native-mode nudge builders (no Harmony syntax)

    private static func missingToolNameNative(allowedToolNames: Set<String>) -> String {
        "The turn immediately before this note wrote a tool-call JSON object as text without a "
            + "tool name, so nothing ran and nothing was recorded. Make a native tool call"
            + "\(examplesClause(allowedToolNames: allowedToolNames)) instead of writing call syntax as text."
            + LLMExecutionService.callShapeClause(allowedToolNames: allowedToolNames, mode: .native)
    }

    private static func toolNameInsideArgumentsNative(allowedToolNames: Set<String>) -> String {
        "The turn immediately before this note wrote a tool-call JSON object as text with an "
            + "unrecognised tool name inside `arguments`, so nothing ran and nothing was recorded. "
            + "Make a native tool call\(examplesClause(allowedToolNames: allowedToolNames)) instead "
            + "of writing call syntax as text."
            + LLMExecutionService.callShapeClause(allowedToolNames: allowedToolNames, mode: .native)
    }

    private static func malformedJSONNative(
        defect: String, allowedToolNames: Set<String>, failingToolName: String?
    ) -> String {
        let subject = failingToolName.map { "The call to `\($0)`" } ?? "The tool call"
        return "\(subject) in the turn immediately before this note was written as text with "
            + "malformed JSON (\(defect)), so nothing ran and nothing was recorded. Make a native "
            + "tool call instead of writing call syntax as text."
            + LLMExecutionService.callShapeClause(allowedToolNames: allowedToolNames, mode: .native)
    }

    private static func noCallEnvelopeNative(allowedToolNames: Set<String>) -> String {
        "The turn immediately before this note wrote tool-call framing as text without calling a "
            + "tool, so nothing ran and nothing was recorded. Make a native tool call instead of "
            + "writing call syntax as text."
            + LLMExecutionService.callShapeClause(allowedToolNames: allowedToolNames, mode: .native)
    }

    private static func unrecognisedSentinelNative(
        sentinel: String, allowedToolNames: Set<String>
    ) -> String {
        return "The turn immediately before this note wrote tool-call text beginning with `\(sentinel)`, "
            + "so nothing ran and nothing was recorded. Make a native tool call instead of writing "
            + "call syntax as text."
            + LLMExecutionService.callShapeClause(allowedToolNames: allowedToolNames, mode: .native)
    }

    private static func tokensOnlyNative(allowedToolNames: Set<String>) -> String {
        "The turn immediately before this note contained only model-internal tokens and no "
            + "usable tool call, so nothing ran. Make a native tool call."
            + LLMExecutionService.callShapeClause(allowedToolNames: allowedToolNames, mode: .native)
    }
}
