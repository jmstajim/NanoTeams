import Foundation

/// Stateless matcher that finds files whose name or relative path matches a
/// set of query terms. Used by both the plain `SearchTool` path (against the
/// FS-walked file roster) and the exploratory-search path (against
/// `SearchIndex.files`) so basename/path-match semantics live in exactly one
/// place.
///
/// Inputs are assumed pre-filtered by `WalkSkipRules` and the internal-dir
/// exclusion — both call sites already apply them upstream. Keeping this
/// matcher free of FS knowledge is what makes it trivially unit-testable.
nonisolated enum FilenameMatcher {

    /// For each candidate path, succeeds when ANY query term matches the
    /// basename or full relative path:
    /// - In `.regex` mode → matches via `NSRegularExpression` (pre-compiled when
    ///   supplied via `regexes`, or compiled case-insensitively on the fly). An
    ///   explicit `nil` slot in `regexes` falls back to substring/glob matching so
    ///   exploratory search can mix a regex query 0 with literal expanded terms.
    /// - In `.substring` mode:
    ///   - If the term contains `*` → case-insensitive glob anchored to the
    ///     candidate (basename first, then full path).
    ///   - Otherwise → `localizedCaseInsensitiveContains` against basename then
    ///     full path.
    ///
    /// Returns at most `limit` results. Basename hits sort before path-only
    /// hits; ties broken lexicographically. Dedupes by path so a candidate
    /// matching multiple query terms only appears once.
    ///
    /// Empty / whitespace-only query terms are skipped — the expand pipeline
    /// passes the original literal query alongside its tokens, and a literal
    /// like `"team meeting"` would otherwise be a substring nobody types.
    static func match(
        candidates: [String],
        queries: [String],
        limit: Int,
        mode: SearchMode = .substring,
        regexes: [NSRegularExpression?]? = nil
    ) -> [FilenameMatch] {
        guard limit > 0 else { return [] }
        let prepared = prepareQueries(queries, mode: mode, regexes: regexes)
        guard !prepared.isEmpty else { return [] }
        let asciiFoldOK = LineScanner.asciiFoldMatchesLocale

        var seen: Set<String> = []
        var basenameHits: [FilenameMatch] = []
        var pathHits: [FilenameMatch] = []
        for path in candidates where seen.insert(path).inserted {
            guard let hit = matchCandidate(path: path, prepared: prepared, asciiFoldOK: asciiFoldOK) else {
                continue
            }
            if hit.matched_on == .basename {
                basenameHits.append(hit)
            } else {
                pathHits.append(hit)
            }
        }

        basenameHits.sort { $0.path < $1.path }
        pathHits.sort { $0.path < $1.path }
        var combined = basenameHits
        combined.append(contentsOf: pathHits)
        if combined.count > limit {
            combined.removeLast(combined.count - limit)
        }
        return combined
    }

    private static func prepareQueries(
        _ queries: [String],
        mode: SearchMode,
        regexes: [NSRegularExpression?]?
    ) -> [PreparedQuery] {
        var prepared: [PreparedQuery] = []
        prepared.reserveCapacity(queries.count)
        for (index, rawQuery) in queries.enumerated() {
            if let query = prepareSingleQuery(
                rawQuery: rawQuery, index: index, mode: mode, regexes: regexes
            ) {
                prepared.append(query)
            }
        }
        return prepared
    }

    private static func prepareSingleQuery(
        rawQuery: String,
        index: Int,
        mode: SearchMode,
        regexes: [NSRegularExpression?]?
    ) -> PreparedQuery? {
        let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard mode == .regex else { return PreparedQuery(trimmed) }
        if let regexes {
            if index < regexes.count, let regex = regexes[index] {
                return PreparedQuery(regex: regex, original: trimmed)
            }
            return PreparedQuery(trimmed)
        }
        guard let regex = try? NSRegularExpression(pattern: rawQuery, options: [.caseInsensitive]) else {
            return nil
        }
        return PreparedQuery(regex: regex, original: trimmed)
    }

    private static func basenameByteOffset(in path: String) -> Int {
        let offsetIndex = path.utf8.lastIndex(of: UInt8(ascii: "/"))
            .map { path.utf8.index(after: $0) } ?? path.utf8.startIndex
        return path.utf8.distance(from: path.utf8.startIndex, to: offsetIndex)
    }

    private static func matchCandidate(
        path: String,
        prepared: [PreparedQuery],
        asciiFoldOK: Bool
    ) -> FilenameMatch? {
        let basenameStart = basenameByteOffset(in: path)
        var pathMatched = false
        for query in prepared {
            if query.matches(path: path, fromByteOffset: basenameStart, asciiFoldOK: asciiFoldOK) {
                return FilenameMatch(path: path, matched_on: .basename)
            }
            if !pathMatched, query.matches(path: path, fromByteOffset: 0, asciiFoldOK: asciiFoldOK) {
                pathMatched = true
            }
        }
        return pathMatched ? FilenameMatch(path: path, matched_on: .path) : nil
    }

    /// Roster mode: return every candidate (deduped, lexicographically sorted,
    /// capped at `limit`) as a `.basename` match. Used by the empty-query "list
    /// files" path in `SearchExecutor`, where the walk has already glob-filtered
    /// the candidates and there is no query term to match against — so every
    /// visited path is, by construction, a hit.
    ///
    /// Kept separate from `match(...)` on purpose: that matcher's "skip empty
    /// query terms" contract (`:34-37`) is load-bearing for the exploratory
    /// path (which always carries a non-empty original query). Folding "empty
    /// query = match all" into `match` would silently widen it there.
    static func matchAll(candidates: [String], limit: Int) -> [FilenameMatch] {
        guard limit > 0 else { return [] }
        var seen: Set<String> = []
        var hits: [FilenameMatch] = []
        for path in candidates {
            guard seen.insert(path).inserted else { continue }
            hits.append(FilenameMatch(path: path, matched_on: .basename))
        }
        hits.sort { $0.path < $1.path }
        if hits.count > limit {
            hits.removeLast(hits.count - limit)
        }
        return hits
    }

    // MARK: - Private

    /// One query term, with its regex/glob compiled and its bytes folded up front.
    private struct PreparedQuery {
        let original: String
        /// Non-nil when running in `.regex` mode for this term.
        let regex: NSRegularExpression?
        /// Non-nil when the term contains `*` (in `.substring` mode). Compiled once, not once per candidate.
        /// Auto-globbing keys on `*` ONLY so code queries like `isReady?` or `items[0]` stay literal.
        let glob: CompiledGlob?
        /// True when a `*`-bearing term failed glob compilation; forces fail-closed (matches nothing).
        let failedGlob: Bool
        let needle: LineScanner.CompiledNeedle

        init(_ query: String) {
            original = query
            regex = nil
            if query.contains("*") {
                if let compiled = try? CompiledGlob(glob: query, caseInsensitive: true) {
                    glob = compiled
                    failedGlob = false
                } else {
                    glob = nil
                    failedGlob = true
                }
            } else {
                glob = nil
                failedGlob = false
            }
            needle = LineScanner.CompiledNeedle(query)
        }

        init(regex: NSRegularExpression, original: String) {
            self.original = original
            self.regex = regex
            self.glob = nil
            self.failedGlob = false
            self.needle = LineScanner.CompiledNeedle(original)
        }

        /// Matches against `path` starting at `byteOffset` — 0 for the whole relative path, or
        /// the basename's offset to test just the last component.
        ///
        /// Same fast/slow split as the content scanner: the byte path is authoritative only when
        /// BOTH sides are pure ASCII, because ICU folds `ß`→`ss` and U+212A→`k` and treats
        /// `e`+combining-acute as a single non-`e` grapheme.
        func matches(path: String, fromByteOffset byteOffset: Int, asciiFoldOK: Bool) -> Bool {
            if let regex {
                let candidate = candidateSlice(path: path, fromByteOffset: byteOffset)
                return regex.firstMatch(
                    in: candidate, options: [], range: NSRange(candidate.startIndex..., in: candidate)
                ) != nil
            }
            if failedGlob { return false }
            if let glob {
                return glob.matches(candidateSlice(path: path, fromByteOffset: byteOffset))
            }
            if needle.isEmpty { return false }
            if needle.isASCII, asciiFoldOK, let matched = matchASCII(path: path, fromByteOffset: byteOffset) {
                return matched
            }
            return candidateSlice(path: path, fromByteOffset: byteOffset)
                .localizedCaseInsensitiveContains(original)
        }

        private func candidateSlice(path: String, fromByteOffset byteOffset: Int) -> String {
            byteOffset == 0 ? path : String(suffixBytes(of: path, from: byteOffset))
        }

        private func matchASCII(path: String, fromByteOffset byteOffset: Int) -> Bool? {
            var matched: Bool?
            path.utf8.withContiguousStorageIfAvailable { buffer in
                guard let base = buffer.baseAddress, byteOffset <= buffer.count else { return }
                var byteIndex = byteOffset
                while byteIndex < buffer.count {
                    if LineScanner.leadByteNeedsICU(base[byteIndex]) { return }
                    byteIndex += 1
                }
                matched = needle.foldedBytes.withUnsafeBufferPointer { needleBuffer in
                    LineScanner.asciiContains(
                        haystack: base + byteOffset, count: buffer.count - byteOffset,
                        needle: needleBuffer.baseAddress!, needleCount: needleBuffer.count)
                }
            }
            return matched
        }

        /// A path is always valid UTF-8 and `byteOffset` always lands just after a `/`, so the
        /// suffix is a well-formed scalar boundary.
        private func suffixBytes(of path: String, from byteOffset: Int) -> Substring {
            let index = path.utf8.index(path.utf8.startIndex, offsetBy: byteOffset)
            return Substring(path.utf8[index...])
        }
    }
}

