import Foundation

/// Extension for handling `exploratory: true` signals emitted by `SearchTool`.
/// Pipeline:
/// 1. Read feature gates from the delegate.
/// 2. Await the search index (or fall back to plain search on failure).
/// 3. Call `delegate.expandSearchQuery(...)` to get semantic expansion terms
///    via the local vector index (per-token vectors + one whole-phrase
///    `/v1/embeddings` call).
/// 4. Match the index's file NAMES against the same term list.
/// 5. Run `SearchExecutor` over [original] + expanded terms, across the whole tree.
/// 6. Overwrite the interim "exploring" envelope with the final result.
///
/// Step 4 used to be a posting intersection that narrowed step 5's walk to the files the index
/// said held those words. It was dropped with the postings themselves (2026-09-11): the grep
/// was going to run over `[query] + expanded` either way, and narrowing it to an index
/// allow-list made the index a GATE — a file it cannot read (outside the extension allow-list,
/// over 1 MB, a `.pbxproj`) could never be returned even when the word is right there in it.
/// Recall went up, not down. Measured cost of the unconstrained grep: 301 ms parallel over this
/// work folder.
extension LLMExecutionService {

    @discardableResult
    func appendExploratorySearchResult(
        result: ToolExecutionResult,
        toolCallID: UUID,
        stepID: String,
        taskID: Int,
        conversationMessages: inout [ChatMessage],
        tracker: ToolCallTracker? = nil
    ) async -> Bool {
        guard case .exploratorySearch(let payload) = result.signal else { return false }
        guard let delegate else { return false }
        let started = ContinuousClock.now
        guard let workFolderRoot = delegate.workFolderURL else {
            await finalizeEnvelope(
                envelope: ExploratorySearchEnvelope.make(
                    payload: payload,
                    expanded: [],
                    output: .empty,
                    hitFilesCount: 0,
                    filenameMatches: [],
                    expansionError: "no_work_folder",
                    searchError: nil,
                    exploratoryDisabled: false
                ),
                isError: false,
                result: result,
                toolCallID: toolCallID,
                stepID: stepID,
                taskID: taskID,
                conversationMessages: &conversationMessages,
                tracker: tracker,
                durationMS: (ContinuousClock.now - started).milliseconds
            )
            return false
        }

        let internalDir = NTMSPaths(workFolderRoot: workFolderRoot).internalDir
        let resolver = SandboxPathResolver(workFolderRoot: workFolderRoot, internalDir: internalDir)

        // Feature disabled → plain search with a marker envelope + warning.
        if !delegate.exploratorySearchEnabled {
            let plain = await runPlainExecutor(
                workFolderRoot: workFolderRoot,
                resolver: resolver,
                internalDir: internalDir,
                payload: payload
            )
            return await finalizePlainOutcome(
                plain: plain,
                payload: payload,
                expanded: [],
                filenameMatches: plain.output.filenameMatches,
                expansionError: nil,
                exploratoryDisabled: true,
                result: result,
                toolCallID: toolCallID,
                stepID: stepID,
                taskID: taskID,
                started: started,
                conversationMessages: &conversationMessages,
                tracker: tracker
            )
        }

        // Await the index (coordinator may be building). `nil` → fall back.
        // Distinguish "default storage, architecturally unsupported" from
        // "real folder, coordinator-returned-nil (true bug)" so the LLM can
        // see which branch fired.
        guard let index = await delegate.awaitSearchIndex() else {
            let plain = await runPlainExecutor(
                workFolderRoot: workFolderRoot,
                resolver: resolver,
                internalDir: internalDir,
                payload: payload
            )
            let expansionReason = delegate.hasRealWorkFolder
                ? "index_unavailable"
                : "exploratory_unsupported_default_storage"
            return await finalizePlainOutcome(
                plain: plain,
                payload: payload,
                expanded: [],
                filenameMatches: plain.output.filenameMatches,
                expansionError: expansionReason,
                exploratoryDisabled: false,
                result: result,
                toolCallID: toolCallID,
                stepID: stepID,
                taskID: taskID,
                started: started,
                conversationMessages: &conversationMessages,
                tracker: tracker
            )
        }

        // Semantic expansion via the precomputed vector index. Per-token hits
        // (zero network) + whole-phrase embedding (one /v1/embeddings call)
        // surface related vocab tokens. Unlike the old LLM-based expansion,
        // failures here are mostly `unavailableReason` (index missing /
        // building / model not loaded), with the original query still
        // producing useful results via the plain grep.
        let queryTokens = TokenExtractor.extractTokens(from: payload.query)
        let expansion = await delegate.expandSearchQuery(
            query: payload.query,
            tokens: Array(queryTokens)
        )
        let expanded = expansion.terms
        // `ExpansionResult` is a 3-case enum; at most one of
        // `errorReason` (transient HTTP / transport) and `unavailableReason`
        // (state: missing / building / model not loaded) is non-nil by
        // construction. `??` just collapses them into the envelope's single
        // `expansion_error` field in priority order.
        let expansionError: String? = expansion.errorReason ?? expansion.unavailableReason

        // Original query first so `FilenameMatcher`'s ordered iteration attributes hits to the
        // literal term when it matches.
        let unionTerms = Self.unionSearchTerms(
            query: payload.query, tokens: queryTokens, expanded: expanded
        )

        // Off the main actor — respects `payload.paths`, `payload.fileGlob`, and `payload.mode`.
        let indexFilenameMatches = await Self.matchNames(
            index: index,
            unionTerms: unionTerms,
            limit: payload.maxResults,
            paths: payload.paths,
            fileGlob: payload.fileGlob,
            mode: payload.mode
        )

        // Non-trivial multi-word `queryTokens` follow `[payload.query]` so literal phrase hits
        // always rank first (T5 prevents `q0` starvation; D-44 / T7).
        let extraQueries = Self.exploratoryExtraQueries(
            query: payload.query, tokens: queryTokens, expanded: expanded
        )
        let plain = await runPlainExecutor(
            workFolderRoot: workFolderRoot,
            resolver: resolver,
            internalDir: internalDir,
            payload: payload,
            extraQueries: extraQueries
        )

        return await finalizePlainOutcome(
            plain: plain,
            payload: payload,
            expanded: expanded,
            filenameMatches: indexFilenameMatches,
            expansionError: expansionError,
            exploratoryDisabled: false,
            result: result,
            toolCallID: toolCallID,
            stepID: stepID,
            taskID: taskID,
            started: started,
            conversationMessages: &conversationMessages,
            tracker: tracker
        )
    }

