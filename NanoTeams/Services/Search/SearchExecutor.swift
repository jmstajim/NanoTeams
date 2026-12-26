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
    private struct SearchBudget {
        let effectiveMaxResults: Int
        let effectiveOffset: Int
        let collectTarget: Int
        let collectBudget: Int
        let perQueryCap: Int
    }

    private static func computeSearchBudget(input: SearchExecutorInput) -> SearchBudget {
        let effectiveMaxResults = max(1, min(input.maxResults, maxAllowedResults))
        let effectiveOffset = min(max(0, input.offset), maxAllowedOffset)
        let collectTarget = effectiveOffset + effectiveMaxResults
        let collectBudget = collectTarget + 1
        let queryCount = max(1, input.queries.count)
        let perQueryCap = max(1, (collectBudget + queryCount - 1) / queryCount)
        return SearchBudget(
            effectiveMaxResults: effectiveMaxResults,
            effectiveOffset: effectiveOffset,
            collectTarget: collectTarget,
            collectBudget: collectBudget,
            perQueryCap: perQueryCap
        )
    }

    private static func compileRegexes(for input: SearchExecutorInput) throws -> [NSRegularExpression?] {
        let options: NSRegularExpression.Options = input.caseSensitive ? [] : [.caseInsensitive]
        return try input.queries.map { query in
            guard input.mode == .regex else { return nil }
            do {
                return try NSRegularExpression(pattern: query, options: options)
            } catch {
                throw SearchExecutorError.regexCompileFailed(
                    query: query, message: error.localizedDescription
                )
            }
        }
    }

    private static func isListMode(_ queries: [String]) -> Bool {
        !queries.isEmpty && queries.allSatisfy {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    private static func internalRelativePrefix(workFolderRoot: URL, internalDir: URL?) -> String? {
        internalDir.flatMap { directory -> String? in
            let rootComponents = workFolderRoot.standardizedFileURL.pathComponents
            let dirComponents = directory.standardizedFileURL.pathComponents
            guard dirComponents.count > rootComponents.count,
                  Array(dirComponents.prefix(rootComponents.count)) == rootComponents
            else { return nil }
            return dirComponents.dropFirst(rootComponents.count).joined(separator: "/")
        }
    }

    private static func resolveWalkRoots(
        input: SearchExecutorInput
    ) throws -> (roots: [SearchDirectoryWalker.Root], missingPaths: [String]) {
        guard let paths = input.paths, !paths.isEmpty else {
            return ([.entry(url: input.workFolderRoot)], [])
        }
        var roots: [SearchDirectoryWalker.Root] = []
        var missingPaths: [String] = []
        for path in paths {
            let resolved = try input.resolver.resolveFileURL(relativePath: path)
            if input.fileManager.fileExists(atPath: resolved.path) {
                roots.append(.entry(url: resolved))
            } else {
                missingPaths.append(path)
            }
        }
        if roots.isEmpty && !missingPaths.isEmpty {
            throw SearchExecutorError.pathsNotFound(missingPaths)
        }
        return (roots, missingPaths)
    }

    private static func makeWalker(
        input: SearchExecutorInput,
        roots: [SearchDirectoryWalker.Root],
        compiledGlob: CompiledGlob?,
        listMode: Bool,
        collectTarget: Int
    ) -> SearchDirectoryWalker {
        let canonicalRootReal = SandboxPathResolver.canonicalPath(input.workFolderRoot.path)
        let internalCanonicalReal = input.internalDir.map { SandboxPathResolver.canonicalPath($0.path) }
        let internalRelPrefix = internalRelativePrefix(
            workFolderRoot: input.workFolderRoot, internalDir: input.internalDir)
        let canonicalDefaultStorage = SandboxPathResolver.canonicalPath(NTMSPaths.defaultStorageURL.path)
        let isDefaultStorageMode = canonicalRootReal == canonicalDefaultStorage
            || SandboxPathResolver.isWithin(realPath: canonicalRootReal, realContainer: canonicalDefaultStorage)
        let hasScopedPaths = input.paths.map { !$0.isEmpty } ?? false
        let skipTopLevelNanoteams = !hasScopedPaths && !isDefaultStorageMode
        return SearchDirectoryWalker(
            fileManager: input.fileManager,
            workFolderRoot: input.workFolderRoot,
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
    }

    private static func assembleCombinedMatches(
        results: SearchScanResults, plan: SearchScanPlan
    ) -> [SearchMatch] {
        guard !plan.countOnly else { return [] }
        var combined: [SearchMatch] = []
        combined.reserveCapacity(min(results.totalMatchCount, plan.collectBudget))
        var heads = Array(repeating: 0, count: results.perQueryMatches.count)
        let pass1Limits = results.perQueryMatches.map { min($0.count, plan.perQueryCap) }
        appendFairShareMatches(
            buckets: results.perQueryMatches, limits: pass1Limits,
            budget: plan.collectBudget, heads: &heads, into: &combined)
        appendRemainingMatches(
            buckets: results.perQueryMatches,
            budget: plan.collectBudget, heads: &heads, into: &combined)
        return combined
    }

    private static func appendFairShareMatches(
        buckets: [[SearchMatch]],
        limits: [Int],
        budget: Int,
        heads: inout [Int],
        into combined: inout [SearchMatch]
    ) {
        while combined.count < budget {
            var progressed = false
            for queryIndex in buckets.indices {
                guard combined.count < budget else { return }
                guard heads[queryIndex] < limits[queryIndex] else { continue }
                combined.append(buckets[queryIndex][heads[queryIndex]])
                heads[queryIndex] += 1
                progressed = true
            }
            if !progressed { return }
        }
    }

    private static func appendRemainingMatches(
        buckets: [[SearchMatch]],
        budget: Int,
        heads: inout [Int],
        into combined: inout [SearchMatch]
    ) {
        for queryIndex in buckets.indices {
            while combined.count < budget, heads[queryIndex] < buckets[queryIndex].count {
                combined.append(buckets[queryIndex][heads[queryIndex]])
                heads[queryIndex] += 1
            }
            guard combined.count < budget else { return }
        }
    }

    private static func pageSlice<T>(_ all: [T], offset: Int, maxResults: Int) -> [T] {
        let start = min(offset, all.count)
        let end = min(start + maxResults, all.count)
        return Array(all[start..<end])
    }

    private static func computeFilenameMatches(
        input: SearchExecutorInput,
        visitedPaths: [String],
        listMode: Bool,
        budget: SearchBudget,
        regexes: [NSRegularExpression?],
        warnings: inout [String]
    ) -> [FilenameMatch] {
        if listMode {
            return pageSlice(
                FilenameMatcher.matchAll(candidates: visitedPaths, limit: budget.collectBudget),
                offset: budget.effectiveOffset,
                maxResults: budget.effectiveMaxResults
            )
        }
        guard budget.effectiveOffset == 0 else { return [] }
        let all = FilenameMatcher.match(
            candidates: visitedPaths,
            queries: input.queries,
            limit: budget.effectiveMaxResults + 1,
            mode: input.mode,
            regexes: input.caseSensitive ? nil : regexes
        )
        if all.count > budget.effectiveMaxResults {
            warnings.append(
                "filename_matches capped at \(budget.effectiveMaxResults); narrow the query or pass file_glob")
        }
        return Array(all.prefix(budget.effectiveMaxResults))
    }

    private static func appendContentWarnings(
        input: SearchExecutorInput,
        listMode: Bool,
        plan: SearchScanPlan,
        results: SearchScanResults,
        combinedCount: Int,
        visitedCount: Int,
        filenameMatchCount: Int,
        effectiveOffset: Int,
        into warnings: inout [String]
    ) {
        guard !listMode else { return }
        let noContentHits = plan.countOnly ? (results.totalMatchCount == 0) : (combinedCount == 0)
        if noContentHits, effectiveOffset == 0 {
            warnings.append(emptyContentNotice(
                fileGlob: input.fileGlob,
                scopedPaths: input.paths,
                filesRead: results.stats.filesRead,
                candidates: visitedCount,
                skippedCount: results.skipped.count,
                binaryCount: results.skippedBinaryCount,
                filenameMatchCount: filenameMatchCount,
                query: input.queries.first,
                mode: input.mode
            ))
        }
        if input.mode == .regex, !input.caseSensitive,
           input.queries.contains(where: Self.hasCaseSensitiveCharacterClass) {
            warnings.append(
                "mode: regex ran case-insensitively — pass case_sensitive: true for exact letter case"
            )
        }
    }

    private static func computeOutputCounts(
        listMode: Bool,
        plan: SearchScanPlan,
        results: SearchScanResults,
        rosterTruncated: Bool,
        hasMoreFileCounts: Bool,
        hasMoreContent: Bool,
        effectiveOffset: Int,
        filenameMatchCount: Int,
        combinedCount: Int,
        pagedFileCount: Int,
        pageMatchCount: Int
    ) -> (truncated: Bool, totalMatches: Int?, pageCount: Int) {
        let truncated: Bool
        if listMode {
            truncated = rosterTruncated
        } else if plan.countOnly {
            truncated = hasMoreFileCounts
        } else {
            truncated = hasMoreContent
        }
        let totalMatches = computeTotalMatches(
            listMode: listMode,
            countOnly: plan.countOnly,
            totalMatchCount: results.totalMatchCount,
            truncated: truncated,
            perQueryBucketSaturated: results.perQueryBucketSaturated,
            effectiveOffset: effectiveOffset,
            filenameMatchCount: filenameMatchCount,
            combinedCount: combinedCount
        )
        let pageCount: Int
        if listMode {
            pageCount = filenameMatchCount
        } else if plan.countOnly {
            pageCount = pagedFileCount
        } else {
            pageCount = pageMatchCount
        }
        return (truncated, totalMatches, pageCount)
    }

    private static func computeTotalMatches(
        listMode: Bool,
        countOnly: Bool,
        totalMatchCount: Int,
        truncated: Bool,
        perQueryBucketSaturated: Bool,
        effectiveOffset: Int,
        filenameMatchCount: Int,
        combinedCount: Int
    ) -> Int? {
        if countOnly { return totalMatchCount }
        if truncated || perQueryBucketSaturated || effectiveOffset > 0 { return nil }
        return listMode ? filenameMatchCount : combinedCount
    }

    @concurrent
    static func run(_ input: SearchExecutorInput) async throws -> SearchExecutorOutput {
        var results = SearchScanResults(queryCount: input.queries.count)
        let compiledGlob: CompiledGlob? = try input.fileGlob.map {
            results.stats.globCompilations += 1
            return try CompiledGlob(glob: $0, caseInsensitive: true)
        }
        let budget = computeSearchBudget(input: input)
        let regexes = try compileRegexes(for: input)
        let listMode = isListMode(input.queries)
        let plan = SearchScanPlan(
            needles: input.queries.map(LineScanner.CompiledNeedle.init),
            regexes: regexes,
            contextBefore: input.contextBefore,
            contextAfter: input.contextAfter,
            perQueryCap: budget.perQueryCap,
            collectBudget: budget.collectBudget,
            asciiFoldMatchesLocale: LineScanner.asciiFoldMatchesLocale,
            resolver: input.resolver,
            caseSensitive: input.caseSensitive,
            countOnly: input.countOnly && !listMode
        )
        let (roots, missingPaths) = try resolveWalkRoots(input: input)
        var walker = makeWalker(
            input: input, roots: roots, compiledGlob: compiledGlob,
            listMode: listMode, collectTarget: budget.collectTarget)
        let visitedPaths = await executeWalk(
            walker: &walker, listMode: listMode, plan: plan,
            queryCount: input.queries.count,
            concurrency: max(1, input.scanConcurrency ?? Self.defaultScanConcurrency),
            into: &results)
        let combined = assembleCombinedMatches(results: results, plan: plan)
        let page = plan.countOnly ? [] : pageSlice(
            combined, offset: budget.effectiveOffset, maxResults: budget.effectiveMaxResults)
        let pagedFileCounts = plan.countOnly
            ? pageSlice(results.fileCounts, offset: budget.effectiveOffset, maxResults: budget.effectiveMaxResults)
            : []
        var warnings = missingPaths.map { "path not found: \($0) — check the path spelling" }
        let filenameMatches = computeFilenameMatches(
            input: input, visitedPaths: visitedPaths, listMode: listMode,
            budget: budget, regexes: regexes, warnings: &warnings)
        appendContentWarnings(
            input: input, listMode: listMode, plan: plan, results: results,
            combinedCount: combined.count, visitedCount: visitedPaths.count,
            filenameMatchCount: filenameMatches.count, effectiveOffset: budget.effectiveOffset,
            into: &warnings)
        let counts = computeOutputCounts(
            listMode: listMode, plan: plan, results: results,
            rosterTruncated: walker.rosterTruncated,
            hasMoreFileCounts: plan.countOnly && (budget.effectiveOffset + pagedFileCounts.count < results.fileCounts.count),
            hasMoreContent: combined.count > budget.collectTarget,
            effectiveOffset: budget.effectiveOffset,
            filenameMatchCount: filenameMatches.count, combinedCount: combined.count,
            pagedFileCount: pagedFileCounts.count, pageMatchCount: page.count)
        return SearchExecutorOutput(
            matches: page,
            skipped: results.skipped,
            skippedBinaryCount: results.skippedBinaryCount,
            truncated: counts.truncated,
            filenameMatches: filenameMatches,
            totalMatches: counts.totalMatches,
            pageCount: counts.pageCount,
            warnings: warnings + results.documentWarnings,
            fileCounts: pagedFileCounts,
            hitFiles: plan.countOnly ? results.fileCounts.count : nil,
            stats: results.stats
        )
    }

    private static func executeWalk(
        walker: inout SearchDirectoryWalker,
        listMode: Bool,
        plan: SearchScanPlan,
        queryCount: Int,
        concurrency: Int,
        into results: inout SearchScanResults
    ) async -> [String] {
        if listMode {
            while let step = walker.next() {
                if case .skip(let entry) = step.event { results.skipped.append(entry) }
            }
            results.stats.dirsEnumerated = walker.dirsEnumerated
            return walker.visitedPaths
        }
        let outcome = await runScan(
            walker: &walker, plan: plan, queryCount: queryCount,
            concurrency: concurrency, into: &results)
        return outcome.visitedPaths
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
        let scope = emptyContentScope(fileGlob: fileGlob, scopedPaths: scopedPaths)
        let head = emptyContentHeadline(filesRead: filesRead, candidates: candidates, scope: scope)
        var clauses = [head]
        appendEmptyContentClauses(
            skippedCount: skippedCount,
            binaryCount: binaryCount,
            filenameMatchCount: filenameMatchCount,
            into: &clauses
        )
        if filesRead > 0, let query, let hint = queryShapeHint(query: query, mode: mode) {
            clauses.append(hint)
        }
        return clauses.joined(separator: "; ")
    }

    private static func formatFileCount(_ count: Int) -> String {
        count == 1 ? "1 file" : "\(count) files"
    }

    private static func emptyContentScope(fileGlob: String?, scopedPaths: [String]?) -> String {
        var scope = ""
        if let fileGlob { scope += " matching file_glob '\(fileGlob)'" }
        if let scopedPaths, !scopedPaths.isEmpty {
            scope += " under \(scopedPaths.joined(separator: ", "))"
        }
        return scope
    }

    private static func emptyContentHeadline(filesRead: Int, candidates: Int, scope: String) -> String {
        if filesRead > 0 { return "no line matched in \(formatFileCount(filesRead)) searched\(scope)" }
        if candidates > 0 { return "no file could be searched\(scope)" }
        if scope.isEmpty { return "no file was searched: the work folder holds no readable file" }
        return "no file was searched: nothing\(scope)"
    }

    private static func appendEmptyContentClauses(
        skippedCount: Int, binaryCount: Int, filenameMatchCount: Int, into clauses: inout [String]
    ) {
        if skippedCount > 0 {
            clauses.append("\(formatFileCount(skippedCount)) could not be read — see skipped_files")
        }
        if binaryCount > 0 {
            clauses.append("\(formatFileCount(binaryCount)) skipped as binary")
        }
        if filenameMatchCount > 0 {
            clauses.append(
                "\(formatFileCount(filenameMatchCount)) matched by name instead — see filename_matches")
        }
    }

    static func queryShapeHint(query: String, mode: SearchMode) -> String? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if mode == .regex { return regexModeShapeHint(query: query) }
        return substringModeShapeHint(query: query, trimmed: trimmed)
    }

    private static func regexModeShapeHint(query: String) -> String? {
        guard query.contains("\n") || query.contains("\\n") || query.contains("(?s)") else { return nil }
        return "search scans one line at a time so multi-line patterns with \\n never match — split into single-line queries"
    }

    private static func substringModeShapeHint(query: String, trimmed: String) -> String? {
        if hasUnambiguousRegexSyntax(trimmed) {
            return "query ran as a literal substring — pass mode: \"regex\" to interpret regex syntax"
        }
        if query.contains(" AND ") || query.contains(" OR ") {
            return "query ran as a literal substring (AND/OR are not boolean operators) — search one keyword per call or pass mode: \"regex\" with |"
        }
        if trimmed.count >= 3, trimmed.hasPrefix("\""), trimmed.hasSuffix("\"") {
            return "query ran as a literal substring including the quotes — omit quotes unless matching them literally"
        }
        if trimmed.split(whereSeparator: \.isWhitespace).count >= 2 {
            return "query ran as a single literal phrase — try a shorter single keyword"
        }
        return nil
    }

    private static let unambiguousRegexTokens = [
        ".*", ".+", "\\b", "\\s", "\\d", "\\w", "(?", "|",
    ]

    private static func isRegexIdentifierScalar(_ scalar: Unicode.Scalar) -> Bool {
        isASCIILower(scalar) || isASCIIUpper(scalar) || scalar == "_"
    }

    private static func isASCIILower(_ scalar: Unicode.Scalar) -> Bool { scalar >= "a" && scalar <= "z" }
    private static func isASCIIUpper(_ scalar: Unicode.Scalar) -> Bool { scalar >= "A" && scalar <= "Z" }
    private static func isASCIIDigit(_ scalar: Unicode.Scalar) -> Bool { scalar >= "0" && scalar <= "9" }

    private static func hasAnchoredIdentifier(_ scalars: [Unicode.Scalar]) -> Bool {
        guard scalars.count >= 2 else { return false }
        let startsWithAnchor = scalars[0] == "^" && isRegexIdentifierScalar(scalars[1])
        let endsWithAnchor = scalars[scalars.count - 1] == "$" && isRegexIdentifierScalar(scalars[scalars.count - 2])
        return startsWithAnchor || endsWithAnchor
    }

    private static func isIsolatedRange(
        in scalars: [Unicode.Scalar],
        dashAt dashIndex: Int,
        innerStart: Int,
        innerEnd: Int,
        classifier: (Unicode.Scalar) -> Bool
    ) -> Bool {
        let lower = scalars[dashIndex - 1]
        let upper = scalars[dashIndex + 1]
        guard classifier(lower), classifier(upper), lower <= upper else { return false }
        let previous = dashIndex - 1 > innerStart ? scalars[dashIndex - 2] : nil
        let next = dashIndex + 2 < innerEnd ? scalars[dashIndex + 2] : nil
        return !(previous.map(classifier) ?? false) && !(next.map(classifier) ?? false)
    }

    private static func hasUnambiguousBracketRange(
        in scalars: [Unicode.Scalar], innerStart: Int, innerEnd: Int
    ) -> Bool {
        let innerCount = innerEnd - innerStart
        if innerCount >= 2, scalars[innerStart] == "^" { return true }
        guard innerCount >= 3 else { return false }
        for dashIndex in (innerStart + 1)..<(innerEnd - 1) where scalars[dashIndex] == "-" {
            if isIsolatedRange(in: scalars, dashAt: dashIndex, innerStart: innerStart, innerEnd: innerEnd, classifier: isASCIILower)
                || isIsolatedRange(in: scalars, dashAt: dashIndex, innerStart: innerStart, innerEnd: innerEnd, classifier: isASCIIUpper)
                || isIsolatedRange(in: scalars, dashAt: dashIndex, innerStart: innerStart, innerEnd: innerEnd, classifier: isASCIIDigit) {
                return true
            }
        }
        return false
    }

    private static func hasUnambiguousRegexSyntax(_ query: String) -> Bool {
        if unambiguousRegexTokens.contains(where: { query.contains($0) }) { return true }
        let scalars = Array(query.unicodeScalars)
        guard !scalars.isEmpty else { return false }
        if hasAnchoredIdentifier(scalars) { return true }
        var index = 0
        while index < scalars.count {
            guard scalars[index] == "[",
                  let closeIndex = scalars[(index + 1)...].firstIndex(of: "]")
            else {
                index += 1
                continue
            }
            if hasUnambiguousBracketRange(in: scalars, innerStart: index + 1, innerEnd: closeIndex) {
                return true
            }
            index = closeIndex + 1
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
        var cursor = skipCharacterClassPrefix(scalars, after: openIndex)
        var upperMask: UInt32 = 0
        var lowerMask: UInt32 = 0
        var closed = false
        while cursor < scalars.count {
            if scalars[cursor] == "]" {
                closed = true
                cursor += 1
                break
            }
            cursor = consumeCharacterClassItem(
                scalars, at: cursor, upperMask: &upperMask, lowerMask: &lowerMask)
        }
        return (cursor, closed && upperMask != 0 && upperMask != lowerMask)
    }

    private static func skipCharacterClassPrefix(
        _ scalars: [Unicode.Scalar], after openIndex: Int
    ) -> Int {
        var cursor = openIndex + 1
        if cursor < scalars.count, scalars[cursor] == "^" { cursor += 1 }
        if cursor < scalars.count, scalars[cursor] == "]" { cursor += 1 }
        return cursor
    }

    private static func consumeCharacterClassItem(
        _ scalars: [Unicode.Scalar],
        at cursor: Int,
        upperMask: inout UInt32,
        lowerMask: inout UInt32
    ) -> Int {
        let scalar = scalars[cursor]
        if scalar == "\\" { return cursor + 2 }
        if scalar == "[", cursor + 1 < scalars.count, scalars[cursor + 1] == ":" {
            let posix = advancePastPOSIXClass(scalars, from: cursor + 2)
            if posix.isUpper { upperMask |= (UInt32(1) << 26) - 1 }
            return posix.nextIndex
        }
        if isCharacterClassRange(scalars, at: cursor) {
            let startValue = scalar.value
            let endValue = scalars[cursor + 2].value
            if startValue <= endValue {
                addASCIILetterBits(startValue...endValue, upperMask: &upperMask, lowerMask: &lowerMask)
            }
            return cursor + 3
        }
        addASCIILetterBits(scalar.value...scalar.value, upperMask: &upperMask, lowerMask: &lowerMask)
        return cursor + 1
    }

    private static func isCharacterClassRange(_ scalars: [Unicode.Scalar], at cursor: Int) -> Bool {
        cursor + 2 < scalars.count && scalars[cursor + 1] == "-"
            && scalars[cursor + 2] != "]" && scalars[cursor + 2] != "\\"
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
