import Foundation

// MARK: - Reentrant Envelope Unwrap

/// Unwraps self-referential tool call envelopes.
///
/// When the Harmony parser already extracted a tool name, some models still
/// emit the full envelope at the args level:
/// `{"name": "<toolName>", "arguments": {...real args...}}`.
/// A handler dispatched for `<toolName>` would then take the literal `name`
/// key as a user-supplied argument — without this guard, `create_artifact`
/// could be invoked with the literal artifact name "create_artifact".
///
/// If outer `name` (a String) equals `expectedToolName` AND `arguments`
/// (if present) is a dict, return the inner dict. Extra outer keys are
/// tolerated — the outer envelope is malformed anyway.
///
/// Otherwise return `args` unchanged. Applied once per call at the
/// ToolRuntime dispatch boundary before the per-handler `handle(...)`.
nonisolated func unwrapReentrantEnvelope(_ args: [String: Any], expectedToolName: String) -> [String: Any] {
    guard let outerName = args["name"] as? String,
          let inner = args["arguments"] as? [String: Any]
    else {
        return args
    }
    // Canonicalize both sides — the outer `name` often mirrors the LLM's
    // raw emission (`functions.create_artifact`, `repo_browser.read_file`),
    // while `expectedToolName` is the dispatched canonical name. A strict
    // `==` would miss the prefixed form and pass the outer envelope through.
    let outerCanonical = ToolRegistry.resolveToolName(outerName)
    let expectedCanonical = ToolRegistry.resolveToolName(expectedToolName)
    guard outerCanonical == expectedCanonical else { return args }
    return inner
}

// MARK: - Argument Extraction Helpers

/// A required string, with the same present-but-mistyped DIAGNOSIS `requiredInt`
/// has had since it was written.
///
/// The bare `as? String` this replaced answered "was a String there", not "was
/// the key there", so every non-String value reported the argument ABSENT:
/// `{"content": 42}` came back as "Missing required argument: content" and sent
/// the model hunting for an omission it had not made. Two different repairs,
/// one sentence.
///
/// Diagnosis only — deliberately NOT coercion, which is where this differs from
/// `coerceInt`'s tolerance one screen down. A quoted number is unambiguous: the
/// model typed a number and JSON quoted it, so `"501"` can only have meant 501.
/// The reverse has no such reading. `{"path": 123}` coerced to `"123"` INVENTS a
/// filename and returns `FILE_NOT_FOUND` for a file nobody named — trading an
/// accurate type error for a wrong fact one layer down, which is the defect this
/// function is being fixed for, not a fix for it. (Pinned by
/// `ToolsEnvelopeTests.testRequiredStringWrongType`.)
nonisolated func requiredString(_ args: [String: Any], _ key: String) throws -> String {
    if let value = args[key] as? String { return value }
    // Present and non-null decides between the two repairs BEFORE the
    // `__raw_input__` fallback, which exists for the case where the key is
    // absent entirely (the model sent a bare string instead of a JSON object).
    // JSON `null` counts as absent, matching `requiredInt`.
    if let value = args[key], !(value is NSNull) {
        throw ToolArgumentError.invalidValue(
            key: key,
            detail: "must be a string; received \(ToolArgumentError.jsonTypeName(of: value))")
    }
    // Fallback: LLM passed a plain string instead of a JSON object
    if let raw = args[ToolRuntime.rawInputKey] as? String {
        // Try to parse as JSON and extract the requested key
        if let data = raw.data(using: .utf8),
           let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let value = parsed[key] as? String {
            return value
        }
        return raw
    }
    throw ToolArgumentError.missingRequired(key)
}

/// A required string that must be one of `Verb.allCases` — the `enum:` the `Args:` line shows
/// the model — matched after trimming and lowercasing, so `"Push"` and `" PUSH "` reach the
/// `push` arm. Returns the VERB, not the string: the caller's `switch` is then exhaustive over
/// the same enum the schema advertises, and there is no "invalid action" arm after the guard
/// — that arm was unreachable by construction and read as untested code until 2026-09-06.
/// The one seam for every verb-dispatching tool: `bash_output` and the Autovisor verbs
/// lowercased and the two git dispatchers did not, in the same registry for the same
/// argument name (R3.3.4).
nonisolated func requiredEnum<Verb: RawRepresentable & CaseIterable>(
    _ args: [String: Any], _ key: String, as _: Verb.Type
) throws -> Verb where Verb.RawValue == String {
    let raw = try requiredString(args, key)
    let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard let verb = Verb(rawValue: normalized) else {
        throw ToolArgumentError.invalidValue(
            key: key,
            detail: "must be one of: \(Verb.allCases.map(\.rawValue).joined(separator: ", ")); received '\(raw)'")
    }
    return verb
}