    /// Emits an `ok: false` error envelope when the underlying executor threw with zero matches
    /// (P0.4 / T7 / R1.8.2), or the unified `ExploratorySearchEnvelope` otherwise, returning
    /// `isError` so `processToolResults` mirrors the real outcome into `effectiveResults`.
    private func finalizePlainOutcome(
        plain: PlainExecutorResult,
        payload: ExploratorySearchPayload,
        expanded: [String],
        filenameMatches: [FilenameMatch],
        expansionError: String?,
        exploratoryDisabled: Bool,
        result: ToolExecutionResult,
        toolCallID: UUID,
        stepID: String,
        taskID: Int,
        started: ContinuousClock.Instant,
        conversationMessages: inout [ChatMessage],
        tracker: ToolCallTracker?
    ) async -> Bool {
        let isError = plain.searchError != nil && plain.output.matches.isEmpty
        let envelope: String
        if isError, let searchError = plain.searchError {
            envelope = makeErrorEnvelope(
                code: plain.errorCode ?? .commandFailed, message: searchError)
        } else {
            envelope = ExploratorySearchEnvelope.make(
                payload: payload,
                expanded: expanded,
                output: plain.output,
                hitFilesCount: uniqueFiles(plain.output.matches),
                filenameMatches: filenameMatches,
                expansionError: expansionError,
                searchError: plain.searchError,
                exploratoryDisabled: exploratoryDisabled
            )
        }
        await finalizeEnvelope(
            envelope: envelope,
            isError: isError,
            result: result,
            toolCallID: toolCallID,
            stepID: stepID,
            taskID: taskID,
            conversationMessages: &conversationMessages,
            tracker: tracker,
            durationMS: (ContinuousClock.now - started).milliseconds
        )
        return isError
    }

