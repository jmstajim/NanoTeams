import Foundation

// MARK: - Response Envelope Types (Private)

nonisolated private struct SuccessEnvelope<D: Encodable>: Encodable {
    var ok: Bool
    var data: D
    var error: ToolError?
    var next: NextHint?
    var meta: ToolResultMeta
}

nonisolated private struct ErrorEnvelope: Encodable {
    var ok: Bool
    var data: String?
    var error: ToolError
    var next: NextHint?
    var meta: ToolResultMeta
}

// MARK: - Response Envelope Helpers

nonisolated func makeSuccessEnvelope<T: Encodable>(
    data: T,
    next: NextHint? = nil,
    meta: ToolResultMeta = ToolResultMeta()
) -> String {
    let envelope = SuccessEnvelope(
        ok: true,
        data: data,
        error: nil,
        next: next,
        meta: meta
    )

    return encodeToJSON(envelope)
}

nonisolated func makeErrorEnvelope(
    code: ToolErrorCode,
    message: String,
    details: [String: String]? = nil,
    next: NextHint? = nil,
    meta: ToolResultMeta = ToolResultMeta()
) -> String {
    let envelope = ErrorEnvelope(
        ok: false,
        data: nil,
        error: ToolError(code: code.rawValue, message: message, details: details),
        next: next,
        meta: meta
    )

    return encodeToJSON(envelope)
}

nonisolated func makeSuccessResult(
    toolName: String,
    args: [String: Any],
    data: some Encodable,
    next: NextHint? = nil,
    meta: ToolResultMeta = ToolResultMeta()
) -> ToolExecutionResult {
    ToolExecutionResult(
        toolName: toolName,
        argumentsJSON: encodeArgsToJSON(args),
        outputJSON: makeSuccessEnvelope(data: data, next: next, meta: meta),
        isError: false
    )
}

nonisolated func makeErrorResult(
    toolName: String,
    args: [String: Any],
    code: ToolErrorCode,
    message: String,
    details: [String: String]? = nil,
    next: NextHint? = nil,
    meta: ToolResultMeta = ToolResultMeta()
) -> ToolExecutionResult {
    ToolExecutionResult(
        toolName: toolName,
        argumentsJSON: encodeArgsToJSON(args),
        outputJSON: makeErrorEnvelope(code: code, message: message, details: details, next: next, meta: meta),
        isError: true
    )
}

// MARK: - Executor-shape error envelope

/// The EXECUTOR's error envelope: the code as a TOP-LEVEL string beside a top-level
/// message, plus whatever extra string fields the case carries.
///
/// A second shape next to `makeErrorEnvelope`'s nested one, and deliberately so —
/// `ToolErrorNotePolicy.direction` switches on this literal to reach the four bespoke
/// arms (`tool_not_authorized`, `precondition_failed`, `plan_required`,
/// `identical_write_loop`), each of which says something the generic "fix the arguments
/// and retry" would contradict. What was NOT deliberate is that four sites built it four
/// ways: two through `JSONSerialization`, two by concatenating strings.
///
/// The concatenated pair is why this exists. `makeUnavailableToolResult` escaped its
/// message but not its tool name; `makeIdenticalWriteLoopResult` escaped NOTHING while
/// interpolating a `path` that comes straight from the model's arguments — so
/// `write_file` with a `"` in the path handed the model malformed JSON as the answer to
/// a call it needed to correct.
///
/// Encoded through `JSONCoderFactory.makeWireEncoder()` — the same encoder
/// `makeErrorEnvelope` uses, and NOT `JSONSerialization`, which the two
/// already-serialized siblings reached for. `JSONSerialization` escapes forward
/// slashes, and that is a measured defect rather than a cosmetic one: the wire
/// encoder's own doc records small models transcribing `\/` out of a tool result into
/// their `edit_file` anchors, which then never match — an unbreakable edit→re-read
/// loop. `identical_write_loop` puts a PATH in this envelope, so it is exactly the
/// shape that incident describes.
///
/// Total by contract, like `encodeArgsToJSON` next door and for the same reason: this is
/// an ERROR path, so the values are least trustworthy exactly here.
nonisolated func makeExecutorErrorEnvelope(
    error: String,
    message: String,
    extra: [String: String] = [:]
) -> String {
    var payload = extra
    payload["error"] = error
    payload["message"] = message
    guard let data = try? JSONCoderFactory.makeWireEncoder().encode(payload),
          let str = String(data: data, encoding: .utf8)
    else {
        // Every field dropped but the discriminator, which is the one the policy reads.
        return #"{"error":"\#(error)"}"#
    }
    return str
}

// MARK: - Tool-not-authorized (config flavour)

