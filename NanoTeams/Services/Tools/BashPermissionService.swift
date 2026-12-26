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
        if policy.mode == .off {
            return .deny(reason: "The bash tool is disabled by policy (execution mode: Off). No command can run in this step.")
        }
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .deny(reason: "Empty command — nothing to run.")
        }
        let segments = splitSegments(trimmed)
        let ruleSegs = ruleSegments(trimmed, segments: segments)
        if let earlyDecision = evaluateModeAndRuleOverrides(trimmed: trimmed, ruleSegs: ruleSegs, policy: policy) {
            return earlyDecision
        }
        let uncoveredSegments = segments.filter {
            !segmentIsCovered($0, command: trimmed, allowRules: policy.allowRules)
        }
        if uncoveredSegments.isEmpty { return .allow }
        let programs = segments.map { leadingProgram(of: $0) }.filter { !$0.isEmpty }
        return .ask(reason: reviewReason(
            command: trimmed, uncoveredSegments: uncoveredSegments, programs: programs))
    }

    private static func evaluateModeAndRuleOverrides(
        trimmed: String, ruleSegs: [String], policy: BashPolicy
    ) -> BashPermissionDecision? {
        if let rule = firstMatch(rules: policy.denyRules, command: trimmed, segments: denySegments(ruleSegs)) {
            return .deny(reason: "Blocked by deny rule “\(rule)”.")
        }
        if policy.mode == .manual {
            return .ask(reason: "Manual mode — every command is reviewed individually.")
        }
        if policy.mode == .auto, !policy.judgeEnabled {
            return .allow
        }
        if firstMatch(rules: policy.askRules, command: trimmed, segments: ruleSegs) != nil {
            return .ask(reason: "Matched an ask rule — requires review.")
        }
        let commandKey = decisionKey(for: trimmed)
        if policy.allowRules.contains(where: { decisionKey(for: $0) == commandKey && !commandKey.isEmpty }) {
            return .allow
        }
        return nil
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
    private struct StrictTokenizerState {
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

        mutating func flush() {
            guard hasToken else { return }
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

        mutating func consumeAnsiC(_ ch: Character) {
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
        }

        mutating func consumeQuoted(
            _ quoteChar: Character, chars: [Character], index: inout Int
        ) -> Bool {
            let ch = chars[index]
            if quoteChar == "\"", ch == "\\" {
                guard index + 1 < chars.count else { return false }
                current.append(chars[index + 1])
                index += 2
                return true
            }
            if ch == quoteChar {
                quote = nil
            } else {
                if quoteChar == "\"", ch == "$" {
                    hasDollar = true
                    hasMeta = true
                }
                current.append(ch)
            }
            index += 1
            return true
        }

        mutating func consumeUnquoted(chars: [Character], index: inout Int) {
            let ch = chars[index]
            if ch == " " || ch == "\t" {
                flush()
                index += 1
                return
            }
            if ch == "\\" {
                markNonBare()
                escaped = true
                index += 1
                return
            }
            if ch == "$", index + 1 < chars.count, chars[index + 1] == "'" {
                markNonBare()
                ansiCQuote = true
                index += 2
                return
            }
            if ch == "'" || ch == "\"" {
                markNonBare()
                quote = ch
                index += 1
                return
            }
            recordUnquotedCharacter(ch)
            index += 1
        }

        private mutating func markNonBare() {
            hasToken = true
            isBare = false
        }

        private mutating func recordUnquotedCharacter(_ ch: Character) {
            if !hasToken, Self.isMetaPrefix(ch) { startsWithMeta = true }
            if ch == "$" {
                hasDollar = true
                hasMeta = true
            } else if Self.isExpansionMeta(ch) {
                hasMeta = true
            } else if ch == "<" {
                hasUnquotedLT = true
            }
            hasToken = true
            current.append(ch)
        }

        private static func isMetaPrefix(_ ch: Character) -> Bool {
            ch == "*" || ch == "?" || ch == "[" || ch == "{" || ch == "$"
        }

        private static func isExpansionMeta(_ ch: Character) -> Bool {
            ch == "*" || ch == "?" || ch == "[" || ch == "{" || ch == "~"
        }
    }

    private static func tokenizeStrict(_ text: String) -> [StrictToken]? {
        var state = StrictTokenizerState()
        let chars = Array(text)
        var index = 0
        while index < chars.count {
            if state.ansiCQuote {
                state.consumeAnsiC(chars[index])
                index += 1
            } else if state.escaped {
                state.current.append(chars[index])
                state.escaped = false
                index += 1
            } else if let quoteChar = state.quote {
                guard state.consumeQuoted(quoteChar, chars: chars, index: &index) else { return nil }
            } else {
                state.consumeUnquoted(chars: chars, index: &index)
            }
        }
        guard state.quote == nil, !state.ansiCQuote, !state.escaped else { return nil }
        state.flush()
        return state.tokens
    }

    private static func inputRedirectOperatorEnd(_ token: String) -> String.Index? {
        var index = token.startIndex
        while index < token.endIndex, token[index].isASCII, token[index].isNumber {
            index = token.index(after: index)
        }
        let rest = token[index...]
        for op in ["<<<", "<<", "<&", "<"] where rest.hasPrefix(op) {
            return token.index(index, offsetBy: op.count)
        }
        return nil
    }

    /// Extracts argv tokens AFTER the program word for a gated segment. Fails closed (`nil`) on
    /// unclosed quotes, leading env assignments, unsupported redirects (`<<`, `<<<`, `<&`), or
    /// any unquoted `<` when `allowInputRedirects` is false.
    private static func skipInputRedirect(
        in tokens: [StrictToken], index: inout Int, allowInputRedirects: Bool
    ) -> Bool {
        let token = tokens[index]
        guard allowInputRedirects, token.isBare, let operatorEnd = inputRedirectOperatorEnd(token.value) else {
            return false
        }
        let op = token.value[..<operatorEnd]
        guard !op.hasSuffix("<<"), !op.hasSuffix("<&") else { return false }
        index += 1
        if operatorEnd == token.value.endIndex {
            guard index < tokens.count else { return false }
            index += 1
        }
        return true
    }

    private static func extractGatedArguments(
        from segment: String, allowInputRedirects: Bool
    ) -> [StrictToken]? {
        guard let rawTokens = tokenizeStrict(segment), !rawTokens.isEmpty else { return nil }
        guard let programIndex = findProgramTokenIndex(
            in: rawTokens, allowInputRedirects: allowInputRedirects
        ) else {
            return nil
        }
        var args: [StrictToken] = []
        var index = programIndex + 1
        while index < rawTokens.count {
            let token = rawTokens[index]
            if token.hasUnquotedLessThan {
                guard skipInputRedirect(in: rawTokens, index: &index, allowInputRedirects: allowInputRedirects) else {
                    return nil
                }
                continue
            }
            args.append(token)
            index += 1
        }
        return args
    }

    private static func findProgramTokenIndex(
        in rawTokens: [StrictToken], allowInputRedirects: Bool
    ) -> Int? {
        var index = 0
        while index < rawTokens.count {
            let token = rawTokens[index]
            if token.isBare, isAssignment(token.value) { return nil }
            if token.hasUnquotedLessThan {
                guard skipInputRedirect(in: rawTokens, index: &index, allowInputRedirects: allowInputRedirects) else {
                    return nil
                }
                continue
            }
            return index
        }
        return nil
    }

    private static func validateSortLongFlag(
        _ arg: String, args: [StrictToken], index: inout Int
    ) -> Bool {
        if let equalsIndex = arg.firstIndex(of: "=") {
            let name = String(arg[..<equalsIndex])
            let payload = String(arg[arg.index(after: equalsIndex)...])
            if name == "--check" { return BashConstants.sortReadOnlyCheckPayloads.contains(payload) }
            return BashConstants.sortReadOnlyLongOperandFlags.contains(name) && !payload.isEmpty
        }
        if BashConstants.sortReadOnlyLongNoArgFlags.contains(arg) { return true }
        guard BashConstants.sortReadOnlyLongOperandFlags.contains(arg), index + 1 < args.count else {
            return false
        }
        let operand = args[index + 1]
        guard isValidSortOperand(flag: arg, operand: operand) else { return false }
        index += 1
        return true
    }

    private static func isValidSortOperand(flag: String, operand: StrictToken) -> Bool {
        guard !operand.hasDollarExpansion, !operand.value.isEmpty else { return false }
        if flag == "--key" || flag == "k", operand.value.hasPrefix("-") { return false }
        if flag == "--field-separator" || flag == "t", operand.value.hasPrefix("-"), operand.value != "-" {
            return false
        }
        return true
    }

    static func isReadOnlySortSegment(_ segment: String) -> Bool {
        guard let args = extractGatedArguments(from: segment, allowInputRedirects: true) else {
            return false
        }
        var index = 0
        var optionsEnded = false
        while index < args.count {
            let token = args[index]
            if token.hasDollarExpansion { return false }
            if !optionsEnded, token.value == "--" {
                optionsEnded = true
            } else if !optionsEnded, token.value.hasPrefix("-"), token.value != "-" {
                guard validateSortFlagToken(token.value, args: args, index: &index) else { return false }
            }
            index += 1
        }
        return true
    }

    private static func validateSortFlagToken(
        _ arg: String, args: [StrictToken], index: inout Int
    ) -> Bool {
        if arg.hasPrefix("--") {
            return validateSortLongFlag(arg, args: args, index: &index)
        }
        return validateShortFlagCluster(
            arg,
            noArgFlags: BashConstants.sortReadOnlyShortNoArgFlags,
            operandFlags: BashConstants.sortReadOnlyShortOperandFlags,
            args: args,
            index: &index,
            validateSeparateOperand: { flag, value in
                isValidSortOperand(
                    flag: String(flag),
                    operand: StrictToken(
                        value: value, isBare: true, hasDollarExpansion: false,
                        hasExpansionMeta: false, hasUnquotedLessThan: false, startsWithExpansionMeta: false))
            }
        )
    }

    /// Validates a clustered short-flag token (e.g. `-nr` or `-k2`). Returns `true` when valid
    /// and advances `index` by 1 if a separate operand token was consumed.
    private static func validateShortFlagCluster(
        _ arg: String,
        noArgFlags: Set<Character>,
        operandFlags: Set<Character>,
        args: [StrictToken],
        index: inout Int,
        validateSeparateOperand: (Character, String) -> Bool,
        validateInlineOperand: (Substring) -> Bool = { _ in true }
    ) -> Bool {
        var cursor = arg.index(after: arg.startIndex)
        while cursor < arg.endIndex {
            let ch = arg[cursor]
            if noArgFlags.contains(ch) {
                cursor = arg.index(after: cursor)
                continue
            }
            if operandFlags.contains(ch) {
                let rest = arg[arg.index(after: cursor)...]
                if rest.isEmpty {
                    guard index + 1 < args.count else { return false }
                    let operand = args[index + 1]
                    guard !operand.hasDollarExpansion,
                          !operand.value.isEmpty,
                          validateSeparateOperand(ch, operand.value)
                    else { return false }
                    index += 1
                } else {
                    guard validateInlineOperand(rest) else { return false }
                }
                return true
            }
            return false
        }
        return true
    }

    /// Fail-closed read-only gate for `uniq`: every flag must sit on the pure-read allowlist
    /// AND at most 1 positional argument may be passed (`uniq in.txt out.txt` overwrites
    /// `out.txt` with zero flags and zero `>`).
    private static func isASCIIDigits(_ text: some StringProtocol) -> Bool {
        !text.isEmpty && text.allSatisfy { $0.isASCII && $0.isNumber }
    }

    private static func validateUniqLongFlag(
        _ arg: String, args: [StrictToken], index: inout Int
    ) -> Bool {
        if let equalsIndex = arg.firstIndex(of: "=") {
            let name = String(arg[..<equalsIndex])
            let payload = arg[arg.index(after: equalsIndex)...]
            return BashConstants.uniqReadOnlyLongOperandFlags.contains(name) && isASCIIDigits(payload)
        }
        if BashConstants.uniqReadOnlyLongNoArgFlags.contains(arg) { return true }
        guard BashConstants.uniqReadOnlyLongOperandFlags.contains(arg), index + 1 < args.count else {
            return false
        }
        let operand = args[index + 1]
        guard !operand.hasDollarExpansion, isASCIIDigits(operand.value) else { return false }
        index += 1
        return true
    }

    private static func validateUniqFlagToken(
        _ arg: String, args: [StrictToken], index: inout Int
    ) -> Bool {
        if arg.hasPrefix("--") {
            return validateUniqLongFlag(arg, args: args, index: &index)
        }
        return validateShortFlagCluster(
            arg,
            noArgFlags: BashConstants.uniqReadOnlyShortNoArgFlags,
            operandFlags: BashConstants.uniqReadOnlyShortOperandFlags,
            args: args,
            index: &index,
            validateSeparateOperand: { _, value in isASCIIDigits(value) },
            validateInlineOperand: { rest in isASCIIDigits(rest) }
        )
    }

    static func isReadOnlyUniqSegment(_ segment: String) -> Bool {
        guard let args = extractGatedArguments(from: segment, allowInputRedirects: true) else {
            return false
        }
        var index = 0
        var optionsEnded = false
        var positionalCount = 0
        while index < args.count {
            let token = args[index]
            if token.hasDollarExpansion { return false }
            if !optionsEnded, token.value == "--" {
                optionsEnded = true
            } else if !optionsEnded, token.value.hasPrefix("-"), token.value != "-" {
                guard validateUniqFlagToken(token.value, args: args, index: &index) else { return false }
            } else {
                guard !token.hasExpansionMeta else { return false }
                positionalCount += 1
                guard positionalCount <= 1 else { return false }
            }
            index += 1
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
        return args.dropFirst().allSatisfy(isSafeNodeCheckOperand)
    }

    private static func isSafeNodeCheckOperand(_ token: StrictToken) -> Bool {
        !token.hasDollarExpansion && !token.value.isEmpty
            && !token.value.hasPrefix("-") && !token.startsWithExpansionMeta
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