    // MARK: - Private Helpers

    /// The term list FILENAME MATCHING is run against — and only that.
    ///
    /// It fed the posting intersection too until 2026-09-11, which is what made "one helper, two
    /// consumers" worth saying. The grep has never seen this list: it is handed
    /// `[query] + expanded`, deliberately without the query's own tokens, so a multi-word query
    /// matches file NAMES token-wise and file CONTENT phrase-wise. Widening the grep is a recall
    /// decision the trainer measures, not a tidy-up (DEBTS D-44).
    static func unionSearchTerms(
        query: String, tokens: Set<String>, expanded: [String]
    ) -> [String] {
        // Original query first so `FilenameMatcher`'s ordered iteration
        // attributes basename hits to the literal term when possible.
        // Tokens follow as fallback for multi-word queries (sorted for determinism).
        // Expansion last (lowest priority).
        [query] + tokens.sorted() + expanded
    }

    /// Extra content queries appended AFTER `[payload.query]` so literal phrase hits always
    /// rank first: non-trivial multi-word `queryTokens` (len >= 3, distinct from the literal
    /// query) followed by semantic `expanded` terms, deduplicated case-insensitively.
    nonisolated static func exploratoryExtraQueries(
        query: String, tokens: Set<String>, expanded: [String]
    ) -> [String] {
        let baseLower = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var seen: Set<String> = [baseLower]
        var extra: [String] = []
        for token in tokens.sorted() where token.utf8.count >= 3 {
            let lowered = token.lowercased()
            if seen.insert(lowered).inserted {
                extra.append(token)
            }
        }
        for term in expanded {
            let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if seen.insert(trimmed.lowercased()).inserted {
                extra.append(trimmed)
            }
        }
        return extra
    }

    /// The one index-wide computation the exploratory path performs: matching the search terms
    /// against the file NAMES in the index roster, filtered by `paths` and `fileGlob` and
    /// respecting `mode` for query 0 while keeping expanded/token terms as literal substrings.
    @concurrent
    nonisolated static func matchNames(
        index: SearchIndex,
        unionTerms: [String],
        limit: Int,
        paths: [String]? = nil,
        fileGlob: String? = nil,
        mode: SearchMode = .substring
    ) async -> [FilenameMatch] {
        var candidates = index.files.map(\.path)
        if let paths, !paths.isEmpty {
            let normalized = paths.map { Self.normalizeRelativeScope($0) }
            if !normalized.contains(where: { $0.isEmpty || $0 == "." }) {
                candidates = candidates.filter { path in
                    normalized.contains { prefix in path == prefix || path.hasPrefix(prefix + "/") }
                }
            }
        }
        if let fileGlob, !fileGlob.isEmpty {
            guard let compiled = try? CompiledGlob(glob: fileGlob, caseInsensitive: true) else {
                return []
            }
            candidates = candidates.filter { path in
                compiled.matches((path as NSString).lastPathComponent)
            }
        }
        let regexes: [NSRegularExpression?]? = mode == .regex
            ? unionTerms.enumerated().map { idx, term in
                let pattern = idx == 0 ? term : NSRegularExpression.escapedPattern(for: term)
                return try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
            }
            : nil
        return FilenameMatcher.match(
            candidates: candidates,
            queries: unionTerms,
            limit: limit,
            mode: mode,
            regexes: regexes
        )
    }

    private nonisolated static func normalizeRelativeScope(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasPrefix("./") { s.removeFirst(2) }
        while s.hasSuffix("/"), s.utf8.count > 1 { s.removeLast() }
        return s
    }

