import Foundation

/// Pure, stateless rule engine that classifies a shell command against a
/// `BashPolicy`. Precedence is **deny > ask > allow**, with a read-only
/// bypass applied last. No I/O, no isolation — fully unit-testable.
///
/// Matching is segment-aware: a compound command (`a && b ; c | d`) is split on
/// shell separators and the leading program of EACH segment is extracted, so a
/// benign-looking `cat x && rm -rf /` cannot smuggle `rm` past a deny rule that
/// only inspected the first word. The tiers read the segments in opposite ways: a deny or
/// ask rule fires on ANY segment, while an allow rule (or the read-only bypass) must cover
/// EVERY segment — or the rule must be the whole line verbatim — before the line runs
/// unattended.
nonisolated enum BashPermissionService {

    // MARK: - Public API

    static func evaluate(command: String, policy: BashPolicy) -> BashPermissionDecision {
        // Mode Off disables the tool entirely.
        if policy.mode == .off {
            // Model-read (rides `makeErrorEnvelope` into the tool result), so it names the
            // policy, not the Settings pane the model cannot open. "disabled" stays in the
            // first sentence — `ComputerUseGateResolutionTests` pins that word.
            return .deny(reason: "The bash tool is disabled by policy (execution mode: Off). No command can run in this step.")
        }

        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .deny(reason: "Empty command — nothing to run.")
        }

        // `segments` is the redirect-aware split the ALLOW tier covers; deny and ask match
        // against `ruleSegs`, which adds the legacy every-`&` split (see `splitSegments`).
        let segments = splitSegments(trimmed)
        let programs = segments.map { leadingProgram(of: $0) }.filter { !$0.isEmpty }
        let ruleSegs = ruleSegments(trimmed, segments: segments)

        // 1. Deny rules win over everything — and they see THROUGH a command wrapper.
        //
        //    Rules match against the leading program of each segment, so before
        //    `denySegments` a user's `rm` deny rule did not match `command rm -rf x`
        //    (leading program `command`) and a `rm *` glob missed it too, being
        //    `^`-anchored. That half of the wrapper defect is mode-INDEPENDENT: it
        //    reaches `.manual`, the fresh-install default, where the read-only bypass
        //    below is never even consulted. Removing the wrappers from
        //    `readOnlyPrograms` fixes the auto-allow half and leaves this one standing
        //    (CLAUDE.md #52 — the unguarded branch was the common path).
        //
        //    Deliberately deny-ONLY. Feeding the widened segments to the ask and allow
        //    tiers too would make `allow: ["rm"]` start vouching for `sudo rm` — a
        //    permissiveness regression wearing a fix's clothes.
        let denySegs = denySegments(ruleSegs)
        if let rule = firstMatch(rules: policy.denyRules, command: trimmed, segments: denySegs) {
            return .deny(reason: "Blocked by deny rule “\(rule)”.")
        }

        // 1b. Manual (always confirm): every non-denied command requires fresh human
        //     approval. The read-only bypass, allow rules, and prior "always"
        //     approvals are all intentionally skipped — the user opted into
        //     confirming each command, so only the deny rules above act silently.
        if policy.mode == .manual {
            // Reason strings are MODEL-read, not human-read: the approval card carries no
            // reason, and the only consumer is `gateBashCalls`' no-human arm, which
            // interpolates this into "This command needs human approval (<reason>), but no
            // human is available to review it." Written in the second person it produced
            // "…needs YOUR approval…, but no human is available" — a sentence that
            // contradicts itself for its one reader. Third person, always.
            return .ask(reason: "Manual mode — every command is reviewed individually.")
        }

        // 1c. Auto mode with LLM judge disabled — every command that survives the
        //     deny rules runs without review: ask rules, allow rules, and the
        //     read-only bypass are all moot (everything not denied is allowed).
        //     Scoped to `.auto`: Manual/Semi-automatic still route "ask" outcomes to
        //     the human, and mode Off (top of the function) still disables the tool
        //     entirely. Independent of `policy.sandboxEnabled` and `policy.sandboxPermissions`.
        if policy.mode == .auto, !policy.judgeEnabled {
            return .allow
        }

        // 2. Ask rules force review even if an allow rule or the read-only bypass
        //    would otherwise pass it.
        let askMatched = firstMatch(rules: policy.askRules, command: trimmed, segments: ruleSegs) != nil
        if askMatched {
            return .ask(reason: "Matched an ask rule — requires review.")
        }

        // 3. The verbatim line. An "always" approval persists the command exactly as the
        //    card showed it, and the person approved THAT line — so a rule equal to the
        //    whole command (through `decisionKey`: trim + case + inner whitespace) allows
        //    it even when no segment is covered on its own (`cd app && npm test`). Exact,
        //    never a prefix: an appended `&& rm -rf ~` changes the key. Any rule shape —
        //    `make;make` has neither a space nor a `*` and is still a verbatim line.
        let commandKey = decisionKey(for: trimmed)
        if policy.allowRules.contains(where: { decisionKey(for: $0) == commandKey && !commandKey.isEmpty }) {
            return .allow
        }

        // 4. Every segment covered. Allow and read-only are judged PER SEGMENT and the
        //    line runs unattended only when each one is covered (F6 L3, 2026-11-11): an
        //    allow rule speaks for the segment it matches, never for its neighbours. Until
        //    then one matching segment allowed the whole line, and a glob matched against
        //    the whole line covered everything after its prefix — live, `touch probe/*`
        //    ran `touch probe/a; touch smuggled.txt` with no human.
        let uncoveredSegments = segments.filter {
            !segmentIsCovered($0, command: trimmed, allowRules: policy.allowRules)
        }
        if uncoveredSegments.isEmpty {
            return .allow
        }

        // 5. Default: an uncovered segment → review (judge in Auto, human in Manual).
        //    Surface the specific blocker (in-place writer, shell construct, gated program
        //    arguments, or uncovered program names) so the approval card and no-human
        //    denial envelope explain why the command did not auto-allow (R1.8.1).
        return .ask(reason: reviewReason(
            command: trimmed,
            uncoveredSegments: uncoveredSegments,
            programs: programs
        ))
    }

    private static func reviewReason(
        command: String,
        uncoveredSegments: [String],
        programs: [String]
    ) -> String {
        let uncoveredPrograms = uncoveredSegments
            .map { leadingProgram(of: $0) }
            .filter { !$0.isEmpty }
        let candidatePrograms = uncoveredPrograms.isEmpty ? programs : uncoveredPrograms

        if let writer = candidatePrograms.first(where: {
            BashConstants.writesWithoutRedirection.contains($0.lowercased())
        }) {
            return "`\(writer)` can modify files in place without a redirect, so it is not treated as read-only — requires review."
        }
        if hasCommandSubstitution(command) {
            return "Command uses command or process substitution, which is not treated as read-only — requires review."
        }
        if uncoveredSegments.contains(where: { $0.contains(">") }) {
            return "Command uses output redirection (`>`), which is not treated as read-only — requires review."
        }
        if uncoveredSegments.contains(where: { hasLeadingEnvAssignment(in: $0) }) {
            return "Command sets an environment variable assignment, which is not treated as read-only — requires review."
        }
        if uncoveredSegments.contains(where: { $0.hasPrefix("(") }) {
            return "Command uses a subshell (`(...)`), which is not treated as read-only — requires review."
        }
        if let keyword = candidatePrograms.first(where: {
            BashConstants.shellControlKeywords.contains($0.lowercased())
        }) {
            return "Command uses shell control syntax (`\(keyword)`), which is not treated as read-only — requires review."
        }
        if let gatedReason = gatedProgramReviewReason(for: candidatePrograms) {
            return gatedReason
        }
        return uncoveredProgramsReviewReason(for: candidatePrograms)
    }

    private static func gatedProgramReviewReason(for programs: [String]) -> String? {
        for program in programs {
            let lowered = program.lowercased()
            if lowered == "node" {
                return "`\(program)` with these arguments is not treated as read-only (only `--version`, `-v`, `--check`, and `-c` run without review) — requires review."
            }
            if lowered == "python3" || lowered == "python" {
                return "`\(program)` with these arguments is not treated as read-only (only `--version` and `-V` run without review) — requires review."
            }
            if BashConstants.flagGatedReadOnlyPrograms[lowered] != nil {
                return "`\(program)` carries an unrecognised flag and is not treated as read-only — requires review."
            }
        }
        return nil
    }

    private static func uncoveredProgramsReviewReason(for programs: [String]) -> String {
        var seen: Set<String> = []
        var unique: [String] = []
        for program in programs where seen.insert(program.lowercased()).inserted {
            unique.append(program)
        }
        guard !unique.isEmpty else {
            return "Command is not pre-approved and is not read-only — requires review."
        }
        if unique.count == 1 {
            return "`\(unique[0])` is not pre-approved and is not read-only — requires review."
        }
        let shown = unique.prefix(3).map { "`\($0)`" }.joined(separator: ", ")
        let overflow = unique.count > 3 ? " (and \(unique.count - 3) more)" : ""
        return "\(shown)\(overflow) are not pre-approved and are not read-only — requires review."
    }

    /// Stable key identifying a command for the one-shot approval decision map.
    /// Whitespace-normalized so cosmetic re-emission differences don't miss a
    /// recorded decision.
    static func decisionKey(for command: String) -> String {
        // Case-folded too, so a one-shot recorded decision is consumed when the model
        // re-emits the same command with different casing — consistent with the
        // case-insensitive rule layer (`ruleMatches`) and a persisted "always" rule.
        command
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" })
            .joined(separator: " ")
    }

    // MARK: - Allow coverage

    /// Whether ONE segment may run unattended: an allow rule matches it, or it is read-only.
    ///
    /// A BARE-PROGRAM rule (`echo`) names only the outer program, so it vouches for neither a
    /// line that carries command / process substitution (`echo $(rm -rf ~)` — the nested code
    /// is never inspected, and `splitSegments` does not even keep it in one segment) nor a
    /// segment led by a WRAPPER (`allow: ["sudo"]` says nothing about the argv tail that
    /// actually runs). That is why `git`/`make`/`npm` are deliberately NOT in
    /// `commandWrappers` — they can execute things, but not through their tail. Glob and
    /// multi-word rules are more specific intent and keep covering their segment.
    ///
    /// Read-only coverage requires the WHOLE line to be free of substitution, as the
    /// line-level bypass did: a `$(` split across two segments must not let its tail pass as
    /// a harmless `echo`.
    static func segmentIsCovered(_ segment: String, command: String, allowRules: [String]) -> Bool {
        let program = leadingProgram(of: segment)
        let substituted = hasCommandSubstitution(command)
        for rule in allowRules {
            let trimmed = rule.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, segmentMatches(trimmed, segment: segment, program: program) else { continue }
            let bareProgramRule = !trimmed.contains("*") && !trimmed.contains(" ")
            if bareProgramRule,
               substituted || BashConstants.commandWrappers.contains(program.lowercased()) {
                continue
            }
            return true
        }
        guard !substituted, !program.isEmpty else { return false }
        return isReadOnly(segment, programs: [program], segments: [segment])
    }

    // MARK: - Read-only classification

    static func isReadOnly(_ command: String, programs: [String], segments: [String] = []) -> Bool {
        // Any output redirection, command substitution, or process substitution
        // can mutate state or run arbitrary code — disqualify.
        if command.contains(">") { return false }
        if hasCommandSubstitution(command) { return false }
        guard !programs.isEmpty else { return false }
        let effectiveSegments = segments.isEmpty ? splitSegments(command) : segments
        guard !effectiveSegments.isEmpty else { return false }

        // Fail closed when ANY segment carries leading `VAR=value` environment assignments
        // (`NODE_OPTIONS=...`, `DYLD_*`, `PATH=...`, etc.): `leadingProgram` skips assignments
        // so deny rules still see the target binary, which must never let env-injected commands
        // pass through the read-only bypass.
        for segment in effectiveSegments {
            guard !hasLeadingEnvAssignment(in: segment), isReadOnlySegment(segment) else {
                return false
            }
        }
        return true
    }

    /// Whether `segment` carries any leading `VAR=value` environment assignment before its
    /// program token (including after an input redirect such as `< in.txt NODE_OPTIONS=...`).
    static func hasLeadingEnvAssignment(in segment: String) -> Bool {
        var tokens = tokenize(segment)
        while let first = tokens.first {
            if isAssignment(first) {
                return true
            } else if let opEnd = inputRedirectOperatorEnd(first) {
                tokens.removeFirst()
                if opEnd == first.endIndex, !tokens.isEmpty { tokens.removeFirst() }
            } else {
                break
            }
        }
        return false
    }

    private static func isReadOnlySegment(_ segment: String) -> Bool {
        // Program folding matches the rule layer: `LS` resolves to /bin/ls on macOS,
        // so an uppercased read-only program auto-allows just like its lowercase form.
        let program = leadingProgram(of: segment).lowercased()
        guard !program.isEmpty else { return false }

        if BashConstants.readOnlyPrograms.contains(program) {
            // A flag-gated program is read-only only while every flag it carries is
            // recognised. Unknown flag → not read-only → review (fails CLOSED).
            return everyFlagIsRecognised(in: segment)
        }

        // Conditionally read-only programs kept OUT of `readOnlyPrograms` so
        // `readOnlyPrograms ∩ writesWithoutRedirection == ∅` stays invariant and
        // unsafe invocations fall through to `.ask` with their writer reason.
        switch program {
        case "sort":
            return isReadOnlySortSegment(segment)
        case "uniq":
            return isReadOnlyUniqSegment(segment)
        case "node":
            return isReadOnlyNodeSegment(segment)
        case "python3", "python":
            return isReadOnlyPythonSegment(segment)
        default:
            return false
        }
    }

    private struct StrictToken {
        let value: String
        let isBare: Bool
        let hasDollarExpansion: Bool
        let hasExpansionMeta: Bool
        let hasUnquotedLessThan: Bool
        let startsWithExpansionMeta: Bool
    }

    /// Strict shell-word tokenizer for gated read-only checks. Preserves empty quoted tokens
    /// (`""` / `''`) so `uniq "" out.txt` is counted as 2 positional arguments, tracks shell
    /// expansion metacharacters, and returns `nil` (fails closed) on unclosed quotes or
    /// trailing escapes.
    private static func tokenizeStrict(_ s: String) -> [StrictToken]? {
        var tokens: [StrictToken] = []
        var current = ""
        var hasToken = false
        var isBare = true
        var hasDollar = false
        var hasMeta = false
        var hasUnquotedLT = false
        var startsWithMeta = false
        var quote: Character?
        var ansiCQuote = false
        var escaped = false

        func flush() {
            if hasToken {
                tokens.append(StrictToken(
                    value: current,
                    isBare: isBare,
                    hasDollarExpansion: hasDollar,
                    hasExpansionMeta: hasMeta,
                    hasUnquotedLessThan: hasUnquotedLT,
                    startsWithExpansionMeta: startsWithMeta))
                current = ""
                hasToken = false
                isBare = true
                hasDollar = false
                hasMeta = false
                hasUnquotedLT = false
                startsWithMeta = false
            }
        }

        let chars = Array(s)
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            if ansiCQuote {
                if escaped {
                    current.append(ch)
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "'" {
                    ansiCQuote = false
                } else {
                    current.append(ch)
                }
                i += 1
                continue
            }
            if escaped {
                current.append(ch)
                escaped = false
                i += 1
                continue
            }
            if let q = quote {
                if q == "\"", ch == "\\" {
                    guard i + 1 < chars.count else { return nil }
                    current.append(chars[i + 1])
                    i += 2
                    continue
                }
                if ch == q {
                    quote = nil
                } else {
                    if q == "\"", ch == "$" {
                        hasDollar = true
                        hasMeta = true
                    }
                    current.append(ch)
                }
                i += 1
                continue
            }
            if ch == " " || ch == "\t" {
                flush()
                i += 1
                continue
            }
            if ch == "\\" {
                hasToken = true
                isBare = false
                escaped = true
                i += 1
                continue
            }
            if ch == "$", i + 1 < chars.count, chars[i + 1] == "'" {
                hasToken = true
                isBare = false
                ansiCQuote = true
                i += 2
                continue
            }
            if ch == "'" || ch == "\"" {
                hasToken = true
                isBare = false
                quote = ch
                i += 1
                continue
            }
            if !hasToken, ch == "*" || ch == "?" || ch == "[" || ch == "{" || ch == "$" {
                startsWithMeta = true
            }
            if ch == "$" {
                hasDollar = true
                hasMeta = true
            } else if ch == "*" || ch == "?" || ch == "[" || ch == "{" || ch == "~" {
                hasMeta = true
            } else if ch == "<" {
                hasUnquotedLT = true
            }
            hasToken = true
            current.append(ch)
            i += 1
        }
        if quote != nil || ansiCQuote || escaped { return nil }
        flush()
        return tokens
    }

    private static func inputRedirectOperatorEnd(_ token: String) -> String.Index? {
        var idx = token.startIndex
        while idx < token.endIndex, token[idx].isASCII, token[idx].isNumber {
            idx = token.index(after: idx)
        }
        let rest = token[idx...]
        for op in ["<<<", "<<", "<&", "<"] where rest.hasPrefix(op) {
            return token.index(idx, offsetBy: op.count)
        }
        return nil
    }

    /// Extracts argv tokens AFTER the program word for a gated segment. Fails closed (`nil`) on
    /// unclosed quotes, leading env assignments, unsupported redirects (`<<`, `<<<`, `<&`), or
    /// any unquoted `<` when `allowInputRedirects` is false.
    private static func extractGatedArguments(
        from segment: String, allowInputRedirects: Bool
    ) -> [StrictToken]? {
        guard let rawTokens = tokenizeStrict(segment), !rawTokens.isEmpty else { return nil }
        var index = 0
        // Skip leading input redirects if permitted; reject any leading assignment.
        while index < rawTokens.count {
            let tok = rawTokens[index]
            if tok.isBare, isAssignment(tok.value) { return nil }
            if tok.hasUnquotedLessThan {
                guard allowInputRedirects, tok.isBare, let opEnd = inputRedirectOperatorEnd(tok.value) else {
                    return nil
                }
                let op = tok.value[..<opEnd]
                // Disallow heredocs (`<<`, `<<<`) and fd-dups (`<&`).
                guard !op.hasSuffix("<<"), !op.hasSuffix("<&") else { return nil }
                index += 1
                if opEnd == tok.value.endIndex {
                    guard index < rawTokens.count else { return nil }
                    index += 1
                }
                continue
            }
            break
        }
        guard index < rawTokens.count else { return nil }
        // Advance past the program token itself.
        index += 1

        var args: [StrictToken] = []
        while index < rawTokens.count {
            let tok = rawTokens[index]
            if tok.hasUnquotedLessThan {
                guard allowInputRedirects, tok.isBare, let opEnd = inputRedirectOperatorEnd(tok.value) else {
                    return nil
                }
                let op = tok.value[..<opEnd]
                guard !op.hasSuffix("<<"), !op.hasSuffix("<&") else { return nil }
                index += 1
                if opEnd == tok.value.endIndex {
                    guard index < rawTokens.count else { return nil }
                    index += 1
                }
                continue
            }
            args.append(tok)
            index += 1
        }
        return args
    }

    /// Fail-closed read-only gate for `sort`: every flag must sit on the explicit pure-read
    /// allowlist (`-o`, `--output`, `-T`, `--temporary-directory`, `--compress-program`,
    /// `--files0-from`, and unknown flags fail closed to `.ask`).
    static func isReadOnlySortSegment(_ segment: String) -> Bool {
        guard let args = extractGatedArguments(from: segment, allowInputRedirects: true) else {
            return false
        }
        var i = 0
        var optionsEnded = false
        while i < args.count {
            let tok = args[i]
            if tok.hasDollarExpansion { return false }
            if optionsEnded {
                i += 1
                continue
            }
            let arg = tok.value
            if arg == "--" {
                optionsEnded = true
                i += 1
                continue
            }
            if !arg.hasPrefix("-") || arg == "-" {
                i += 1
                continue
            }
            if arg.hasPrefix("--") {
                if let eq = arg.firstIndex(of: "=") {
                    let name = String(arg[..<eq])
                    let payload = String(arg[arg.index(after: eq)...])
                    if name == "--check" {
                        guard BashConstants.sortReadOnlyCheckPayloads.contains(payload) else { return false }
                    } else if BashConstants.sortReadOnlyLongOperandFlags.contains(name) {
                        guard !payload.isEmpty else { return false }
                    } else {
                        return false
                    }
                    i += 1
                } else if BashConstants.sortReadOnlyLongNoArgFlags.contains(arg) {
                    i += 1
                } else if BashConstants.sortReadOnlyLongOperandFlags.contains(arg) {
                    guard i + 1 < args.count else { return false }
                    let operand = args[i + 1]
                    guard !operand.hasDollarExpansion, !operand.value.isEmpty else { return false }
                    if arg == "--key", operand.value.hasPrefix("-") { return false }
                    if arg == "--field-separator", operand.value.hasPrefix("-"), operand.value != "-" {
                        return false
                    }
                    i += 2
                } else {
                    return false
                }
            } else {
                var idx = arg.index(after: arg.startIndex)
                while idx < arg.endIndex {
                    let ch = arg[idx]
                    if BashConstants.sortReadOnlyShortNoArgFlags.contains(ch) {
                        idx = arg.index(after: idx)
                        continue
                    }
                    if BashConstants.sortReadOnlyShortOperandFlags.contains(ch) {
                        let rest = arg[arg.index(after: idx)...]
                        if rest.isEmpty {
                            guard i + 1 < args.count else { return false }
                            let operand = args[i + 1]
                            guard !operand.hasDollarExpansion, !operand.value.isEmpty else { return false }
                            if ch == "k", operand.value.hasPrefix("-") { return false }
                            if ch == "t", operand.value.hasPrefix("-"), operand.value != "-" {
                                return false
                            }
                            i += 1
                        }
                        break
                    }
                    return false
                }
                i += 1
            }
        }
        return true
    }

    /// Fail-closed read-only gate for `uniq`: every flag must sit on the pure-read allowlist
    /// AND at most 1 positional argument may be passed (`uniq in.txt out.txt` overwrites
    /// `out.txt` with zero flags and zero `>`).
    static func isReadOnlyUniqSegment(_ segment: String) -> Bool {
        guard let args = extractGatedArguments(from: segment, allowInputRedirects: true) else {
            return false
        }
        var i = 0
        var optionsEnded = false
        var positionalCount = 0

        func consumePositional(_ tok: StrictToken) -> Bool {
            // An unquoted glob/brace/variable expansion could expand to >= 2 positional args.
            guard !tok.hasExpansionMeta else { return false }
            positionalCount += 1
            return positionalCount <= 1
        }

        while i < args.count {
            let tok = args[i]
            if tok.hasDollarExpansion { return false }
            if optionsEnded {
                guard consumePositional(tok) else { return false }
                i += 1
                continue
            }
            let arg = tok.value
            if arg == "--" {
                optionsEnded = true
                i += 1
                continue
            }
            if !arg.hasPrefix("-") || arg == "-" {
                guard consumePositional(tok) else { return false }
                i += 1
                continue
            }
            if arg.hasPrefix("--") {
                if let eq = arg.firstIndex(of: "=") {
                    let name = String(arg[..<eq])
                    let payload = String(arg[arg.index(after: eq)...])
                    guard BashConstants.uniqReadOnlyLongOperandFlags.contains(name),
                          !payload.isEmpty,
                          payload.allSatisfy({ $0.isASCII && $0.isNumber })
                    else { return false }
                    i += 1
                } else if BashConstants.uniqReadOnlyLongNoArgFlags.contains(arg) {
                    i += 1
                } else if BashConstants.uniqReadOnlyLongOperandFlags.contains(arg) {
                    guard i + 1 < args.count else { return false }
                    let operand = args[i + 1]
                    guard !operand.hasDollarExpansion,
                          !operand.value.isEmpty,
                          operand.value.allSatisfy({ $0.isASCII && $0.isNumber })
                    else { return false }
                    i += 2
                } else {
                    return false
                }
            } else {
                var idx = arg.index(after: arg.startIndex)
                while idx < arg.endIndex {
                    let ch = arg[idx]
                    if BashConstants.uniqReadOnlyShortNoArgFlags.contains(ch) {
                        idx = arg.index(after: idx)
                        continue
                    }
                    if BashConstants.uniqReadOnlyShortOperandFlags.contains(ch) {
                        let rest = arg[arg.index(after: idx)...]
                        if rest.isEmpty {
                            guard i + 1 < args.count else { return false }
                            let operand = args[i + 1]
                            guard !operand.hasDollarExpansion,
                                  !operand.value.isEmpty,
                                  operand.value.allSatisfy({ $0.isASCII && $0.isNumber })
                            else { return false }
                            i += 1
                        } else {
                            guard rest.allSatisfy({ $0.isASCII && $0.isNumber }) else { return false }
                        }
                        break
                    }
                    return false
                }
                i += 1
            }
        }
        return positionalCount <= 1
    }

    /// Fail-closed read-only gate for `node`: allows ONLY `node --version` / `node -v` (zero
    /// other args) OR `node --check <file...>` / `node -c <file...>` with `--check`/`-c` as
    /// the sole leading flag, >=1 positional file path, zero redirections, and zero leading env
    /// assignments (`NODE_OPTIONS` / `DYLD_*` already blocked by `isReadOnly`).
    static func isReadOnlyNodeSegment(_ segment: String) -> Bool {
        guard let args = extractGatedArguments(from: segment, allowInputRedirects: false),
              !args.isEmpty,
              !args[0].hasDollarExpansion
        else { return false }

        if args.count == 1, args[0].value == "--version" || args[0].value == "-v" {
            return true
        }
        guard args.count >= 2, args[0].value == "--check" || args[0].value == "-c" else {
            return false
        }
        for tok in args.dropFirst() {
            if tok.hasDollarExpansion || tok.value.isEmpty || tok.value.hasPrefix("-") || tok.startsWithExpansionMeta {
                return false
            }
        }
        return true
    }

    /// Fail-closed read-only gate for `python3` / `python`: allows ONLY `--version` / `-V`
    /// (single arg, zero redirects, zero shell expansion, and zero leading env assignments —
    /// `PYTHONPATH` / `PYTHONSTARTUP` / `DYLD_*` already blocked by `isReadOnly` and
    /// `extractGatedArguments`). Never allows `-c`, `-m`, script paths, or interactive REPL.
    static func isReadOnlyPythonSegment(_ segment: String) -> Bool {
        guard let args = extractGatedArguments(from: segment, allowInputRedirects: false),
              args.count == 1,
              !args[0].hasDollarExpansion,
              !args[0].hasExpansionMeta
        else { return false }
        return args[0].value == "--version" || args[0].value == "-V"
    }

    /// For a segment led by a flag-gated program, whether all of its flags are on that
    /// program's allowlist. `true` for every other segment — this decides nothing about
    /// programs that are not flag-gated.
    static func everyFlagIsRecognised(in segment: String) -> Bool {
        let program = leadingProgram(of: segment).lowercased()
        guard let allowed = BashConstants.flagGatedReadOnlyPrograms[program] else { return true }

        for token in tokenize(segment).dropFirst() {
            let bare = stripQuotes(token)
            guard bare.hasPrefix("-"), bare != "-", bare != "--" else { continue }

            if bare.hasPrefix("--") {
                // `--pre=sh` is the flag `--pre`; the payload is not the question.
                let name = bare.split(separator: "=", maxSplits: 1).first.map(String.init) ?? bare
                if !allowed.contains(name) { return false }
            } else {
                // Bundled shorts: `-ni` is `-n` and `-i`, and one unrecognised
                // character in the bundle disqualifies the whole segment.
                for ch in bare.dropFirst() where !allowed.contains("-\(ch)") { return false }
            }
        }
        return true
    }

    /// Command / process substitution — `$( )`, backticks, `<( )` — runs arbitrary
    /// nested code that the segment-level program extraction never inspects, so it
    /// disqualifies the read-only bypass and a bare-program allow rule.
    static func hasCommandSubstitution(_ command: String) -> Bool {
        command.contains("$(") || command.contains("`") || command.contains("<(")
    }

    // MARK: - Rule matching

    private static func firstMatch(rules: [String], command: String, segments: [String]) -> String? {
        for rule in rules {
            let trimmed = rule.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if ruleMatches(trimmed, command: command, segments: segments) {
                return trimmed
            }
        }
        return nil
    }

    /// Whether a DENY or ASK rule fires on this command: ANY match is enough — the line as a
    /// whole, or any one segment. That is the right reading for a rule that stops a command,
    /// and the wrong one for a rule that lets it through: the allow tier does not come here
    /// but asks `segmentIsCovered` of EVERY segment (F6 L3, 2026-11-11). Until then this
    /// function served all three tiers, and its comment claimed that "an appended segment
    /// changes the normalized key, so `<rule> && rm -rf ~` cannot smuggle past" — true of the
    /// whole-line compare, while the per-segment prefix match two lines below matched the
    /// rule's first segment and let the line through anyway.
    static func ruleMatches(_ rule: String, command: String, segments: [String]) -> Bool {
        // All matching is case-insensitive: macOS's case-insensitive filesystem
        // resolves `RM` → /bin/rm, so a deny rule `rm` must still block `RM` rather
        // than silently downgrade it to a review.
        if rule.contains("*") {
            // Glob: anchored prefix match against the whole command AND each segment.
            // Compile once per rule (the pattern depends only on `rule`, not the
            // candidate), then test the command and every segment against it.
            guard let re = compileGlob(rule) else { return false }
            return ([command] + segments).contains { globMatch(re, $0) }
        }
        // The whole line, compared through `decisionKey` (trim + case + inner whitespace):
        // a multi-segment rule (`cd app && rm -rf build`) equals no single segment.
        if rule.contains(" "), decisionKey(for: command) == decisionKey(for: rule) { return true }
        return segments.contains { seg in
            segmentMatches(rule, segment: seg, program: leadingProgram(of: seg))
        }
    }

    /// Whether `rule` matches ONE segment: a glob anchored at the segment's start, a
    /// multi-word literal as a word-boundary prefix of the segment (`git push` matches
    /// `git push origin main`, not `git pushx`), or a bare program name equal to the
    /// segment's leading program (`ls` does not match `lsof`). Case-insensitive throughout.
    static func segmentMatches(_ rule: String, segment: String, program: String) -> Bool {
        if rule.contains("*") {
            guard let re = compileGlob(rule) else { return false }
            return globMatch(re, segment)
        }
        if rule.contains(" ") {
            let lowerRule = rule.lowercased()
            let lower = segment.lowercased()
            return lower == lowerRule || lower.hasPrefix(lowerRule + " ")
        }
        return program.caseInsensitiveCompare(rule) == .orderedSame
    }

    /// Compiles a `*`-glob into an anchored, case-insensitive regex (every non-`*`
    /// character escaped to a literal). Returns nil only for an unconstructable pattern.
    private static func compileGlob(_ pattern: String) -> NSRegularExpression? {
        var regex = "^"
        for ch in pattern {
            if ch == "*" {
                regex += ".*"
            } else {
                regex += NSRegularExpression.escapedPattern(for: String(ch))
            }
        }
        return try? NSRegularExpression(
            pattern: regex, options: [.dotMatchesLineSeparators, .caseInsensitive])
    }

    private static func globMatch(_ re: NSRegularExpression, _ candidate: String) -> Bool {
        let range = NSRange(candidate.startIndex..., in: candidate)
        return re.firstMatch(in: candidate, options: [], range: range) != nil
    }
}