/// Emits the executor-compatible `tool_not_authorized` envelope from a handler.
/// Use when a tool is wired into a role's schema but the runtime determines it
/// shouldn't be (e.g. `create_artifact` for a role with no declared deliverables).
///
/// Why this shape (not `makeErrorResult(code: .commandFailed, …)`):
/// `ToolErrorNotePolicy` switches on the top-level
/// `error` literal and routes `tool_not_authorized` into the bespoke "don't
/// retry" branch. The handler-shape envelope (`{"error":{"code":"COMMAND_FAILED",
/// …}}`) lands in the default branch, which tells the model to fix its arguments
/// and retry — a loop trap when args aren't the cause.
nonisolated func makeToolNotAuthorizedConfigResult(
    toolName: String,
    args: [String: Any],
    message: String
) -> ToolExecutionResult {
    return ToolExecutionResult(
        toolName: toolName,
        argumentsJSON: encodeArgsToJSON(args),
        outputJSON: makeExecutorErrorEnvelope(
            error: "tool_not_authorized", message: message, extra: ["tool": toolName]),
        isError: true
    )
}

// MARK: - Plan-required (argument flavour)

/// Emits the executor-compatible `plan_required` envelope from a HANDLER — for the case where
/// the TOOL is authorized this iteration but one ARGUMENT is not, which the name-keyed
/// authorization layer in `+ToolExecution` structurally cannot express.
///
/// Sole caller today: `bash` with `run_in_background: true` during a role's planning phase.
///
/// Same shape and same reason as `makeToolNotAuthorizedConfigResult` above:
/// `ToolErrorNotePolicy` switches on the TOP-LEVEL `error` literal, and only this shape
/// reaches its `plan_required` arm — the one arm that appends NOTHING, precisely because
/// this envelope's own message already says "record your plan, then call it again". That
/// silence is the point: the message is the only place in the codebase telling a model to
/// repeat an identical call, and anything appended after it competes with it. A
/// `makeErrorResult(code:)` envelope is
/// `{"error":{"code":…}}` and lands in the default branch, which tells the model to correct
/// arguments that are in fact correct — a loop trap.
///
/// No new `ToolErrorCode` case: `plan_required` is an executor-level literal (it has no
/// `ToolErrorCode` today either), and minting one would create two spellings of one condition.
nonisolated func makePlanRequiredResult(
    toolName: String,
    args: [String: Any],
    message: String
) -> ToolExecutionResult {
    return ToolExecutionResult(
        toolName: toolName,
        argumentsJSON: encodeArgsToJSON(args),
        outputJSON: makeExecutorErrorEnvelope(
            error: "plan_required", message: message, extra: ["tool": toolName]),
        isError: true
    )
}

// MARK: - Cancellation Result

/// The one wording for "this call did not produce a result because the run stopped".
/// Impersonal by construction: the reader is the model, and no party to the run
/// refused anything — see the approval-gate overload below for what that fixes.
nonisolated private let cancelledEnvelopeMessage =
    "Tool call cancelled by user (run paused or interrupted)."

/// Unified `cancelled` envelope. Three callers converge here so downstream
/// classifiers see one wire shape regardless of which layer cancelled:
/// - `ToolRuntime.executeAll` emits one per call in a pre/mid-cancelled batch.
/// - `ToolErrorHandler.execute` rethrows `ProcessRunnerError.cancelled` into
///   this envelope so a SIGTERMed `xcodebuild` looks identical to a Supervisor
///   pause arriving between two `list_files` calls.
/// - the `bash` / computer-use approval gates, via the `StepToolCall` overload
///   below, when a held approval is abandoned rather than answered.
nonisolated func makeCancelledResult(
    toolName: String,
    argumentsJSON: String,
    providerID: String? = nil
) -> ToolExecutionResult {
    ToolExecutionResult(
        providerID: providerID,
        toolName: toolName,
        argumentsJSON: argumentsJSON,
        outputJSON: makeErrorEnvelope(code: .cancelled, message: cancelledEnvelopeMessage),
        isError: true
    )
}

/// The pre-execution overload: a call the approval gates intercepted before it ran,
/// when the hold was ABANDONED (Pause / work-folder switch / teardown) rather than
/// answered. Routes through `ToolExecutionResult.synthetic(for:)` — the single source
/// of truth for threading a call's `providerID`, so the wire `tool_call_id` resolves
/// and the model never sees an orphaned tool call.
///
/// Shares `cancelledEnvelopeMessage` with the overload above deliberately: a paused
/// batch already emits that sentence for the calls after the held one, and two
/// spellings of one condition is the defect `ToolErrorCode.cancelled` exists to avoid.
nonisolated func makeCancelledResult(for call: StepToolCall) -> ToolExecutionResult {
    ToolExecutionResult.synthetic(
        for: call,
        outputJSON: makeErrorEnvelope(code: .cancelled, message: cancelledEnvelopeMessage),
        isError: true)
}