    /// Outcome of a plain-executor pass. When `SearchExecutor.run` throws
    /// (e.g. sandbox-reject of an absolute `paths` entry, regex compile
    /// failure raised from an upstream caller), the envelope must NOT
    /// silently collapse to empty — `searchError` & `errorCode` carry the
    /// classified fault so the LLM receives an `ok: false` error envelope.
    struct PlainExecutorResult {
        let output: SearchExecutorOutput
        let searchError: String?
        let errorCode: ToolErrorCode?
    }

    func runPlainExecutor(
        workFolderRoot: URL,
        resolver: SandboxPathResolver,
        internalDir: URL,
        payload: ExploratorySearchPayload,
        extraQueries: [String] = []
    ) async -> PlainExecutorResult {
        // When `payload.mode == .regex`, query 0 stays a regex pattern while expanded/token terms
        // are escaped so literal vocab terms never break regex compilation or mis-match (T7).
        let preparedExtra: [String] = payload.mode == .regex
            ? extraQueries.map { NSRegularExpression.escapedPattern(for: $0) }
            : extraQueries
        let queries = [payload.query] + preparedExtra
        do {
            let output = try await SearchExecutor.run(SearchExecutorInput(
                workFolderRoot: workFolderRoot,
                resolver: resolver,
                fileManager: .default,
                queries: queries,
                mode: payload.mode,
                paths: payload.paths,
                fileGlob: payload.fileGlob,
                contextBefore: payload.contextBefore,
                contextAfter: payload.contextAfter,
                maxResults: payload.maxResults,
                offset: payload.offset,
                internalDir: internalDir,
                caseSensitive: payload.caseSensitive,
                countOnly: payload.countOnly
            ))
            return PlainExecutorResult(output: output, searchError: nil, errorCode: nil)
        } catch {
            // Surface the failure to BOTH channels: the LLM gets a structured
            // error envelope (`ok: false`), AND the human Supervisor sees an
            // info banner.
            delegate?.setLastInfoMessageForUI(
                "Search failed: \(error.localizedDescription) — falling back to limited results."
            )
            // The banner above is the human's and may stay localized; `searchError` lands in
            // the `search` envelope the model reads — classified (R1.8.2) with the same codes
            // plain `SearchTool` emits (`INVALID_ARGS` for sandbox escapes, `FILE_NOT_FOUND` for
            // missing `paths`).
            let classified = ToolErrorHandler.classify(error)
            let code: ToolErrorCode
            if error is SandboxPathError {
                code = .invalidArgs
            } else if let searchErr = error as? SearchExecutorError, case .pathsNotFound = searchErr {
                code = .fileNotFound
            } else {
                code = classified.code
            }
            return PlainExecutorResult(
                output: .empty,
                searchError: classified.message,
                errorCode: code
            )
        }
    }

    private func uniqueFiles(_ matches: [SearchMatch]) -> Int {
        Set(matches.map(\.path)).count
    }

    private func finalizeEnvelope(
        envelope: String,
        isError: Bool,
        result: ToolExecutionResult,
        toolCallID: UUID,
        stepID: String,
        taskID: Int,
        conversationMessages: inout [ChatMessage],
        tracker: ToolCallTracker? = nil,
        durationMS: Double = 0
    ) async {
        // The handler's placeholder is replaced here; its warnings are not (`carryingWarnings`).
        let envelope = Self.appendingRepairNote(
            result.argumentRepairNote, to: carryingWarnings(from: result.outputJSON, into: envelope))
        let wireEnvelope = WireToolOutputGuard.clampIfNeeded(
            toolName: result.toolName, outputJSON: envelope)
        conversationMessages.append(ChatMessage(
            role: .tool, content: wireEnvelope, toolCallID: result.providerID
        ))
        await appendLLMMessage(stepID: stepID, taskID: taskID, role: .tool, content: """
        [CALL] \(result.toolName)
        Arguments: \(result.argumentsJSON)
        
        [RESULT]
        \(envelope)
        """)

        let finalResult = ToolExecutionResult(
            providerID: result.providerID,
            toolName: result.toolName,
            argumentsJSON: result.argumentsJSON,
            outputJSON: envelope,
            isError: isError
        )
        await updateToolCallResult(stepID: stepID, taskID: taskID, toolCallID: toolCallID, result: finalResult)

        // Record the FINALIZED envelope in the tool-call tracker. The upstream
        // `processToolResults` skipped this call for `.exploratorySearch` signals
        // because it only had the interim `{"status":"exploring"}` placeholder
        // at that point — without this record, the next iteration's
        // `recentCalls` snapshot for the loop detector would see the placeholder
        // instead of the real envelope.
        tracker?.record(
            toolName: result.toolName,
            argumentsJSON: result.argumentsJSON,
            resultJSON: envelope,
            isError: isError
        )
        logResolvedDeferredToolCall(
            stepID: stepID,
            taskID: taskID,
            toolName: result.toolName,
            argumentsJSON: result.argumentsJSON,
            resultJSON: envelope,
            isError: isError,
            durationMS: durationMS
        )
    }
}

