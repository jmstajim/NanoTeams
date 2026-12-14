import Foundation

/// Stateless grep engine shared by plain `SearchTool.handle` and the broad-
/// search processor in `LLMExecutionService+ExploratorySearch`.
///
/// Round-robin fan-out across `queries`: for N terms, each query gets
/// `ceil(maxResults / N)` slots in pass 1; a second greedy pass fills any
/// leftover budget. Dedup key is `(path, line)`. Matches from the first query
/// (the original LLM query) come first, expanded terms follow in order.
nonisolated enum SearchExecutor {

    // MARK: - Paging bounds

    /// Upper bound on `maxResults`, i.e. the largest page a caller may request.
    ///
    /// Sourced from `AppDefaults` rather than from `ExploratorySearchPayload.maxAllowedResults`,
    /// which is the TOOL layer's clamp for the same setting. Reading it from here made a pure
    /// `Services/Search` engine depend on a `Services/Tools` DTO for its own budget — and the
    /// inconsistency was visible in one file, since `maxAllowedOffset` right below was local.
    /// Both aliases now point at the one setting the Settings stepper edits.
    static let maxAllowedResults = AppDefaults.searchMaxResultsMax

    /// Upper bound on `offset`, i.e. how deep into the result set a caller may page.
    ///
    /// The number of PAGES is deliberately unbounded — only the page SIZE is capped. This exists
    /// solely to keep the paging arithmetic away from `Int` overflow; a billion matches deep is
    /// unreachable by any real corpus, so it never truncates a legitimate request.
    static let maxAllowedOffset = 1_000_000_000

    // MARK: - Scan width

    /// How many candidate files are scanned at once by default.
    ///
    /// The 8 is a MEMORY bound, not a throughput one: `maxSearchableFileBytes` is 16 MB and each
    /// in-flight scan holds one file resident, so this width admits `8 x 16 MB = 128 MB` where
    /// the sequential version held one file. Raising it to 32 would quietly authorise 512 MB —
    /// and three independent sources can be searching at once (a role's tool batch, a meeting
    /// turn, the Autovisor), so the real ceiling is a multiple of this.
    ///
    /// `activeProcessorCount` is the other half: on a 4-core machine 8 workers would only add
    /// context switches to a workload that is already I/O-and-CPU bound per file.
    static var defaultScanConcurrency: Int {
        min(8, max(1, ProcessInfo.processInfo.activeProcessorCount))
    }

    /// `@concurrent` is the difference between a parallel scan and a parallel scan that still
    /// blocks the UI.
    ///
    /// This project builds with `SWIFT_APPROACHABLE_CONCURRENCY = YES`, and one of the five
    /// features that turns on is SE-0461: a `nonisolated async` function runs on the CALLER's
    /// executor, not the global one. The plain tool path reaches here from inside
    /// `Task.detached`, so it was already off the main actor — but the exploratory path calls
    /// `runPlainExecutor` from `LLMExecutionService`, which is `@MainActor`, so the whole
    /// whole-tree grep ran on the main thread. `@concurrent` states the requirement once, at the
    /// engine, instead of asking every caller to remember it. Pinned by
    /// `SearchExecutorParallelEquivalenceTests.testRun_calledFromTheMainActor_walksOffTheMainThread`.
    @concurrent
    static func run(_ input: SearchExecutorInput) async throws -> SearchExecutorOutput {
        // All mutable per-run state — matches, counters, skips, stats — lives in one value so the
        // walk and the extracted per-file scan share it explicitly rather than through implicit
        // capture. See `SearchScanResults`.
        var results = SearchScanResults(queryCount: input.queries.count)

        // Compile `file_glob` ONCE. Doubles as the pre-validation that used to live here: without
        // it a malformed glob fail-closes on every candidate and the envelope carries zero hits
        // with no signal that the user's glob is the problem.
        //
        // `nil` means "no glob supplied" and is checked with `?? true` at the three filter sites.
        // The old code passed `input.fileGlob ?? "*"` into a function that re-escaped and
        // re-compiled `^.*$` for EVERY walked file — ~10 ms per search on a 1500-file tree, paid
        // even when the caller never asked for a glob.
        let compiledGlob: CompiledGlob? = try input.fileGlob.map {
            results.stats.globCompilations += 1
            return try CompiledGlob(glob: $0, caseInsensitive: true)
        }

        // MARK: - Budget: page size, offset, per-query caps

        // Clamp HERE, at the single choke point every caller passes through. The exploratory path
        // clamps in `ExploratorySearchPayload.init`, but the plain path handed the LLM's raw
        // integer straight down, which made three failures reachable:
        //   `max_results: Int.max` -> trap (see `perQueryCap` below)
        //   `max_results: 0`       -> `totalMatches() >= 0` true on the first check, so a silent
        //                             empty result with `truncated: false`
        //   `max_results: -5`      -> `truncated = (0 >= -5)` true on an empty result
        let effectiveMaxResults = max(
            1, min(input.maxResults, maxAllowedResults))
        // The page COUNT is unbounded — only the page SIZE is capped — so `offset` is not clamped
        // to any small value. It IS bounded away from the top of `Int` so the downstream
        // arithmetic cannot overflow: `offset: Int.max` made `offset + maxResults` TRAP, and a
        // trap is not catchable by `ToolErrorHandler`, so one malformed tool call took the app
        // down.
        //
        // The bound has REAL HEADROOM rather than sitting exactly at `Int.max - maxResults - 1`.
        // That tighter version still trapped, one step further along: `perQueryCap` computes
        // `collectBudget + queryCount - 1`, which is left-associative, so `collectBudget + 1`
        // overflows before the `- 1` can bring it back. A billion matches deep is unreachable by
        // any real corpus (a billion pages of 300), so the headroom costs nothing.
        let effectiveOffset = min(max(0, input.offset), maxAllowedOffset)
        // How many matches must be COLLECTED before the page can be cut. The extra +1 is what
        // makes `has_more` honest without walking the whole tree.
        let collectTarget = effectiveOffset + effectiveMaxResults
        let collectBudget = collectTarget + 1

        // Cap per query = max(1, ceil(maxResults / N))
        let queryCount = max(1, input.queries.count)
        // Integer ceiling division. The old `Int(Double(maxResults).rounded(.up))` TRAPPED on
        // `max_results: Int.max` — `Double(Int.max)` rounds to exactly 2^63, one past `Int.max`,
        // and a trap is not catchable by `ToolErrorHandler`. `effectiveMaxResults` already closes
        // that, but keep the arithmetic integer-only so no future caller can re-open it.
        let perQueryCap = max(1, (collectBudget + queryCount - 1) / queryCount)

        // MARK: - Query compilation

        // Pre-compile regexes (if needed) once per query. Default to case-insensitive unless
        // `input.caseSensitive == true` (parity with substring mode and macOS APFS).
        let regexOptions: NSRegularExpression.Options = input.caseSensitive ? [] : [.caseInsensitive]
        let regexes: [NSRegularExpression?] = try input.queries.map { q in
            guard input.mode == .regex else { return nil }
            do {
                return try NSRegularExpression(pattern: q, options: regexOptions)
            } catch {
                throw SearchExecutorError.regexCompileFailed(
                    query: q, message: error.localizedDescription
                )
            }
        }

        // Compile each query's byte form once per run rather than re-inspecting it per line.
        let needles: [LineScanner.CompiledNeedle] = input.queries.map {
            LineScanner.CompiledNeedle($0)
        }
        // Read `Locale.current` ONCE. Turkic locales fold ASCII I/i differently from a plain
        // A-Z table, so the byte fast path is disabled wholesale there.
        let asciiFoldMatchesLocale = LineScanner.asciiFoldMatchesLocale

        // List mode: an all-empty query set means "enumerate files, don't grep".
        // The `!isEmpty` guard is load-bearing: `[].allSatisfy` is vacuously TRUE, so an empty
        // query array stays a zero-result search rather than enumerating the whole tree.
        let listMode = !input.queries.isEmpty && input.queries.allSatisfy {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }

        // Everything the per-file scan reads, frozen for the run.
        let plan = SearchScanPlan(
            needles: needles,
            regexes: regexes,
            contextBefore: input.contextBefore,
            contextAfter: input.contextAfter,
            perQueryCap: perQueryCap,
            collectBudget: collectBudget,
            asciiFoldMatchesLocale: asciiFoldMatchesLocale,
            resolver: input.resolver,
            caseSensitive: input.caseSensitive,
            countOnly: input.countOnly && !listMode
        )

        // MARK: - Walk scope

        let fm = input.fileManager
        let workFolderRoot = input.workFolderRoot
        // The root's REAL path for the symlink-containment check in the walk. Resolved ONCE, as a
        // string, because the comparison is a text compare on both sides: URL normalisation
        // strips `/private` from a path that exists and keeps it on one that does not, so a root
        // and a target normalised that way disagree exactly when the link dangles (#384).
        let canonicalRootReal = SandboxPathResolver.canonicalPath(workFolderRoot.path)
        let internalDir = input.internalDir
        // The internal dir expressed as a work-folder-relative prefix, computed ONCE. The walk
        // then excludes it with a string compare instead of calling
        // `SandboxPathResolver.isWithin` (two `standardizedFileURL` normalisations plus two
        // `pathComponents` arrays) on every single entry.
        //
        // `nil` when the internal dir is absent OR lies outside the root — in the latter case
        // nothing the walk enumerates can be inside it, so "no prefix" is the correct answer.
        // Canonical internal dir, for the symlink check in the walk. The relative-prefix
        // exclusion below cannot see a link that reaches it under another name.
        let internalCanonicalReal = internalDir.map { SandboxPathResolver.canonicalPath($0.path) }
        let internalRelPrefix: String? = internalDir.flatMap { dir -> String? in
            let rootComponents = workFolderRoot.standardizedFileURL.pathComponents
            let dirComponents = dir.standardizedFileURL.pathComponents
            guard dirComponents.count > rootComponents.count,
                  Array(dirComponents.prefix(rootComponents.count)) == rootComponents
            else { return nil }
            return dirComponents.dropFirst(rootComponents.count).joined(separator: "/")
        }

        // MARK: - Walk scope and stop conditions

        // Where the walk starts. Resolution throws first (an escaping or `.nanoteams/internal`
        // entry stays a sandbox/restricted refusal before existence is checked).
        var roots: [SearchDirectoryWalker.Root] = []
        var missingPaths: [String] = []
        if let paths = input.paths, !paths.isEmpty {
            for p in paths {
                let resolved = try input.resolver.resolveFileURL(relativePath: p)
                if fm.fileExists(atPath: resolved.path) {
                    roots.append(.entry(url: resolved))
                } else {
                    missingPaths.append(p)
                }
            }
            if roots.isEmpty && !missingPaths.isEmpty {
                throw SearchExecutorError.pathsNotFound(missingPaths)
            }
        } else {
            roots = [.entry(url: workFolderRoot)]
        }

        let canonicalDefaultStorage = SandboxPathResolver.canonicalPath(NTMSPaths.defaultStorageURL.path)
        let isDefaultStorageMode = canonicalRootReal == canonicalDefaultStorage
            || SandboxPathResolver.isWithin(realPath: canonicalRootReal, realContainer: canonicalDefaultStorage)
        let skipTopLevelNanoteams = (input.paths == nil || input.paths?.isEmpty == true) && !isDefaultStorageMode

        var walker = SearchDirectoryWalker(
            fileManager: fm,
            workFolderRoot: workFolderRoot,
            canonicalRootReal: canonicalRootReal,
            internalCanonicalReal: internalCanonicalReal,
            internalRelPrefix: internalRelPrefix,
            hidden: SearchDirectoryWalker.Hidden(resolver: input.resolver),
            compiledGlob: compiledGlob,
            listMode: listMode,
            collectTarget: collectTarget,
            roots: roots,
            skipTopLevelNanoteams: skipTopLevelNanoteams
        )

        // MARK: - Drive the walk

        // Files the walk enumerated and would have grepped — fed to `FilenameMatcher` after the
        // walk so name/path matches can be returned alongside content matches in one tool call.
        // Bounded by the same content budget that gates the walk, so on saturated searches the
        // filename hit list reflects "what we walked" rather than the entire tree.
        var visitedPaths: [String]
        // Set once list mode discovers a distinct candidate BEYOND `maxResults`. Distinguishes
        // "stopped early, more exist" from "finished with exactly maxResults" so `truncated` is
        // never a false positive on a roster that happens to equal the cap.
        var rosterTruncated: Bool

        if listMode {
            // Nothing to scan, so nothing to parallelise: the walker's own `rosterTruncated` is
            // the whole stop condition and the loop is the sequential walk, verbatim.
            while let step = walker.next() {
                if case .skip(let entry) = step.event { results.skipped.append(entry) }
            }
            results.stats.dirsEnumerated = walker.dirsEnumerated
            visitedPaths = walker.visitedPaths
            rosterTruncated = walker.rosterTruncated
        } else {
            let outcome = await runScan(
                walker: &walker,
                plan: plan,
                queryCount: input.queries.count,
                concurrency: max(1, input.scanConcurrency ?? Self.defaultScanConcurrency),
                into: &results
            )
            visitedPaths = outcome.visitedPaths
            rosterTruncated = walker.rosterTruncated
        }

        // MARK: - Assemble and cut the page

        // Two-pass assembly (matching the class doc):
        // Pass 1 (fair share): round-robin across buckets, taking up to `plan.perQueryCap` from
        // each bucket (`q0` first) so no single prolific query crowds out rarer terms.
        // Pass 2 (greedy drain): fill any remaining budget from `q0`, then `q1`, ... up to
        // `plan.collectBudget` so sparse secondary queries never starve the page.
        var combined: [SearchMatch] = []
        if !plan.countOnly {
            combined.reserveCapacity(min(results.totalMatchCount, plan.collectBudget))
            var heads = Array(repeating: 0, count: results.perQueryMatches.count)
            let pass1Limits = results.perQueryMatches.map { min($0.count, plan.perQueryCap) }
            pass1: while combined.count < plan.collectBudget {
                var progress = false
                for qIdx in results.perQueryMatches.indices {
                    if combined.count >= plan.collectBudget { break pass1 }
                    guard heads[qIdx] < pass1Limits[qIdx] else { continue }
                    combined.append(results.perQueryMatches[qIdx][heads[qIdx]])
                    heads[qIdx] += 1
                    progress = true
                }
                if !progress { break }
            }
            pass2: for qIdx in results.perQueryMatches.indices {
                while combined.count < plan.collectBudget,
                      heads[qIdx] < results.perQueryMatches[qIdx].count {
                    combined.append(results.perQueryMatches[qIdx][heads[qIdx]])
                    heads[qIdx] += 1
                }
                if combined.count >= plan.collectBudget { break pass2 }
            }
        }

        // Cut the requested page out of an assembled list. An `offset` past the end yields an
        // empty page rather than an error — the caller paged off the end, which is not a failure.
        func pageSlice<T>(_ all: [T]) -> [T] {
            let start = min(effectiveOffset, all.count)
            let end = min(start + effectiveMaxResults, all.count)
            return Array(all[start..<end])
        }

        let page = plan.countOnly ? [] : pageSlice(combined)
        let hasMoreContent = combined.count > collectTarget
        let pagedFileCounts = plan.countOnly ? pageSlice(results.fileCounts) : []
        let hasMoreFileCounts = plan.countOnly
            && (effectiveOffset + pagedFileCounts.count < results.fileCounts.count)

        // Filename matches.
        //
        // In LIST mode the roster IS the result, so it is the list `offset` walks.
        //
        // In CONTENT mode names are an orientation aid returned ALONGSIDE `matches`, and they
        // are deliberately NOT paged. `offset` advances over exactly one list and the caller is
        // told to advance it by `count`; paging both in lockstep — the shape this replaces — is
        // unsound the moment the two lists differ in length. A query with 3 content hits and 400
        // name hits returned names[0..<300] on page 1, whereupon the caller advanced by
        // `count == 3` and got names[3..<303] — 297 of them for the second time.
        var warnings: [String] = missingPaths.map {
            "path not found: \($0) — check the path spelling"
        }
        let filenameMatches: [FilenameMatch]
        if listMode {
            filenameMatches = pageSlice(
                FilenameMatcher.matchAll(candidates: visitedPaths, limit: plan.collectBudget))
        } else if effectiveOffset == 0 {
            // One past the cap, so the cut is detectable rather than silent.
            let all = FilenameMatcher.match(
                candidates: visitedPaths,
                queries: input.queries,
                limit: effectiveMaxResults + 1,
                mode: input.mode,
                regexes: input.caseSensitive ? nil : regexes
            )
            filenameMatches = Array(all.prefix(effectiveMaxResults))
            if all.count > effectiveMaxResults {
                warnings.append(
                    "filename_matches capped at \(effectiveMaxResults); narrow the query or pass file_glob")
            }
        } else {
            // Page 2+: names already went out with page 1. Repeating them every page is noise.
            filenameMatches = []
        }

        // R1.8.7 — an empty result must be STATED. `matches: []` is a fact about the ENVELOPE
        // that a 7–32B model reads as a fact about the corpus, and the two are not the same: a
        // glob that admitted no file, a scope of unreadable binaries, and a tree that genuinely
        // holds no such line all render as the same empty array, and the model answers all three
        // by re-issuing the call with a different spelling. The sentence rides `meta.warnings` —
        // the channel the `filename_matches` cap above already uses — so no new field appears in
        // the envelope and nothing is paid on a search that DID find something.
        //
        // List mode is excluded because there an empty `matches` is the normal shape: the result
        // is `filename_matches`. Pages past the first are excluded because an empty page 3 means
        // the caller paged off the end, which the absent cursor already says.
        let noContentHits = plan.countOnly ? (results.totalMatchCount == 0) : combined.isEmpty
        if !listMode, noContentHits, effectiveOffset == 0 {
            warnings.append(emptyContentNotice(
                fileGlob: input.fileGlob,
                scopedPaths: input.paths,
                filesRead: results.stats.filesRead,
                candidates: visitedPaths.count,
                skippedCount: results.skipped.count,
                binaryCount: results.skippedBinaryCount,
                filenameMatchCount: filenameMatches.count,
                query: input.queries.first,
                mode: input.mode
            ))
        }

        if !listMode, input.mode == .regex, !input.caseSensitive,
           input.queries.contains(where: Self.hasCaseSensitiveCharacterClass) {
            warnings.append(
                "mode: regex ran case-insensitively — pass case_sensitive: true for exact letter case"
            )
        }

        let truncated = listMode ? rosterTruncated : (plan.countOnly ? hasMoreFileCounts : hasMoreContent)

        // Exact ONLY when nothing was cut anywhere — page boundary, per-query cap, or roster cap —
        // except in `count_only` mode, which always walks the full scope and knows the exact total
        // even while paging `file_counts`.
        let totalMatches: Int?
        if plan.countOnly {
            totalMatches = results.totalMatchCount
        } else if truncated || results.perQueryBucketSaturated || effectiveOffset > 0 {
            totalMatches = nil
        } else {
            totalMatches = listMode ? filenameMatches.count : combined.count
        }

        let pageCount: Int
        if listMode {
            pageCount = filenameMatches.count
        } else if plan.countOnly {
            pageCount = pagedFileCounts.count
        } else {
            pageCount = page.count
        }

        return SearchExecutorOutput(
            matches: page,
            skipped: results.skipped,
            skippedBinaryCount: results.skippedBinaryCount,
            truncated: truncated,
            filenameMatches: filenameMatches,
            totalMatches: totalMatches,
            pageCount: pageCount,
            warnings: warnings + results.documentWarnings,
            fileCounts: pagedFileCounts,
            hitFiles: plan.countOnly ? results.fileCounts.count : nil,
            stats: results.stats
        )
    }

    /// The one sentence a content search with no hits gets to say about ITSELF.
    ///
    /// Pure and separate from the walk so the wording can be pinned without a work folder. It
    /// describes the SCOPE that was actually read rather than restating the emptiness, because
    /// "we read 37 files and none held that line" and "the glob admitted nothing" are different
    /// facts with different repairs, and the envelope renders them identically.
    ///
    /// Field names appear only where they point at something the caller can still read in this
    /// same envelope (`skipped_files`, `filename_matches`); the levers themselves (`file_glob`,
    /// `paths`) are named as the arguments the caller passed, not explained — the schema already
    /// carries their descriptions.
    static func emptyContentNotice(
        fileGlob: String?,
        scopedPaths: [String]?,
        filesRead: Int,
        candidates: Int,
        skippedCount: Int,
        binaryCount: Int,
        filenameMatchCount: Int,
        query: String? = nil,
        mode: SearchMode = .substring
    ) -> String {
        func fileCount(_ n: Int) -> String { n == 1 ? "1 file" : "\(n) files" }

        var scope = ""
        if let fileGlob { scope += " matching file_glob '\(fileGlob)'" }
        if let scopedPaths, !scopedPaths.isEmpty {
            scope += " under \(scopedPaths.joined(separator: ", "))"
        }

        let head: String
        if filesRead > 0 {
            head = "no line matched in \(fileCount(filesRead)) searched\(scope)"
        } else if candidates > 0 {
            // Candidates existed but none was readable — the skip clauses below say why.
            head = "no file could be searched\(scope)"
        } else if scope.isEmpty {
            head = "no file was searched: the work folder holds no readable file"
        } else {
            head = "no file was searched: nothing\(scope)"
        }

        var clauses = [head]
        if skippedCount > 0 {
            clauses.append("\(fileCount(skippedCount)) could not be read — see skipped_files")
        }
        if binaryCount > 0 {
            clauses.append("\(fileCount(binaryCount)) skipped as binary")
        }
        if filenameMatchCount > 0 {
            clauses.append(
                "\(fileCount(filenameMatchCount)) matched by name instead — see filename_matches")
        }
        if filesRead > 0, let query, let hint = queryShapeHint(query: query, mode: mode) {
            clauses.append(hint)
        }
        return clauses.joined(separator: "; ")
    }

    /// At most one Playbook-safe query-shape diagnostic clause for a zero-hit search where at
    /// least one file was actually read. Names only `search`'s own arguments (`mode`, `query`).
    static func queryShapeHint(query: String, mode: SearchMode) -> String? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // Tier 1: multi-line regex pattern (search scans one line at a time).
        if mode == .regex {
            if query.contains("\n") || query.contains("\\n") || query.contains("(?s)") {
                return "search scans one line at a time so multi-line patterns with \\n never match — split into single-line queries"
            }
            return nil
        }

        // Tier 2: unambiguous regex syntax in substring mode (never bare `(` or `[`).
        if hasUnambiguousRegexSyntax(trimmed) {
            return "query ran as a literal substring — pass mode: \"regex\" to interpret regex syntax"
        }

        // Tier 3: boolean AND/OR operators in substring mode.
        if query.contains(" AND ") || query.contains(" OR ") {
            return "query ran as a literal substring (AND/OR are not boolean operators) — search one keyword per call or pass mode: \"regex\" with |"
        }

        // Tier 4: wrapped in matching double quotes (len >= 3).
        if trimmed.count >= 3, trimmed.hasPrefix("\""), trimmed.hasSuffix("\"") {
            return "query ran as a literal substring including the quotes — omit quotes unless matching them literally"
        }

        // Tier 5: multi-word literal phrase (>= 2 whitespace-separated tokens).
        if trimmed.split(whereSeparator: \.isWhitespace).count >= 2 {
            return "query ran as a single literal phrase — try a shorter single keyword"
        }

        return nil
    }

    private static let unambiguousRegexTokens = [
        ".*", ".+", "\\b", "\\s", "\\d", "\\w", "(?", "|",
    ]

    private static func hasUnambiguousRegexSyntax(_ query: String) -> Bool {
        if unambiguousRegexTokens.contains(where: { query.contains($0) }) {
            return true
        }
        let scalars = Array(query.unicodeScalars)
        guard !scalars.isEmpty else { return false }

        func isIdent(_ s: Unicode.Scalar) -> Bool {
            (s >= "a" && s <= "z") || (s >= "A" && s <= "Z") || s == "_"
        }
        func isLower(_ s: Unicode.Scalar) -> Bool { s >= "a" && s <= "z" }
        func isUpper(_ s: Unicode.Scalar) -> Bool { s >= "A" && s <= "Z" }
        func isDigit(_ s: Unicode.Scalar) -> Bool { s >= "0" && s <= "9" }

        if scalars.count >= 2, scalars[0] == "^", isIdent(scalars[1]) {
            return true
        }
        if scalars.count >= 2, scalars[scalars.count - 1] == "$", isIdent(scalars[scalars.count - 2]) {
            return true
        }

        var i = 0
        while i < scalars.count {
            if scalars[i] == "[" {
                var j = i + 1
                while j < scalars.count && scalars[j] != "]" { j += 1 }
                if j < scalars.count {
                    let innerStart = i + 1
                    let innerCount = j - innerStart
                    if innerCount >= 2, scalars[innerStart] == "^" {
                        return true
                    }
                    if innerCount >= 3 {
                        var k = innerStart
                        while k + 2 < j {
                            if scalars[k + 1] == "-" {
                                let a = scalars[k]
                                let b = scalars[k + 2]
                                let prev: Unicode.Scalar? = k > innerStart ? scalars[k - 1] : nil
                                let next: Unicode.Scalar? = (k + 3) < j ? scalars[k + 3] : nil
                                let lowerRange = isLower(a) && isLower(b) && a <= b
                                    && !(prev.map(isLower) ?? false) && !(next.map(isLower) ?? false)
                                let upperRange = isUpper(a) && isUpper(b) && a <= b
                                    && !(prev.map(isUpper) ?? false) && !(next.map(isUpper) ?? false)
                                let digitRange = isDigit(a) && isDigit(b) && a <= b
                                    && !(prev.map(isDigit) ?? false) && !(next.map(isDigit) ?? false)
                                if lowerRange || upperRange || digitRange { return true }
                            }
                            k += 1
                        }
                    }
                    i = j + 1
                    continue
                }
            }
            i += 1
        }
        return false
    }

    /// True when a regex `query` carries an unescaped character class (`[...]`) containing
    /// explicit uppercase ASCII letters or ranges whose case-folded set differs from the
    /// class's lowercase ASCII letters (e.g. `[A-Z]`, `[A-F]`, `[^.#a-zA-F]`, `[^.a-gA-Z]`).
    /// Symmetric classes (`[A-Za-z]`, `[Tt]`), lowercase-only classes (`[a-z]`), escaped
    /// metaclasses (`[\S\D\W]`), and patterns opting into `(?-i)` return `false`.
    static func hasCaseSensitiveCharacterClass(_ query: String) -> Bool {
        guard !query.contains("(?-i)") else { return false }
        let scalars = Array(query.unicodeScalars)
        var i = 0
        while i < scalars.count {
            if scalars[i] == "\\" {
                i += 2
                continue
            }
            guard scalars[i] == "[" else {
                i += 1
                continue
            }
            let (nextIndex, hasAsymmetricUpper) = scanCharacterClassForUppercase(scalars, openIndex: i)
            if hasAsymmetricUpper { return true }
            i = nextIndex
        }
        return false
    }

    private static func scanCharacterClassForUppercase(
        _ scalars: [Unicode.Scalar],
        openIndex: Int
    ) -> (nextIndex: Int, hasAsymmetricUpper: Bool) {
        var j = openIndex + 1
        if j < scalars.count, scalars[j] == "^" { j += 1 }
        if j < scalars.count, scalars[j] == "]" { j += 1 }

        var upperMask: UInt32 = 0
        var lowerMask: UInt32 = 0
        var closed = false

        while j < scalars.count {
            let s = scalars[j]
            if s == "]" {
                closed = true
                j += 1
                break
            }
            if s == "\\" {
                j += 2
                continue
            }
            if s == "[", j + 1 < scalars.count, scalars[j + 1] == ":" {
                let posix = advancePastPOSIXClass(scalars, from: j + 2)
                if posix.isUpper { upperMask |= (UInt32(1) << 26) - 1 }
                j = posix.nextIndex
                continue
            }
            if j + 2 < scalars.count, scalars[j + 1] == "-", scalars[j + 2] != "]", scalars[j + 2] != "\\" {
                let startVal = s.value
                let endVal = scalars[j + 2].value
                if startVal <= endVal {
                    addASCIILetterBits(startVal...endVal, upperMask: &upperMask, lowerMask: &lowerMask)
                }
                j += 3
                continue
            }
            addASCIILetterBits(s.value...s.value, upperMask: &upperMask, lowerMask: &lowerMask)
            j += 1
        }

        return (j, closed && upperMask != 0 && upperMask != lowerMask)
    }

    private static func advancePastPOSIXClass(
        _ scalars: [Unicode.Scalar],
        from nameStart: Int
    ) -> (nextIndex: Int, isUpper: Bool) {
        var k = nameStart
        while k + 1 < scalars.count, !(scalars[k] == ":" && scalars[k + 1] == "]") {
            k += 1
        }
        let isUpper = k + 1 < scalars.count
            && String(String.UnicodeScalarView(scalars[nameStart..<k])) == "upper"
        return (min(k + 2, scalars.count), isUpper)
    }

    private static func addASCIILetterBits(
        _ range: ClosedRange<UInt32>,
        upperMask: inout UInt32,
        lowerMask: inout UInt32
    ) {
        let upperLo = max(range.lowerBound, 65)
        let upperHi = min(range.upperBound, 90)
        if upperLo <= upperHi {
            let count = upperHi - upperLo + 1
            upperMask |= ((UInt32(1) << count) - 1) << (upperLo - 65)
        }
        let lowerLo = max(range.lowerBound, 97)
        let lowerHi = min(range.upperBound, 122)
        if lowerLo <= lowerHi {
            let count = lowerHi - lowerLo + 1
            lowerMask |= ((UInt32(1) << count) - 1) << (lowerLo - 97)
        }
    }
}