/// `nil` when the argument was not supplied; an `invalidArgs` envelope naming the actions it
/// belongs to otherwise. An argument accepted and ignored is the mirror of advertise-then-
/// reject: the call reports `ok:true` for something other than what it asked (R3.5.2). Says
/// which verb to use rather than only which one not to, so the correction is a single edit
/// — the shape `git_checkout`'s own `from`-rejection settled on, hoisted here on 2026-09-06
/// when `git_stash` turned out to be dropping three arguments across four of its five verbs.
nonisolated func rejectInapplicable(
    _ argument: String, supplied: Bool, appliesTo actions: [String],
    toolName: String, args: [String: Any]
) -> ToolExecutionResult? {
    guard supplied else { return nil }
    let verbs = actions.map { "`action: \"\($0)\"`" }.joined(separator: " or ")
    return makeErrorResult(
        toolName: toolName, args: args, code: .invalidArgs,
        message: "`\(argument)` applies only with \(verbs). "
            + "It was ignored here, so this call would not have done what it asked for — "
            + "omit it, or switch to an action it applies to."
    )
}

/// A required string whose EMPTY value the callee cannot act on.
///
/// `requiredString` answers "was the key present", not "did the model supply a
/// value": `{"question": ""}` returns `""`. That distinction is invisible at the
/// call site and expensive downstream, because the callees that take free text
/// spend an LLM round-trip on it before anyone can notice —
/// `ask_teammate` sends `"<Role> asks: "` to a teammate, `request_changes`
/// convenes a whole voting meeting over `"Changes requested: \nReasoning: "`,
/// and `ask_supervisor`'s empty question is DROPPED by the dispatcher
/// (`+ToolResultDispatching`'s `!trimmed.isEmpty` guard) after the handler has
/// already reported `ok: true` — the model believes it parked for an answer that
/// will never arrive.
///
/// The ARRAY half of this same class was closed the other way round, and the
/// asymmetry is deliberate rather than accidental: `coerceStringArray` keeps an
/// explicitly empty `[String]` (its own comment says so), and the two
/// `requiredStringArray` call sites each guard emptiness themselves — `git_add`
/// with a comment naming this exact success-envelope-for-a-no-op shape,
/// `request_team_meeting` beside its participants list. Two sites is
/// cheap to do per-site; ten is not, and unlike a path list an empty free-text
/// argument has no site-specific meaning to preserve. Hence a helper here and
/// call-site guards there.
///
/// Deliberately NOT applied to every `requiredString`. Two exclusions; the second
/// was learned by getting it wrong first:
///
/// 1. **Empty is a real value.** `write_file`'s `content` and `edit_file`'s
///    `new_text` create an empty file and delete a span. `analyze_image`'s
///    `prompt` belongs here too — `VisionAnalysisService.systemPrompt` says
///    verbatim "If no question is given, describe the image concisely", so a
///    guard would make a shipped branch dead code.
/// 2. **An IDENTIFIER whose downstream failure ENUMERATES the legal values.**
///    `ask_teammate`'s `teammate` gets "Unknown teammate role: . Available
///    teammates: …"; `request_changes`'s `target_role` gets "Target role '' not
///    found in the team. Available roles: …". Replacing either with "must not be
///    empty" is strictly worse: it fixes a diagnosis that was already right and
///    deletes the only actionable half. The test for this exclusion is not "does
///    it fail" but "does the failure say what to send instead".
///
/// A third exclusion stood here until 2026-09-06 — "nothing reads it", for
/// `conclude_meeting`'s `decision`, which was an echo with no `ToolSignal`. The tool
/// now ends the meeting and its `decision` is the recorded outcome, so the argument
/// moved to this helper like every other free-text value a callee acts on.
///
/// What is left — and what this helper is for — are arguments whose empty value
/// produces a SUCCESS envelope or an expensive no-op AND whose rejection message
/// has nothing better to say.
///
/// Known and accepted gap: the schemas still advertise only `required`, which in
/// JSON Schema means the KEY must be present. `JSONSchema` has no `minLength`, so
/// the runtime is deliberately stricter than the advertisement rather than paying
/// schema tokens on every request to say so.
///
/// Validated on the trimmed value, returned VERBATIM — the same rule
/// `set_work_folder_context` states: leading and trailing structure of prose is
/// the author's, and trimming it here would silently reformat what the callee
/// records.
nonisolated func requiredNonEmptyString(_ args: [String: Any], _ key: String) throws -> String {
    let value = try requiredString(args, key)
    guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        throw ToolArgumentError.invalidValue(key: key, detail: "must not be empty.")
    }
    return value
}