// MARK: - Supervisor Question Result

nonisolated func makeSupervisorQuestionResult(
    toolName: String,
    args: [String: Any],
    question: String
) -> ToolExecutionResult {
    return ToolExecutionResult(
        toolName: toolName,
        argumentsJSON: encodeArgsToJSON(args),
        outputJSON: makeSuccessEnvelope(
            data: AskSupervisorData(question: question, status: "pending")
        ),
        isError: false,
        signal: .supervisorQuestion(question)
    )
}

/// The `ask_supervisor_form` twin of `makeSupervisorQuestionResult`.
///
/// The pending envelope reports the HEADLINE and the question count, not the whole form: the
/// model just wrote the form, and echoing it back doubles the largest payload of the turn on
/// a wire that is resent whole on every request.
nonisolated func makeSupervisorFormResult(
    toolName: String,
    args: [String: Any],
    inquiry: SupervisorInquiry,
    droppedQuestions: Int = 0,
    repairs: [String] = []
) -> ToolExecutionResult {
    // A dropped question is the one failure the model cannot see: it believes it asked, and
    // no answer will ever come back for it. Per-element tolerance is still right — nine good
    // questions are worth nine — but it has to be reported, not merely survived.
    //
    // `repairs` are the same kind of fact: what the runtime READ that the model did not
    // write — typographic quotes taken as JSON quotes, a surplus closer ignored, a marker
    // stripped off a label (`SupervisorFormTextRepair`, `SupervisorInquiryLabelRepair`).
    // Every rewrite is reported (playbook REC.5); they ride ahead of the dropped-question
    // line because they describe the text the count was taken over.
    var warnings = repairs
    if droppedQuestions > 0 {
        warnings.append("\(droppedQuestions) question(s) were malformed and are not being asked. "
            + "Each needs a `prompt` and a `kind`; a choice also needs `options`.")
    }
    return ToolExecutionResult(
        toolName: toolName,
        argumentsJSON: encodeArgsToJSON(args),
        outputJSON: makeSuccessEnvelope(
            data: AskSupervisorFormData(
                headline: inquiry.headline,
                questions: inquiry.questions.count,
                status: "pending"),
            meta: ToolResultMeta(warnings: warnings)
        ),
        isError: false,
        signal: .supervisorForm(headline: inquiry.headline, inquiry: inquiry)
    )
}

// MARK: - Synthetic results (built without executing the tool)

nonisolated extension ToolExecutionResult {
    /// Builds a synthetic result for a tool call that was NOT executed, carrying
    /// the call's `providerID` so the wire `tool_call_id` resolves and the model
    /// never sees an orphaned tool call (which causes HTTP 400 / token growth).
    ///
    /// Single source of truth for the providerID-threading footgun: the bash
    /// gate (`gateBashCalls`) and any future pre-execution synthesizer must build
    /// results through here rather than re-deriving the `providerID ?? UUID()`
    /// fallback inline. Mirrors the construction already used by
    /// `makeUnavailableToolResult` / `makeIdenticalWriteLoopResult`.
    static func synthetic(
        for call: StepToolCall,
        outputJSON: String,
        isError: Bool,
        signal: ToolSignal? = nil
    ) -> ToolExecutionResult {
        ToolExecutionResult(
            providerID: call.providerID ?? UUID().uuidString,
            toolName: call.name,
            argumentsJSON: call.argumentsJSON,
            outputJSON: outputJSON,
            isError: isError,
            signal: signal
        )
    }

    /// The reader-side twin of `makeCancelledResult`: true when this result IS the unified
    /// `cancelled` envelope (nested `error.code == "cancelled"`), whichever of its three
    /// callers built it. Consumers that must treat a cancellation differently from a refusal
    /// — the approval-gate logging seam, which mirrors refusals into both per-run logs but,
    /// like `ToolRuntime`, never logs a cancellation — read this instead of re-parsing the
    /// envelope themselves. The executor's top-level-string shape (`"error":"…"`) is never a
    /// cancellation; non-envelope output is never one either.
    var isCancellationEnvelope: Bool {
        guard let dict = JSONUtilities.parseJSONDictionary(outputJSON),
              let error = dict["error"] as? [String: Any],
              let code = error["code"] as? String
        else { return false }
        return code == ToolErrorCode.cancelled.rawValue
    }
}

// MARK: - JSON Helpers