// MARK: - Envelope Builder
//
// Stateless namespace so the envelope shape is a single function with clear
// inputs, not a service method threading many positional args.

enum ExploratorySearchEnvelope {

    /// Wire shape for the exploratory-search tool result envelope, unified with `SearchTool`'s
    /// `SearchData` (grouped matches, pagination fields, `total_matches`, `file_counts`,
    /// `meta.warnings`). Snake-case field names match what the LLM sees.
    ///
    /// `expansion_error` and `search_error` are orthogonal: the first signals
    /// that the semantic-expansion layer couldn't contribute (index missing,
    /// embedding model not loaded, transient HTTP); the second signals that
    /// the underlying grep executor itself threw. Both can fire in the same
    /// envelope — the LLM sees them as independent degrade signals.
    struct Body: Codable {
        var query: String
        var expanded_terms: [String]
        var matches: [SearchFileGroup]
        var count: Int
        var offset: Int?
        var has_more: Bool?
        var next_offset: Int?
        var total_matches: Int?
        var hit_files: Int
        var file_counts: [SearchFileCount]?
        var filename_matches: [FilenameMatch]?
        var skipped_files: [SkippedFileGroup]?
        var skipped_binary_count: Int?
        var expansion_error: String?
        var search_error: String?
        var exploratory_disabled: Bool?
    }

    static let disabledWarning = "exploratory search is disabled; ran plain search instead."

    static func make(
        payload: ExploratorySearchPayload,
        expanded: [String],
        output: SearchExecutorOutput,
        hitFilesCount: Int,
        filenameMatches: [FilenameMatch],
        expansionError: String?,
        searchError: String?,
        exploratoryDisabled: Bool
    ) -> String {
        var warnings = output.warnings
        if exploratoryDisabled, !warnings.contains(disabledWarning) {
            warnings.append(disabledWarning)
        }
        let body = Body(
            query: payload.query,
            expanded_terms: expanded,
            matches: SearchFileGroup.group(output.matches),
            count: output.pageCount,
            offset: payload.offset > 0 ? payload.offset : nil,
            has_more: output.truncated ? true : nil,
            next_offset: output.truncated ? payload.offset + output.pageCount : nil,
            total_matches: output.totalMatches,
            hit_files: output.hitFiles ?? hitFilesCount,
            file_counts: output.fileCounts.isEmpty ? nil : output.fileCounts,
            filename_matches: filenameMatches.isEmpty ? nil : filenameMatches,
            skipped_files: output.skipped.isEmpty ? nil : SkippedFileGroup.group(output.skipped),
            skipped_binary_count: output.skippedBinaryCount > 0 ? output.skippedBinaryCount : nil,
            expansion_error: expansionError,
            search_error: searchError,
            exploratory_disabled: exploratoryDisabled ? true : nil
        )
        return makeSuccessEnvelope(
            data: body,
            meta: ToolResultMeta(truncated: output.truncated, warnings: warnings)
        )
    }
}
