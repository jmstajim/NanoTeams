import Foundation

/// What — if anything — to say to the model after a FAILED tool call.
///
/// The sibling rule, from `ScratchpadNotePolicy` next door: an app-authored turn
/// is worth its cost only when it carries something the tool's own envelope does
/// not. There it reads "the app did something OTHER than the call implies"; here,
/// where the call simply failed, it reads **direction the envelope does not give**.
///
/// So this returns a DIRECTION and never a FACT. The fact is the envelope, and the
/// envelope is the SAME turn on the wire: since 2026-09-14 the direction is the tail of
/// the failed call's own `tool` turn — envelope, blank line, direction
/// (`LLMExecutionService.appendingDirection`) — where until then it was a `.user` turn
/// of its own. Byte-identical on the prompt-taught wires (they joined the two parts
/// with `\n\n` anyway); on the native wires one turn fewer, and the one that mattered:
/// a user turn makes the Qwen3.5 template drop every earlier think block, so on a
/// model whose cache cannot be trimmed each tool error cost a full re-prefill
/// (34 s at 42k tokens, MeditationApp task 113). Restating the envelope buys the
/// model nothing and costs context permanently, which is not free: a stock Ollama
/// window is ~4096 and overflow truncates from the HEAD, so waste here is paid for
/// in system prompt.
///
/// Every one of the nine arms used to open with the envelope's `message` verbatim,
/// and three of them added nothing else at all — `plan_required` paraphrased the
/// instruction the envelope had just given, `anchor_ambiguous` and the typed
/// `anchor_not_found` returned the envelope's message byte-for-byte. Those three
/// now return `nil`, and `cancelled` joined them for a different reason: not that
/// the direction restated the fact, but that no direction was TRUE (see its arm).
///
/// The reason recorded for copying — that synthesizing here would misreport
/// `MeetingToolExecutor`'s "in this meeting" scope as a role-level rejection —
/// defended an input that cannot arrive: the meeting executor feeds its rejections
/// into its own turn conversation and never reaches this decision, and the one
/// production caller (`processRegularToolResult`) hard-codes `scope: "for this
/// role"`. The scope distinction is real and still lives where it belongs, in the
/// envelope that the meeting turn does read.
///
/// **One function, where the sibling has two — because only one surface takes the
/// answer.** `ScratchpadNotePolicy` splits wire from feed because its surfaces
/// genuinely disagree about a SUCCESS. A failure has no such split to model: this
/// is steering, the model is its only reader, and the Supervisor reads the reason
/// off the failed call's own record — a tap on the card opens the full envelope in
/// `ActivityDetailWindow.toolCall`. So the call site persists the turn for replay
/// but leaves it unattributed, which is what keeps it out of the feed — see the
/// `feed-invisible-by-design:` note there.
///
/// An earlier version of this paragraph argued the opposite: that the direction is
/// "exactly the fact the tool card cannot carry", so the feed should show it too.
/// The premise is false and worth recording. Every arm that still emits is a
/// CONSTANT keyed on the error code (at most plus the tool name), and both the code
/// and the message ride the card's own result — so the row carried nothing
/// per-incident, and read as the same sentence twice. The arms that once did carry a
/// per-incident fact are precisely the three that now return `nil`. The 2026-08-15
/// sweep that attributed every app-authored `.user` turn was right about its own
/// class — a nudge with no card above it is the only record there is — and this site
/// is the exception it did not distinguish: its motivating case (31 of 40 `edit_file`
/// calls failing, with the Supervisor shown retries and no reasons) is now silent
/// here for a different reason, the typed diagnosis in the envelope.
///
/// That same constant-ness later retired the card's own INLINE reason line, which
/// had shipped in the commit that made this site silent. Putting the message under
/// every red arrow turned a role stuck on one rejection into a column of identical
/// paragraphs: screen space is spent per INCIDENT while the text is per CODE. The
/// reason is one tap away instead of always-on — `ToolCallItemView.resultIndicator`
/// carries that note. None of this file's reasoning moves with it: the argument
/// here is about the WIRE and the context the restatement occupies permanently.
///
/// `nonisolated` because the app target defaults types to `@MainActor`; everything
/// here is value-in/value-out.
nonisolated enum ToolErrorNotePolicy {

    /// The turn to append after `result`, or `nil` to append nothing.
    ///
    /// Reaches the model only. It is persisted with the rest of the conversation so a
    /// replay is not missing it, but carries no `sourceContext` and so never renders —
    /// see the type doc.
    ///
    /// `allowedToolNames` is the set the batch was authorized against: the two arms whose
    /// remedy is an escalation name the channel the role actually holds
    /// (`LoopRecoveryPolicy.escalationChannel`) or none. Until 2026-09-06 they said "ask
    /// the Supervisor" — to the Autovisor, which holds no `ask_supervisor`, and to a bash
    /// role that may not either — which is an instruction to write prose nobody reads.
    ///
    /// Versioned per CODE by `RuntimePromptRegistry`: one row per `ToolErrorCode` and one
    /// per executor code (`ToolUnavailabilityReason.errorCode`, `identical_write_loop`), so
    /// rewording any arm moves `runtimePromptVersion`. `RuntimePromptRegistryTests` pins
    /// that every `case "…"` literal below has its row.
    /// runtime-prompt
    ///
    /// - Parameter dynamicSchemas: tools that have no type in `ToolHandlerRegistry` — the MCP
    ///   tools this step advertised. Without them a failed MCP call gets no required-argument
    ///   list, which is the one thing this note buys over the envelope beside it.
    static func direction(
        for result: ToolExecutionResult,
        allowedToolNames: Set<String>,
        dynamicSchemas: [ToolSchema] = []
    ) -> String? {
        let escalation = LoopRecoveryPolicy.escalationChannel(in: allowedToolNames)
        let dict = JSONUtilities.parseJSONDictionary(result.outputJSON)
        let errorCode = extractErrorCode(from: dict)?.lowercased()

        if isSilentErrorCode(errorCode) {
            return nil
        }
        if let direction = policyOrAccessDirection(
            code: errorCode, dict: dict, toolName: result.toolName, escalation: escalation)
        {
            return direction
        }
        if errorCode == "anchor_ambiguous" || errorCode == "anchor_not_found" {
            return anchorDirection(code: errorCode, dict: dict, result: result)
        }
        return defaultDirection(dict: dict, result: result, dynamicSchemas: dynamicSchemas)
    }

    private static func extractErrorCode(from dict: [String: Any]?) -> String? {
        if let topLevel = dict?["error"] as? String { return topLevel }
        return (dict?["error"] as? [String: Any])?["code"] as? String
    }

    private static func isSilentErrorCode(_ code: String?) -> Bool {
        switch code {
        case "work_superseded",
             "mcp_tool_changed",
             "mcp_server_not_connected",
             "mcp_tools_being_reread",
             "plan_required",
             "questionnaire_required",
             "cancelled":
            return true
        default:
            return false
        }
    }

    private static func policyOrAccessDirection(
        code: String?,
        dict: [String: Any]?,
        toolName fallbackToolName: String,
        escalation: String?
    ) -> String? {
        let toolName = (dict?["tool"] as? String) ?? fallbackToolName
        switch code {
        case "unknown_tool":
            return "Do not retry '\(toolName)' under any spelling — no variant of a name "
                + "that is not a tool becomes one."
        case "tool_not_authorized":
            return "Do not retry '\(toolName)' — no wording of the call will issue it to you. "
                + "Whatever you wanted it to establish stays unknown, so carry it forward as "
                + "unknown rather than assuming a result."
        case "precondition_failed":
            return "Do not retry '\(toolName)' — the blocker is not your arguments, and no "
                + "rewording reaches it. Carry what it would have settled forward as unknown "
                + "rather than assuming a result.\(proceedSuffix(escalation))"
        case "identical_write_loop":
            return "Read the file's current state to verify whether the change is needed; "
                + "do not re-issue the same write."
        default:
            return availabilityOrGateDirection(code: code, dict: dict, escalation: escalation)
        }
    }

    private static func availabilityOrGateDirection(
        code: String?,
        dict: [String: Any]?,
        escalation: String?
    ) -> String? {
        switch code {
        case "mcp_server_needs_attention":
            return unavailableDirection(
                "the server needs a person to change its settings, and nothing in the call changes that.",
                escalation: escalation)
        case "mcp_server_unavailable":
            return unavailableDirection(
                "the server is not answering, and nothing in the call changes that.",
                escalation: escalation)
        case "approval_unavailable":
            return approvalUnavailableDirection(dict: dict)
        case "bash_denied", "mcp_denied", "mcp_judge_unavailable", "macos_denied", "macos_judge_unavailable":
            return gateDecisionDirection(code: code, escalation: escalation)
        default:
            return nil
        }
    }

    private static func proceedSuffix(_ escalation: String?) -> String {
        escalation.map { " If the step cannot proceed without it, call \($0)." } ?? ""
    }

    private static func unavailableDirection(_ reason: String, escalation: String?) -> String {
        "Do not retry — \(reason) Carry what it would have settled forward as unknown "
            + "rather than assuming a result.\(proceedSuffix(escalation))"
    }

    private static func approvalUnavailableDirection(dict: [String: Any]?) -> String {
        let message = ((dict?["error"] as? [String: Any])?["message"] as? String)
            ?? (dict?["message"] as? String)
            ?? ""
        let nextStep = message.localizedCaseInsensitiveContains("take a different step")
            ? "" : " Take a different step."
        return "Do not retry — no one in this run can approve it, and nothing you send "
            + "changes that.\(nextStep)"
    }

    private static func gateDecisionDirection(code: String?, escalation: String?) -> String {
        let channel = escalation.map { ", or call \($0)" } ?? ""
        switch code {
        case "bash_denied":
            return "Do not retry this command — the block is set by policy, not by your "
                + "arguments. Choose a different approach or use a read-only or "
                + "already-approved command\(channel)."
        case "mcp_denied":
            return "Do not retry this call — it was declined by policy, the Auto judge, or "
                + "Supervisor decision. Take a different step\(channel)."
        case "mcp_judge_unavailable":
            return "Do not retry this call — the Auto judge could not verify it, and re-sending "
                + "the call will not fix the judge. Take a different step\(channel)."
        case "macos_denied":
            return "Do not retry this macOS integration call — it is blocked by policy, allowlist, "
                + "or Supervisor decision. Take a different step\(channel)."
        default:
            return "Do not retry this macOS integration call — the Auto judge could not verify it, "
                + "and re-sending the call will not fix the judge. Take a different step\(channel)."
        }
    }

    private static func anchorDirection(
        code: String?, dict: [String: Any]?, result: ToolExecutionResult
    ) -> String? {
        switch code {
        case "anchor_ambiguous":
            let nestedMessage = nonEmptyString((dict?["error"] as? [String: Any])?["message"])
            guard nestedMessage == nil else { return nil }
            return "old_text matches multiple regions of the file — include more surrounding "
                + "lines in old_text to pinpoint one."
        case "anchor_not_found":
            return anchorNotFoundDirection(dict: dict, result: result)
        default:
            return nil
        }
    }

    private static func anchorNotFoundDirection(
        dict: [String: Any]?, result: ToolExecutionResult
    ) -> String? {
        let errorObject = dict?["error"] as? [String: Any]
        let details = errorObject?["details"] as? [String: Any]
        let envelopeMessage = nonEmptyString(errorObject?["message"])
        if nonEmptyString(details?["diagnosis"]) != nil, envelopeMessage != nil {
            return nil
        }
        let argsDict = JSONUtilities.parseJSONDictionary(result.argumentsJSON)
        let path = nonEmptyString(argsDict?["path"])
        let target = path.map { "'\($0)'" } ?? "the file"
        var guidance = "old_text not found in \(target). Check slash direction (`/` vs `\\`) and include a neighbouring line to anchor it. If you edited this file after reading it, your copy is stale — re-read the region first. Otherwise compare your old_text against the content you read and fix the transcription."
        if envelopeMessage == nil, let hint = nonEmptyString(details?["hint"]) {
            guidance += " " + hint
        }
        return guidance
    }

    private static func defaultDirection(
        dict: [String: Any]?,
        result: ToolExecutionResult,
        dynamicSchemas: [ToolSchema]
    ) -> String? {
        let code = (dict?["error"] as? [String: Any])?["code"] as? String
        let codePrefix = code.map { "[\($0)] " } ?? ""
        let directionText: String
        switch code {
        case "INVALID_ARGS":
            let hint = Self.requiredArgumentsHint(
                toolName: result.toolName, argumentsJSON: result.argumentsJSON,
                dynamicSchemas: dynamicSchemas)
            if hint.isEmpty, dict?["next"] is [String: Any] { return nil }
            directionText = "Fix the arguments and retry." + hint
        case let value? where value.hasSuffix("_TIMED_OUT") || value == "TIMEOUT":
            directionText = "This may be transient — retry once; if it fails again, choose a different approach."
        case let value? where value.hasSuffix("_DENIED") || value == "tool_not_authorized":
            directionText = "Do not retry this call — choose a different approach."
        default:
            if dict?["next"] is [String: Any] { return nil }
            directionText = "If the message indicates bad arguments, fix them and retry; otherwise choose a different approach."
        }
        return "Tool '\(result.toolName)': \(codePrefix)\(directionText)"
    }

    private static func nonEmptyString(_ raw: Any?) -> String? {
        (raw as? String).flatMap { $0.isEmpty ? nil : $0 }
    }

    /// " `edit_file` requires: new_text, old_text, path. Your call carried: new_text."
    /// — or "" when the tool has no schema here, declares nothing required, or every required
    /// key arrived (the defect is then inside a value, and the envelope names it).
    ///
    /// A runtime failure envelope, not schema text: it ships once, on the call that
    /// already failed, so the instruction budget that keeps `ToolSchema.description`
    /// lean does not apply. What it buys is the difference between one corrective
    /// round-trip and one per missing argument.
    static func requiredArgumentsHint(
        toolName: String, argumentsJSON: String, dynamicSchemas: [ToolSchema] = []
    ) -> String {
        // `nil` and `[]` mean the same thing here — a tool that declares nothing required —
        // and one guard says so. The pair `?? []` + `!isEmpty` left an autoclosure no test
        // could reach: `JSONSchema.object` defaults `required` to `nil`, but every schema in
        // the registry passes a list or omits the argument on an object with no properties,
        // so the nil arm is unreachable through `allSchemas` while being indistinguishable
        // from the empty one on the very next line.
        let known = ToolHandlerRegistry.allSchemas.first { $0.name == toolName }
            ?? dynamicSchemas.first { $0.name == toolName }
        guard let schema = known,
              let required = schema.parameters.required,
              !required.isEmpty
        else { return "" }

        var hint = " `\(toolName)` requires: \(required.sorted().joined(separator: ", "))."
        if let carried = JSONUtilities.parseJSONDictionary(argumentsJSON), !carried.isEmpty {
            // Every required key arrived: the defect is inside a VALUE — a `form` that is not
            // JSON, a `depth` out of range — and the envelope beside this note already names
            // it. Two identical lists would diagnose a missing argument the call does not have
            // (a note for the wrong failure is a false diagnosis — playbook R3.8.2; the form
            // repair of 2026-09-11 read "requires: form, headline. Your call carried: form,
            // headline." three times in a row).
            if required.allSatisfy({ carried[$0] != nil }) { return "" }
            hint += " Your call carried: \(carried.keys.sorted().joined(separator: ", "))."
        } else {
            hint += " Your call carried no arguments."
        }
        return hint
    }
}