nonisolated func optionalString(_ args: [String: Any], _ key: String) -> String? {
    args[key] as? String
}

/// Best-effort string extraction with model-friendly recovery paths.
///
/// Tries `args[key]`, then the same key inside a stringified-JSON
/// `__raw_input__` blob. Non-String values are coerced via `String(describing:)` —
/// strict type-rejection is a contract small models can't reliably honor, so
/// coercion lets downstream validators (whitelists, ID matchers) produce the
/// actionable error. Trims whitespace; returns nil for absent / empty results.
nonisolated func extractString(_ args: [String: Any], _ key: String) -> String? {
    func nonEmpty(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
    func lookup(in dict: [String: Any]) -> String? {
        if let s = dict[key] as? String { return nonEmpty(s) }
        if let v = dict[key], !(v is NSNull) { return nonEmpty(String(describing: v)) }
        return nil
    }

    if let result = lookup(in: args) { return result }

    guard let raw = args[ToolRuntime.rawInputKey] as? String,
          let data = raw.data(using: .utf8),
          let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    else { return nil }
    return lookup(in: parsed)
}

/// Best-effort Int extraction, tolerant of the shapes small models actually emit.
///
/// Accepts a JSON number, a fractional number (truncated toward zero, matching
/// the historical `Int(Double)` behavior), or the number as a *string*
/// (`"501"`, `" 501 "`, `"501.0"`) — models routinely quote numerics, and
/// strict type-rejection is a contract they can't reliably honor (same
/// reasoning as `extractString` above).
///
/// Out-of-range and non-finite doubles resolve to `nil` rather than trapping:
/// `Int(1e300)` is a runtime crash, and that literal can arrive straight from
/// a model's JSON.
nonisolated private func coerceInt(_ value: Any?) -> Int? {
    if let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() {
        return nil
    }
    if let intValue = value as? Int {
        return intValue
    }
    if let doubleValue = value as? Double {
        return Int(exactly: doubleValue.rounded(.towardZero))
    }
    if let stringValue = value as? String {
        let trimmed = stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if let intValue = Int(trimmed) {
            return intValue
        }
        if let doubleValue = Double(trimmed) {
            return Int(exactly: doubleValue.rounded(.towardZero))
        }
    }
    return nil
}

nonisolated func optionalInt(_ args: [String: Any], _ key: String) -> Int? {
    coerceInt(args[key])
}

nonisolated func requiredInt(_ args: [String: Any], _ key: String) throws -> Int {
    if let intValue = coerceInt(args[key]) {
        return intValue
    }
    // Present but uncoercible is a different failure than absent — say so.
    // JSON `null` counts as absent: the model omitted a value, it didn't
    // supply a malformed one.
    if let value = args[key], !(value is NSNull) {
        throw ToolArgumentError.invalidValue(
            key: key,
            detail: "must be an integer; received \(ToolArgumentError.jsonTypeName(of: value))")
    }
    throw ToolArgumentError.missingRequired(key)
}

/// Best-effort Bool extraction, tolerant of the same quoting habit `coerceInt`
/// absorbs — a model that quotes its integers quotes its booleans too.
///
/// This one matters more than the int case: a rejected bool leaves no `nil` for
/// the caller to notice, it silently becomes the handler's default, so the wrong
/// branch runs under a success envelope (`replace_all` rewriting one occurrence
/// instead of all, `include_line_numbers` re-adding a gutter the model asked to
/// drop). Only unambiguous spellings are honored; anything else keeps the
/// caller's default rather than inventing truthiness for a destructive flag.
nonisolated func coerceBool(_ value: Any?) -> Bool? {
    if let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() {
        return number.boolValue
    }
    if let intValue = value as? Int {
        // Exactly 0/1 — an out-of-range int is ambiguous garbage, not a boolean.
        if intValue == 1 { return true }
        if intValue == 0 { return false }
        return nil
    }
    if let stringValue = value as? String {
        switch stringValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "true", "yes", "1": return true
        case "false", "no", "0": return false
        default: return nil
        }
    }
    return nil
}