/// Anchored glob compiler shared by `FilenameMatcher`, `SearchExecutor`'s `file_glob`,
/// and `ListFilesTool`'s `name_glob`. Supports `*`, `?`, `[...]` / `[!...]` / `[^...]`, and
/// bounded `{a,b,c}` brace alternation (max nesting 2, max 32 expanded alternatives), failing
/// closed with `SearchExecutorError.invalidFileGlob` on unclosed `{`/`[` or exceeded bounds.
nonisolated struct CompiledGlob {
    static let maxBraceNestingDepth = 2
    static let maxExpandedAlternatives = 32

    private let regex: NSRegularExpression

    /// Sentinel reserved for tests that need the invalid-glob path deterministically.
    ///
    /// The rejection comes from the explicit `throw` below and NOTHING else — that guard is
    /// load-bearing, not belt-and-braces. The trailing `*` keeps `PreparedQuery.init` routing the
    /// sentinel through `CompiledGlob` in `FilenameMatcher.match`.
    ///
    /// Pinned by `ESearchFilenameMatcherTailTests`.
    #if DEBUG
    static let _testUncompilableGlobSentinel = "\0__bad_glob__*"
    #endif

    /// Compiles a basename glob supporting `*`, `?`, `[abc]`/`[!abc]`/`[^abc]`, and `{a,b}`.
    /// Defaults to case-insensitive matching for macOS APFS parity.
    init(glob: String, caseInsensitive: Bool = true) throws {
        #if DEBUG
        if glob == Self._testUncompilableGlobSentinel {
            throw SearchExecutorError.invalidFileGlob(
                pattern: glob, message: "test sentinel — pattern intentionally rejected"
            )
        }
        #endif
        var parser = GlobParser(glob: glob, chars: Array(glob))
        let pattern = try parser.parseTopLevel()
        var options: NSRegularExpression.Options = []
        if caseInsensitive { options.insert(.caseInsensitive) }
        do {
            regex = try NSRegularExpression(pattern: "^\(pattern)$", options: options)
        } catch {
            throw SearchExecutorError.invalidFileGlob(
                pattern: glob, message: error.localizedDescription
            )
        }
    }

    func matches(_ name: String) -> Bool {
        regex.firstMatch(in: name, options: [], range: NSRange(name.startIndex..., in: name)) != nil
    }

    private struct GlobParser {
        let glob: String
        let chars: [Character]
        var index: Int = 0

        mutating func parseTopLevel() throws -> String {
            let (pattern, _) = try parseSequence(stopAtBraceClose: false, braceDepth: 0)
            return pattern
        }

        private mutating func parseSequence(
            stopAtBraceClose: Bool,
            braceDepth: Int
        ) throws -> (regex: String, alternatives: Int) {
            var out = ""
            var alternatives = 1
            while index < chars.count {
                let character = chars[index]
                if stopAtBraceClose && (character == "," || character == "}") { break }
                if character == "{" {
                    let group = try parseValidatedBraceGroup(
                        currentAlternatives: alternatives, braceDepth: braceDepth + 1)
                    alternatives = group.alternatives
                    out += group.regex
                    continue
                }
                out += try parseSequenceAtom(character)
            }
            return (out, alternatives)
        }

        private mutating func parseValidatedBraceGroup(
            currentAlternatives: Int, braceDepth: Int
        ) throws -> (regex: String, alternatives: Int) {
            let (groupRegex, groupAlternatives) = try parseBraceGroup(braceDepth: braceDepth)
            let (product, overflow) = currentAlternatives.multipliedReportingOverflow(by: groupAlternatives)
            guard !overflow, product <= CompiledGlob.maxExpandedAlternatives else {
                throw SearchExecutorError.invalidFileGlob(
                    pattern: glob,
                    message: "brace expansion exceeds \(CompiledGlob.maxExpandedAlternatives) alternatives"
                )
            }
            return (groupRegex, product)
        }

        private mutating func parseSequenceAtom(_ character: Character) throws -> String {
            switch character {
            case "*":
                index += 1
                return ".*"
            case "?":
                index += 1
                return "."
            case "[":
                return try parseCharacterClass()
            case "}":
                throw SearchExecutorError.invalidFileGlob(
                    pattern: glob, message: "unmatched closing brace '}'"
                )
            default:
                index += 1
                return Self.escapeRegexChar(character)
            }
        }

        private mutating func parseBraceGroup(
            braceDepth: Int
        ) throws -> (regex: String, alternatives: Int) {
            guard braceDepth <= CompiledGlob.maxBraceNestingDepth else {
                throw SearchExecutorError.invalidFileGlob(
                    pattern: glob,
                    message: "brace nesting exceeds \(CompiledGlob.maxBraceNestingDepth) levels"
                )
            }
            index += 1 // consume '{'
            var branches: [String] = []
            var totalAlts = 0

            while true {
                let (branchRegex, branchAlts) = try parseSequence(
                    stopAtBraceClose: true, braceDepth: braceDepth
                )
                totalAlts += branchAlts
                guard totalAlts <= CompiledGlob.maxExpandedAlternatives else {
                    throw SearchExecutorError.invalidFileGlob(
                        pattern: glob,
                        message: "brace expansion exceeds \(CompiledGlob.maxExpandedAlternatives) alternatives"
                    )
                }
                branches.append(branchRegex)

                guard index < chars.count else {
                    throw SearchExecutorError.invalidFileGlob(
                        pattern: glob, message: "unclosed brace '{'"
                    )
                }
                if chars[index] == "," {
                    index += 1
                    continue
                }
                if chars[index] == "}" {
                    index += 1
                    break
                }
            }
            return ("(?:" + branches.joined(separator: "|") + ")", totalAlts)
        }

        private mutating func parseCharacterClass() throws -> String {
            var out = try openCharacterClass()
            var hasContent = false
            var closed = false
            while index < chars.count {
                let character = chars[index]
                if character == "]" {
                    let result = try consumeClosingBracket(hasContent: hasContent, into: &out)
                    if result == .closed {
                        closed = true
                        break
                    }
                    hasContent = true
                    continue
                }
                hasContent = true
                appendEscapedClassCharacter(character, into: &out)
                index += 1
            }
            guard closed else {
                throw SearchExecutorError.invalidFileGlob(
                    pattern: glob, message: "unclosed character class '['"
                )
            }
            return out + "]"
        }

        private enum BracketOutcome { case closed, literal }

        private mutating func openCharacterClass() throws -> String {
            index += 1
            guard index < chars.count else {
                throw SearchExecutorError.invalidFileGlob(
                    pattern: glob, message: "unclosed character class '['")
            }
            var out = "["
            if chars[index] == "!" || chars[index] == "^" {
                out += "^"
                index += 1
            }
            guard index < chars.count else {
                throw SearchExecutorError.invalidFileGlob(
                    pattern: glob, message: "unclosed character class '['")
            }
            return out
        }

        private mutating func consumeClosingBracket(
            hasContent: Bool, into out: inout String
        ) throws -> BracketOutcome {
            if hasContent {
                index += 1
                return .closed
            }
            guard chars[(index + 1)...].contains("]") else {
                throw SearchExecutorError.invalidFileGlob(
                    pattern: glob, message: "empty character class '[]'")
            }
            out += "\\]"
            index += 1
            return .literal
        }

        private func appendEscapedClassCharacter(_ character: Character, into out: inout String) {
            switch character {
            case "\\", "[", "&", "^":
                out += "\\"
                out.append(character)
            default:
                out.append(character)
            }
        }

        private static func escapeRegexChar(_ ch: Character) -> String {
            switch ch {
            case "\\", ".", "+", "*", "?", "(", ")", "|", "[", "]", "{", "}", "^", "$":
                return "\\" + String(ch)
            default:
                return String(ch)
            }
        }
    }
}