/// `json` — a tool result envelope — with `notes` appended to its `meta.warnings`: the ONE way
/// a layer outside the handler tells the model about something it did to the call (REC.5),
/// whatever the handler built. `json` unchanged when there is nothing to add or it is not a
/// JSON object; an envelope without `meta` gets one. Re-encoded key-sorted with slashes
/// unescaped, the wire encoder's own two choices, so a note costs no change of spelling
/// anywhere else in the envelope.
nonisolated func appendingWarnings(_ notes: [String], toEnvelope json: String) -> String {
    guard !notes.isEmpty, let data = json.data(using: .utf8),
          var envelope = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    else { return json }
    var meta = envelope["meta"] as? [String: Any] ?? ["truncated": false]
    meta["warnings"] = (meta["warnings"] as? [String] ?? []) + notes
    envelope["meta"] = meta
    guard JSONSerialization.isValidJSONObject(envelope),
          let encoded = try? JSONSerialization.data(
              withJSONObject: envelope, options: [.sortedKeys, .withoutEscapingSlashes]),
          let text = String(data: encoded, encoding: .utf8)
    else { return json }
    return text
}

/// The `meta.warnings` of a tool envelope — empty when it carries none or is not an envelope.
/// A non-empty list always spells `"warnings":["` (both encoders are compact), and the large
/// envelopes — a file read, a build log — usually carry none, so those skip the parse.
nonisolated func metaWarnings(in json: String) -> [String] {
    guard json.contains(#""warnings":[""#), let data = json.data(using: .utf8),
          let envelope = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
          let meta = envelope["meta"] as? [String: Any]
    else { return [] }
    return meta["warnings"] as? [String] ?? []
}

/// The sentence an error envelope gives for its failure, whichever of the three error shapes
/// built it: `error.message` (`makeErrorEnvelope`), the top-level `message` beside a string
/// `error` code (`makeExecutorErrorEnvelope` — `identical_write_loop`, `tool_not_found`, …), or
/// the `error` string itself (the collaboration reply). `nil` for a success, a non-envelope, or
/// an error that says nothing.
///
/// Read by the Supervisor auto-answerer's record of a role's calls: "returned an error" alone
/// made a refused repeat of a write look like a failed write, and the answerer ordered retries
/// of a file that already held its content (Splash run pt7, 2026-11-30).
nonisolated func envelopeErrorText(in json: String) -> String? {
    guard let data = json.data(using: .utf8),
          let envelope = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
          envelope["ok"] as? Bool != true
    else { return nil }
    let text: String?
    if let error = envelope["error"] as? [String: Any] {
        text = error["message"] as? String
    } else if let message = envelope["message"] as? String {
        text = message
    } else {
        text = envelope["error"] as? String
    }
    guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty
    else { return nil }
    return trimmed
}

/// `rebuilt` — an envelope built AFTER the handler ran, by a finalizer that replaces the
/// handler's (an exploratory search, a computer-use action, a collaboration reply, the answer
/// to a parked question) — carrying the `meta.warnings` of `original`, the handler's envelope.
/// Without it every warning the handler or the runtime put there — an argument renamed or
/// ignored (`ToolArgumentVocabulary`), a form's repair — was replaced along with the
/// placeholder and never reached the model. A warning `rebuilt` already carries is not added
/// twice.
nonisolated func carryingWarnings(from original: String, into rebuilt: String) -> String {
    let already = Set(metaWarnings(in: rebuilt))
    return appendingWarnings(metaWarnings(in: original).filter { !already.contains($0) }, toEnvelope: rebuilt)
}

nonisolated private func encodeToJSON<T: Encodable>(_ value: T) -> String {
    let encoder = JSONCoderFactory.makeWireEncoder()
    guard let data = try? encoder.encode(value),
          let str = String(data: data, encoding: .utf8)
    else {
        return "{}"
    }
    return str
}

/// Renders a tool call's arguments for the envelope. Total by contract — every failure
/// answers `"{}"`.
///
/// The `isValidJSONObject` guard is what makes that contract true, and it is not
/// belt-and-braces: `data(withJSONObject:)` RAISES an ObjC `NSInvalidArgumentException` for a
/// value JSON cannot express (NaN/infinity, a non-string key, a `Date`), and `try?` catches
/// Swift errors, not ObjC exceptions — so without it this helper terminates the process
/// (measured against Foundation, 2026-08-08). It is called on every tool ERROR path, i.e.
/// precisely where the arguments are least trustworthy, and the surrounding `guard/else`
/// shape advertises a safety it did not have. `stableJSONString` already guards this way.
nonisolated func encodeArgsToJSON(_ args: [String: Any]) -> String {
    guard JSONSerialization.isValidJSONObject(args),
          let data = try? JSONSerialization.data(
              withJSONObject: args, options: [.sortedKeys, .withoutEscapingSlashes]),
          let str = String(data: data, encoding: .utf8)
    else {
        return "{}"
    }
    return str
}