nonisolated func optionalBool(_ args: [String: Any], _ key: String, default defaultValue: Bool = false) -> Bool
{
    coerceBool(args[key]) ?? defaultValue
}

/// The arguments the model SENT that no handler could honour: a value present under a key
/// the tool declares as boolean / integer / array of strings, in a form the shared coercion
/// above refuses (`"on"` for a boolean, `5` for `paths`). Run by `ToolRuntime` before
/// dispatch, so the call is answered with `INVALID_ARGS` naming the key and the accepted
/// form. Until 2026-09-07 the helpers returned the caller's default in that case and the
/// wrong branch ran under `ok:true` — `search {"paths": 5}` walked the whole tree and
/// reported success (playbook REC.5 / R3.3.4; the hazard is spelled out on `coerceBool`).
/// Only the three coerced families are judged; a `string` or `object` property is left to
/// the handler, and JSON `null` counts as absent.
nonisolated func argumentTypeViolations(args: [String: Any], schema: JSONSchema) -> [String] {
    guard let properties = schema.properties else { return [] }
    var violations: [String] = []
    for key in properties.keys.sorted() {
        guard let value = args[key], !(value is NSNull), let property = properties[key] else { continue }
        if let violation = propertyViolation(key: key, value: value, property: property) {
            violations.append(violation)
        }
    }
    return violations
}

nonisolated private func propertyViolation(
    key: String, value: Any, property: JSONSchemaProperty
) -> String? {
    let received = ToolArgumentError.jsonTypeName(of: value)
    switch property.type {
    case "boolean":
        return coerceBool(value) == nil
            ? "`\(key)` must be a boolean — send true or false; received \(received)."
            : nil
    case "integer":
        return integerViolation(key: key, value: value, property: property, received: received)
    case "string":
        return stringEnumViolation(key: key, value: value, property: property, received: received)
    case "array":
        return arrayViolation(key: key, value: value, property: property, received: received)
    default:
        return nil
    }
}

nonisolated private func integerViolation(
    key: String, value: Any, property: JSONSchemaProperty, received: String
) -> String? {
    guard let intValue = coerceInt(value) else {
        return "`\(key)` must be an integer; received \(received)."
    }
    return integerBoundViolation(
        key: key, intValue: intValue, minimum: property.minimum, maximum: property.maximum)
}

nonisolated private func integerBoundViolation(
    key: String, intValue: Int, minimum: Int?, maximum: Int?
) -> String? {
    if let minimum, let maximum, intValue < minimum || intValue > maximum {
        return "`\(key)` must be between \(minimum) and \(maximum); received \(intValue)."
    }
    if let minimum, intValue < minimum {
        return "`\(key)` must be >= \(minimum); received \(intValue)."
    }
    if let maximum, intValue > maximum {
        return "`\(key)` must be <= \(maximum); received \(intValue)."
    }
    return nil
}

nonisolated private func arrayViolation(
    key: String, value: Any, property: JSONSchemaProperty, received: String
) -> String? {
    if coerceStringArray(value) == nil, !(value is [Any]) {
        let element = property.items?.type == "string" ? " of strings" : ""
        return "`\(key)` must be an array\(element); received \(received)."
    }
    return stringArrayEnumViolation(key: key, value: value, property: property)
}

/// Best-effort `[String]` extraction. A one-element list emitted as a bare
/// string is the same emission quirk; so is a list of numbers, which does not
/// bridge to `[String]`. Rejecting either reads as "argument absent", which for
/// `search paths` silently drops the narrowing constraint and runs the search
/// over the whole tree while still reporting success.
nonisolated private func coerceStringArray(_ value: Any?) -> [String]? {
    // Exact match first, so an explicitly empty list stays empty rather than
    // collapsing to nil.
    if let arrayValue = value as? [String] {
        return arrayValue
    }
    if let stringValue = value as? String {
        let trimmed = stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : [trimmed]
    }
    if let anyArray = value as? [Any] {
        let strings = anyArray.compactMap { element -> String? in
            if element is NSNull { return nil }
            let text = (element as? String) ?? String(describing: element)
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        return strings.isEmpty ? nil : strings
    }
    return nil
}

nonisolated func optionalStringArray(_ args: [String: Any], _ key: String) -> [String]? {
    coerceStringArray(args[key])
}

/// A required string list. A present value the coercion cannot read is reported as what it
/// is — the key and the JSON type that arrived — never as missing: telling the model about an
/// omission that did not happen sends it to add a key it already sent. Other spellings of the
/// argument (`files` for `git_add`'s `paths`, `members` for `participants`) arrive renamed to
/// it, before the handler runs (`ToolHandler.undeclaredArguments`).
nonisolated func requiredStringArray(_ args: [String: Any], _ key: String) throws -> [String] {
    if let value = coerceStringArray(args[key]) { return value }
    if let raw = args[key], !(raw is NSNull) {
        throw ToolArgumentError.invalidValue(
            key: key,
            detail: "must be a list of strings; received " + ToolArgumentError.jsonTypeName(of: raw))
    }
    throw ToolArgumentError.missingRequired(key)
}

// MARK: - Enum Validation & Normalization

nonisolated private func canonicalEnumLookup(_ allowed: [String]) -> [String: String] {
    var lookup: [String: String] = [:]
    lookup.reserveCapacity(allowed.count)
    for item in allowed {
        let key = item.lowercased()
        if lookup[key] == nil {
            lookup[key] = item
        }
    }
    return lookup
}

nonisolated private func stringEnumViolation(
    key: String, value: Any, property: JSONSchemaProperty, received: String
) -> String? {
    guard let allowed = property.enumValues, !allowed.isEmpty else { return nil }
    guard let raw = value as? String else {
        return "`\(key)` must be one of: \(allowed.joined(separator: ", ")); received \(received)."
    }
    let lookup = canonicalEnumLookup(allowed)
    let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard lookup[normalized] != nil else {
        return "`\(key)` must be one of: \(allowed.joined(separator: ", ")); received '\(raw)'."
    }
    return nil
}

nonisolated private func stringArrayEnumViolation(
    key: String, value: Any, property: JSONSchemaProperty
) -> String? {
    guard property.items?.type == "string",
          let allowed = property.items?.enumValues, !allowed.isEmpty,
          let elements = coerceStringArray(value)
    else { return nil }
    let lookup = canonicalEnumLookup(allowed)
    var invalid: [String] = []
    for elem in elements {
        let normalized = elem.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lookup[normalized] == nil {
            invalid.append("'\(elem)'")
        }
    }
    guard !invalid.isEmpty else { return nil }
    return "`\(key)` elements must be one of: \(allowed.joined(separator: ", ")); received \(invalid.joined(separator: ", "))."
}

/// Normalizes enum-constrained string (and string-array) arguments to their canonical schema
/// spelling after `argumentTypeViolations` passes (R1.8.4), so case/whitespace variants such
/// as `" REGEX "` reach handlers as `"regex"`.
nonisolated func normalizingEnumArguments(_ args: [String: Any], schema: JSONSchema) -> [String: Any] {
    guard let properties = schema.properties else { return args }
    var out = args
    for (key, property) in properties {
        guard let value = out[key], !(value is NSNull) else { continue }
        out[key] = normalizedEnumValue(value, for: property)
    }
    return out
}

nonisolated private func normalizedEnumValue(_ value: Any, for property: JSONSchemaProperty) -> Any {
    switch property.type {
    case "string":
        guard let allowed = property.enumValues, !allowed.isEmpty,
              let raw = value as? String else { return value }
        return canonicalEnumValue(raw, lookup: canonicalEnumLookup(allowed))
    case "array":
        guard property.items?.type == "string",
              let allowed = property.items?.enumValues, !allowed.isEmpty else { return value }
        return normalizedEnumArrayValue(value, lookup: canonicalEnumLookup(allowed))
    default:
        return value
    }
}

nonisolated private func canonicalEnumValue(_ raw: String, lookup: [String: String]) -> String {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    return lookup[trimmed] ?? raw
}

nonisolated private func normalizedEnumArrayValue(_ value: Any, lookup: [String: String]) -> Any {
    if let rawList = value as? [String] {
        return rawList.map { canonicalEnumValue($0, lookup: lookup) }
    }
    if let raw = value as? String {
        return canonicalEnumValue(raw, lookup: lookup)
    }
    return value
}

