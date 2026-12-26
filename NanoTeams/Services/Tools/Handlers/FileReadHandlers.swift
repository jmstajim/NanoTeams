import Foundation

/// Names skipped by `list_files` and `search` directory traversal.
/// Allows useful dotfiles (.gitignore, .env, .eslintrc) while filtering noise.
// `list_files` asks the SAME question every other walk asks — see `WalkSkipRules.shouldSkip`.
// It used to hold a copy of the name set, which is one layer further from a grep for the rule
// than the direct callers are, and is exactly how a consumer survives a migration unnoticed.

private typealias TN = ToolNames
private typealias JS = JSONSchema

// MARK: - read_file

nonisolated struct ReadFileTool: LineLimitedFileReadToolHandler {
    static let name = TN.readFile
    static let schema = ToolSchema(
        name: TN.readFile,
        description: "Read entire file content. Auto-extracts PDF/DOCX/RTF/RTFD/ODT/XLSX/PPTX to plain text.",
        parameters: JS.object(
            properties: [
                "path": JS.string("Relative path to file"),
            ],
            required: ["path"]
        )
    )
    static let category: ToolCategory = .fileRead
    static let undeclaredArguments = ToolArgumentVocabulary.filePath

    let resolver: SandboxPathResolver
    // `nonisolated(unsafe)`: see `ToolHandlerDependencies.fileManager`.
    nonisolated(unsafe) let fileManager: FileManager
    /// Hard line cap. `0` means unlimited (no size check).
    let lineLimit: Int

    func handleSafely(args: [String: Any]) async throws -> ToolExecutionResult {
        let path = try requiredString(args, "path")

        // Resolve + validate (existence, RTFD-as-file, directory rejection).
        // read_file's not-found hint points at the parent directory.
        let fileURL: URL
        switch try FileReadSupport.resolveReadableFile(
            toolName: Self.name, args: args, path: path,
            resolver: resolver, fileManager: fileManager,
            notFoundNext: NextHint.listingParent(of: path)
        ) {
        case .file(let url): fileURL = url
        case .rejected(let error): return error
        }

        struct ReadFileData: Codable {
            var path: String
            var content: String
            var start_line: Int
            var end_line: Int
            var total_lines: Int
            var encoding: String
        }

        // Extract content (PDF/DOCX/RTF/etc. → plain text; otherwise raw UTF-8).
        let fullContent: String
        let encoding: String
        switch try FileReadSupport.extractContent(
            toolName: Self.name, args: args, path: path, fileURL: fileURL, resolver: resolver
        ) {
        case .text(let content, let enc):
            fullContent = content
            encoding = enc
        case .failure(let error): return error
        }

        // `TextLines`, the line model every file tool numbers by: a final newline ends the
        // last line rather than opening an empty one, and CR-LF is one terminator.
        let totalLines = TextLines.count(fullContent)

        // Hard block: file exceeds configured limit. `lineLimit == 0` is the
        // "unlimited" sentinel — skip the check entirely so the LLM gets the
        // full file regardless of size.
        if lineLimit > 0 && totalLines > lineLimit {
            return makeErrorResult(
                toolName: Self.name, args: args,
                code: .invalidArgs,
                message: "File has \(totalLines) lines, exceeding the \(lineLimit)-line read_file limit. Use read_lines with start_line/end_line ranges.",
                next: NextHint(
                    suggested_cmd: TN.readLines,
                    suggested_args: ["path": .string(path), "start_line": .int(1)],
                    reason: "Read from line 1 (auto-capped at \(lineLimit) lines; follow next_start_line for the rest)"
                )
            )
        }
        if let byteError = Self.oversizeByteError(
            args: args, path: path, byteCount: fullContent.utf8.count,
            totalLines: totalLines, lineLimit: lineLimit) {
            return byteError
        }

        return makeSuccessResult(
            toolName: Self.name, args: args,
            data: ReadFileData(
                path: path,
                content: fullContent,
                start_line: totalLines == 0 ? 0 : 1,
                end_line: totalLines,
                total_lines: totalLines,
                encoding: encoding
            )
        )
    }
}

// MARK: - read_lines

nonisolated struct ReadLinesTool: LineLimitedFileReadToolHandler {
    static let name = TN.readLines
    static let schema = ToolSchema(
        name: TN.readLines,
        description: "Read a line range from a file. When the result carries `next_start_line`, the range was capped — repeat the same call with `start_line` set to it.",
        parameters: JS.object(
            properties: [
                "path": JS.string("Relative path to file"),
                "start_line": JS.integer("Start line number (1-based).", minimum: 1),
                "end_line": JS.integer("End line number (1-based, inclusive). Omit to read to end of file."),
                "include_line_numbers": JS.boolean("Set false to drop the line-number gutter when you only need raw text."),
            ],
            required: ["path", "start_line"]
        )
    )
    static let category: ToolCategory = .fileRead
    static let undeclaredArguments = Self.readLinesUndeclaredArguments

    let resolver: SandboxPathResolver
    // `nonisolated(unsafe)`: see `ToolHandlerDependencies.fileManager`.
    nonisolated(unsafe) let fileManager: FileManager
    /// `0` means unlimited.
    let lineLimit: Int

    func handleSafely(args: [String: Any]) async throws -> ToolExecutionResult {
        let rangeRequest = try Self.parseLineRangeRequest(from: args)
        let content: String
        switch try readValidatedLinesContent(path: rangeRequest.path, args: args) {
        case .text(let extracted): content = extracted
        case .failure(let errorResult): return errorResult
        }
        return Self.makeReadLinesResult(
            request: rangeRequest,
            allLines: TextLines.split(content).map(String.init),
            lineLimit: lineLimit,
            args: args
        )
    }
}

// MARK: - list_files

nonisolated struct ListFilesTool: ToolHandler {
    static let name = TN.listFiles
    static let schema = ToolSchema(
        name: TN.listFiles,
        description: "List contents of a directory. Returns `files` and `dirs` as separate arrays of paths relative to the work-folder root; pass any entry straight to the other file tools.",
        parameters: JS.object(
            properties: [
                "path": JS.string("Relative path to directory ('.' or omit = work-folder root)"),
                "depth": JS.integer("Recursion depth: 0 = direct contents, 1 = one level deeper.", minimum: 0),
                "name_glob": JS.string("Only include entries whose name matches this basename glob (e.g. *.gd). Combine with depth to list a file type recursively."),
            ]
        )
    )
    static let category: ToolCategory = .fileRead
    /// `search`'s name for the same glob, grep's, and common path/depth aliases.
    static let undeclaredArguments = Self.listFilesUndeclaredArguments

    let resolver: SandboxPathResolver
    // `nonisolated(unsafe)`: see `ToolHandlerDependencies.fileManager`.
    nonisolated(unsafe) let fileManager: FileManager
    let internalDir: URL?

    static func makeInstance(dependencies: ToolHandlerDependencies) -> Self {
        Self(resolver: dependencies.resolver, fileManager: dependencies.fileManager, internalDir: dependencies.internalDir)
    }

    func handle(context _: ToolExecutionContext, args: [String: Any]) async -> ToolExecutionResult {
        await ToolErrorHandler.execute(toolName: Self.name, args: args) {
            let path = optionalString(args, "path") ?? "."
            // `depth` is RECURSION depth counted from zero — the way models actually
            // spell it: 0 = this folder's direct contents, 1 = also one level of
            // subfolders. The walk counts LEVELS from 1, hence `levels = depth + 1`.
            //
            // The zero end used to return a successful EMPTY listing, and models open
            // a fresh work folder with exactly `depth: 0`, so the first orientation
            // call answered "your project is empty" and planning proceeded from that.
            // Same call as `read_lines` accepting `-1`/`0` as through-EOF sentinels
            // rather than rejecting: take the convention the model already holds
            // instead of burning a round-trip teaching it ours.
            //
            // Erring toward one level too many costs tokens; erring toward one too
            // few makes a populated subfolder look empty, which is the failure mode
            // worth designing against.
            //
            // Clamped below at 0 (negatives are the same nonsense as the old zero) and
            // below `Int.max` so the `+ 1` cannot overflow on a wild model-supplied value.
            let depth = try Self.validatedDepth(args)
            let levels = depth + 1
            let nameGlob = Self.trimmedNameGlob(from: args)
            let compiledNameGlob = try Self.compileNameGlob(nameGlob, depth: depth)

            let dirURL = try resolver.resolveFileURL(relativePath: path)
            if let invalidDirectory = validateDirectory(at: dirURL, path: path, args: args) {
                return invalidDirectory
            }

            let rootPrefix = rootRelativePrefix(for: dirURL)
            let maxEntries = ToolConstants.maxDirectoryEntries
            var traversal = ListTraversalState(
                resolver: resolver,
                fileManager: fileManager,
                internalDir: internalDir,
                compiledNameGlob: compiledNameGlob,
                levels: levels,
                maxEntries: maxEntries
            )
            traversal.walk(at: dirURL, relativePath: rootPrefix, currentDepth: 1)

            // Drop the probe BEFORE sorting: in `contentsOfDirectory` order the last
            // element is already arbitrary, whereas after sorting it would be a
            // semantically meaningful entry.
            let truncated = traversal.entries.count > maxEntries
            if truncated { traversal.entries.removeLast() }

            // Sorted by full PATH, not by basename, keeping each subtree contiguous.
            // `localizedStandardCompare` preserves natural numeric ordering (`f2` before `f10`).
            traversal.entries.sort { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
            let partitioned = Self.partitionEntries(traversal.entries)
            let warnings = Self.listWarnings(
                truncated: truncated,
                maxEntries: maxEntries,
                linksOutside: traversal.linksOutside
            )

            /// Files and directories are split into two arrays rather than carried as
            /// tagged objects: the key names are self-describing, both arrays are always
            /// emitted (even empty), and `count` equals returned entries.
            struct ListData: Codable {
                var path: String
                var count: Int
                var files: [String]
                var dirs: [String]
            }

            return makeSuccessResult(
                toolName: Self.name, args: args,
                data: ListData(
                    path: rootPrefix.isEmpty ? "." : rootPrefix,
                    count: partitioned.files.count + partitioned.dirs.count,
                    files: partitioned.files,
                    dirs: partitioned.dirs
                ),
                meta: ToolResultMeta(truncated: truncated, warnings: warnings)
            )
        }
    }
}

// MARK: - search

nonisolated struct SearchTool: ToolHandler {
    static let name = TN.search
    static let schema = buildSchema(exploratoryEnabled: true)

    static func buildSchema(exploratoryEnabled: Bool) -> ToolSchema {
        var properties: [String: JSONSchemaProperty] = [
            "query": JS.string("Literal substring; one keyword per call for distinct concepts. Omit to list all files matching file_glob or paths."),
            "mode": JS.string("Set regex to treat query as a single-line NSRegularExpression pattern.", enumValues: ["substring", "regex"]),
            // ONE description, on the array: the renderer prints `prop.description ??
            // items.description`, so an item text beside an array text never ships.
            "paths": JS.array(items: JS.string(), description: "Relative paths under the work folder that narrow the scope; folders are walked recursively, files scanned in place."),
            "file_glob": JS.string("Basename glob (e.g. *.swift, *.{ts,tsx}, test_*.md)."),
            "case_sensitive": JS.boolean("Set true to match exact letter case in substring and regex modes."),
            "count_only": JS.boolean("Set true to return exact match counts without line text."),
            "max_results": JS.integer("Page size, max \(AppDefaults.searchMaxResultsMax).", minimum: 1),
            "offset": JS.integer("Matches to skip.", minimum: 0),
            "context_before": JS.integer("Lines of context before each match. Omit for the matching line alone.", minimum: 0),
            "context_after": JS.integer("Lines of context after each match. Omit for the matching line alone.", minimum: 0),
        ]
        if exploratoryEnabled {
            properties["exploratory"] = JS.boolean("Set true when a literal `query` found nothing and the wording may differ: adds a vector-index pass over synonyms, cross-language, and camel/snake variants.")
        }
        return ToolSchema(
            name: TN.search,
            description: "Search the work folder for text. Auto-extracts PDF/DOCX/RTF/RTFD/ODT/XLSX/PPTX. Returns `matches` (the matching line) and `filename_matches` (basename hits first). Results are paged: when `has_more` is true, repeat the same call with `offset` set to `next_offset`.",
            parameters: JS.object(properties: properties)
        )
    }
    static let category: ToolCategory = .fileRead
    /// grep's vocabulary (`grep` and `find` already resolve to this tool by NAME,
    /// `ToolRegistry.defaultAliases`) and the singular `path` every sibling file tool takes —
    /// qwen3.6 sent `{"pattern", "path"}` on 2026-11-09 and lost both.
    static let undeclaredArguments: [String: UndeclaredArgument] = [
        "pattern": .alias(
            of: "query",
            detail: "A pattern is read as a regular expression (`mode: \"regex\"`), as grep reads it — send `query` alone for a literal substring.",
            sets: ["mode": "regex"]),
        "path": .alias(of: "paths"),
        "glob": .alias(of: "file_glob"),
        "name_glob": .alias(of: "file_glob"),
    ].merging(Self.extraSearchUndeclaredArguments) { first, _ in first }

    let resolver: SandboxPathResolver
    // `nonisolated(unsafe)`: see `ToolHandlerDependencies.fileManager`.
    nonisolated(unsafe) let fileManager: FileManager
    let workFolderRoot: URL
    let internalDir: URL?
    let exploratoryByDefault: Bool
    let defaultMaxResults: Int
    let defaultContextBefore: Int
    let defaultContextAfter: Int

    static func makeInstance(dependencies: ToolHandlerDependencies) -> Self {
        Self(
            resolver: dependencies.resolver,
            fileManager: dependencies.fileManager,
            workFolderRoot: dependencies.workFolderRoot,
            internalDir: dependencies.internalDir,
            exploratoryByDefault: dependencies.searchExploratoryByDefault,
            defaultMaxResults: dependencies.searchMaxResults,
            defaultContextBefore: dependencies.searchContextBefore,
            defaultContextAfter: dependencies.searchContextAfter
        )
    }

    func handle(context _: ToolExecutionContext, args: [String: Any]) async -> ToolExecutionResult {
        // Resolve `exploratory` against the default-on setting and write it back into args
        // before any throwing call, so error envelopes (e.g. missing query) also reflect
        // the actual branch taken rather than the verbatim LLM input.
        let exploratory = optionalBool(args, "exploratory", default: exploratoryByDefault)
        var canonicalArgs = args
        canonicalArgs["exploratory"] = exploratory

        return await ToolErrorHandler.execute(toolName: Self.name, args: canonicalArgs) {
            let parameters = try parseSearchParameters(from: canonicalArgs)
            if let earlyResult = try makeEarlySearchResult(
                parameters: parameters,
                exploratory: exploratory,
                args: canonicalArgs
            ) {
                return earlyResult
            }
            return try await runPlainSearch(parameters: parameters, args: canonicalArgs)
        }
    }
}

// MARK: - Helper Extensions (placed at EOF to preserve Playbook line citations above)

private nonisolated extension ReadFileTool {
    /// R2.5.6 / R3.9.3 source-level byte ceiling rejection when `lineLimit > 0`.
    /// Never truncates `read_file`; routes multi-line files to `read_lines` and single-line files
    /// (where `read_lines` would still return the full line) to `search`.
    static func oversizeByteError(
        args: [String: Any],
        path: String,
        byteCount: Int,
        totalLines: Int,
        lineLimit: Int
    ) -> ToolExecutionResult? {
        guard lineLimit > 0, byteCount > ToolConstants.readFileMaxBytes else { return nil }
        if totalLines <= 1 {
            return makeErrorResult(
                toolName: Self.name, args: args,
                code: .invalidArgs,
                message: "File is \(byteCount) bytes on \(totalLines) line, exceeding the \(ToolConstants.readFileMaxBytes)-byte read_file limit. Because read_lines returns full lines, use search to locate excerpts in this file.",
                next: NextHint(
                    suggested_cmd: TN.search,
                    suggested_args: ["paths": .array([.string(path)])],
                    reason: "Search inside this single-line file for excerpted matches"
                )
            )
        }
        return makeErrorResult(
            toolName: Self.name, args: args,
            code: .invalidArgs,
            message: "File is \(byteCount) bytes across \(totalLines) lines, exceeding the \(ToolConstants.readFileMaxBytes)-byte read_file limit. Use read_lines with start_line/end_line ranges.",
            next: NextHint(
                suggested_cmd: TN.readLines,
                suggested_args: ["path": .string(path), "start_line": .int(1)],
                reason: "Read a slice with read_lines (pass end_line if individual lines are very long)"
            )
        )
    }
}

private nonisolated extension ReadLinesTool {
    static let readLinesUndeclaredArguments: [String: UndeclaredArgument] = [
        "file_path": .alias(of: "path"),
        "from_line": .alias(of: "start_line"),
        "start": .alias(of: "start_line"),
        "to_line": .alias(of: "end_line"),
        "end": .alias(of: "end_line"),
    ]

    struct LineRangeRequest {
        let path: String
        let startLine: Int
        let endLine: Int
        let readToEOF: Bool
        let includeLineNumbers: Bool
        let swapWarnings: [String]
    }

    struct ReadRangeData: Codable {
        var path: String
        var content: String
        var start_line: Int
        var end_line: Int
        var total_lines: Int
        var next_start_line: Int?
    }

    enum ReadContentOutcome {
        case text(String)
        case failure(ToolExecutionResult)
    }

    static func parseLineRangeRequest(from args: [String: Any]) throws -> LineRangeRequest {
        let path = try requiredString(args, "path")
        let startLineRaw = try requiredInt(args, "start_line")
        let endLineRaw = optionalInt(args, "end_line") ?? 0
        let includeLineNumbers = optionalBool(args, "include_line_numbers", default: true)
        let readToEOF = endLineRaw <= 0
        let (startLine, endLine, swapWarnings) = normalizedRange(
            startLineRaw: startLineRaw, endLineRaw: endLineRaw, readToEOF: readToEOF)
        guard startLine >= 1 else {
            throw ToolArgumentError.invalidValue(
                key: "start_line", detail: "must be >= 1 (lines are numbered from 1).")
        }
        return LineRangeRequest(
            path: path, startLine: startLine, endLine: endLine, readToEOF: readToEOF,
            includeLineNumbers: includeLineNumbers, swapWarnings: swapWarnings)
    }

    static func normalizedRange(
        startLineRaw: Int, endLineRaw: Int, readToEOF: Bool
    ) -> (startLine: Int, endLine: Int, warnings: [String]) {
        guard !readToEOF && endLineRaw < startLineRaw else {
            return (startLineRaw, endLineRaw, [])
        }
        let warning = "start_line (\(startLineRaw)) exceeded end_line (\(endLineRaw)); swapped to \(endLineRaw)\u{2013}\(startLineRaw). Omit end_line to read forward from start_line."
        return (endLineRaw, startLineRaw, [warning])
    }

    func readValidatedLinesContent(path: String, args: [String: Any]) throws -> ReadContentOutcome {
        let fileURL: URL
        switch try FileReadSupport.resolveReadableFile(
            toolName: Self.name, args: args, path: path,
            resolver: resolver, fileManager: fileManager, notFoundNext: nil
        ) {
        case .file(let url): fileURL = url
        case .rejected(let error): return .failure(error)
        }
        switch try FileReadSupport.extractContent(
            toolName: Self.name, args: args, path: path, fileURL: fileURL, resolver: resolver
        ) {
        case .text(let extracted, _): return .text(extracted)
        case .failure(let error): return .failure(error)
        }
    }

    static func makeReadLinesResult(
        request: LineRangeRequest,
        allLines: [String],
        lineLimit: Int,
        args: [String: Any]
    ) -> ToolExecutionResult {
        let totalLines = allLines.count
        if totalLines == 0 {
            return makeSuccessResult(
                toolName: Self.name, args: args,
                data: ReadRangeData(
                    path: request.path, content: "", start_line: 0, end_line: 0,
                    total_lines: 0, next_start_line: nil),
                meta: ToolResultMeta(warnings: request.swapWarnings))
        }
        guard request.startLine <= totalLines else {
            return makeErrorResult(
                toolName: Self.name, args: args,
                code: .rangeOutOfBounds,
                message: "start_line \(request.startLine) exceeds file length \(totalLines) — send start_line between 1 and \(totalLines).",
                next: NextHint(
                    suggested_cmd: ToolNames.readLines,
                    suggested_args: ["path": .string(request.path), "start_line": .int(1)],
                    reason: "Read from the top of the file (auto-capped; follow next_start_line for the rest)"
                ))
        }
        let requestedEndLine = request.readToEOF ? totalLines : min(request.endLine, totalLines)
        let actualEndLine = lineLimit > 0
            ? min(requestedEndLine, request.startLine + lineLimit - 1)
            : requestedEndLine
        let selectedLines = Array(allLines[(request.startLine - 1)..<actualEndLine])
        let content = formatSelectedLines(
            selectedLines, startLine: request.startLine, actualEndLine: actualEndLine,
            includeLineNumbers: request.includeLineNumbers)
        let nextStartLine: Int? = actualEndLine < requestedEndLine ? actualEndLine + 1 : nil
        return makeSuccessResult(
            toolName: Self.name, args: args,
            data: ReadRangeData(
                path: request.path, content: content, start_line: request.startLine,
                end_line: actualEndLine, total_lines: totalLines, next_start_line: nextStartLine),
            meta: ToolResultMeta(warnings: request.swapWarnings))
    }

    static func formatSelectedLines(
        _ selectedLines: [String], startLine: Int, actualEndLine: Int, includeLineNumbers: Bool
    ) -> String {
        guard includeLineNumbers else { return selectedLines.joined(separator: "\n") }
        let padWidth = max(4, String(actualEndLine).count + 1)
        return selectedLines.enumerated().map { offset, line in
            let padded = String(startLine + offset).padding(toLength: padWidth, withPad: " ", startingAt: 0)
            return "\(padded)\u{2502} \(line)"
        }.joined(separator: "\n")
    }
}

private nonisolated extension ListFilesTool {
    static let listFilesUndeclaredArguments: [String: UndeclaredArgument] = [
        "file_glob": .alias(of: "name_glob"),
        "glob": .alias(of: "name_glob"),
        "directory": .alias(of: "path"),
        "dir": .alias(of: "path"),
        "folder": .alias(of: "path"),
        "file_path": .alias(of: "path"),
        "max_depth": .alias(of: "depth"),
    ]

    static func validatedDepth(_ args: [String: Any]) throws -> Int {
        let raw = optionalInt(args, "depth") ?? 0
        guard raw >= 0 else {
            throw ToolArgumentError.invalidValue(
                key: "depth",
                detail: "must be >= 0 — send 0 for direct contents or a positive depth to recurse.")
        }
        return min(raw, Int.max - 1)
    }

    static func compileNameGlob(_ nameGlob: String?, depth: Int) throws -> CompiledGlob? {
        guard let rawGlob = nameGlob else { return nil }
        var effectiveGlob = rawGlob
        if rawGlob.hasPrefix("**/") {
            var stripped = rawGlob
            while stripped.hasPrefix("**/") {
                stripped = String(stripped.dropFirst(3))
            }
            if !stripped.isEmpty && !stripped.contains("/") {
                guard depth > 0 else {
                    throw ToolArgumentError.invalidValue(
                        key: "name_glob",
                        detail: "matches entry names only — pass the filename pattern (e.g. '\(stripped)') in `name_glob` and set `depth` (e.g. 5) to walk subdirectories.")
                }
                effectiveGlob = stripped
            }
        }
        if effectiveGlob.contains("/") {
            throw ToolArgumentError.invalidValue(
                key: "name_glob",
                detail: "matches entry names only, and '\(rawGlob)' names a folder: send the folder "
                    + "in `path` and the name pattern alone here.")
        }
        do {
            return try CompiledGlob(glob: effectiveGlob, caseInsensitive: true)
        } catch {
            throw ToolArgumentError.invalidValue(
                key: "name_glob",
                detail: "'\(rawGlob)' is not a valid glob — check for unclosed braces or brackets (supports *, ?, [abc], {a,b}).")
        }
    }
}

private nonisolated extension SearchTool {
    static let extraSearchUndeclaredArguments: [String: UndeclaredArgument] = [
        "directory": .alias(of: "paths"),
        "dir": .alias(of: "paths"),
        "folder": .alias(of: "paths"),
        "file_path": .alias(of: "paths"),
        "file": .alias(of: "paths"),
        "include": .alias(of: "file_glob"),
        "limit": .alias(of: "max_results"),
        "head_limit": .alias(of: "max_results"),
        "A": .alias(of: "context_after"),
        "B": .alias(of: "context_before"),
        "context": .aliasMultiple(of: ["context_before", "context_after"]),
        "C": .aliasMultiple(of: ["context_before", "context_after"]),
        "ignore_case": .booleanAlias(of: "case_sensitive", invert: true),
        "case_insensitive": .booleanAlias(of: "case_sensitive", invert: true),
    ]

    static func normalizeFileGlob(_ raw: String?) throws -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        var effective = trimmed
        if trimmed.hasPrefix("**/") {
            var stripped = trimmed
            while stripped.hasPrefix("**/") {
                stripped = String(stripped.dropFirst(3))
            }
            if !stripped.isEmpty && !stripped.contains("/") {
                effective = stripped
            }
        }
        if effective.contains("/") {
            throw ToolArgumentError.invalidValue(
                key: "file_glob",
                detail: "matches file names only, and '\(trimmed)' includes a folder path: send the folder "
                    + "in `paths` and the file pattern alone here.")
        }
        return effective
    }
}

private nonisolated extension ListFilesTool {
    struct ListTraversalState {
        let resolver: SandboxPathResolver
        // `nonisolated(unsafe)`: see `ToolHandlerDependencies.fileManager`.
        nonisolated(unsafe) let fileManager: FileManager
        let internalDir: URL?
        let compiledNameGlob: CompiledGlob?
        let levels: Int
        let maxEntries: Int
        var entries: [(path: String, isDir: Bool)] = []
        var linksOutside: [String] = []

        mutating func walk(at url: URL, relativePath: String, currentDepth: Int) {
            guard currentDepth <= levels, entries.count <= maxEntries else { return }
            guard let rawContents = try? fileManager.contentsOfDirectory(atPath: url.path) else { return }
            // Sort BEFORE capping at `maxEntries` so truncated listings stay deterministic.
            let contents = rawContents.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            let realDir = SandboxPathResolver.canonicalPath(url.path)

            for name in contents {
                guard entries.count <= maxEntries else { return }
                if let nextDirectory = visitEntry(
                    name: name,
                    in: url,
                    realDir: realDir,
                    relativePath: relativePath,
                    currentDepth: currentDepth
                ) {
                    walk(at: nextDirectory.url, relativePath: nextDirectory.relativePath, currentDepth: currentDepth + 1)
                }
            }
        }

        private mutating func visitEntry(
            name: String,
            in directoryURL: URL,
            realDir: String,
            relativePath: String,
            currentDepth: Int
        ) -> (url: URL, relativePath: String)? {
            guard !WalkSkipRules.shouldSkip(name: name) else { return nil }
            let itemURL = directoryURL.appendingPathComponent(name)
            if let internalDir, SandboxPathResolver.isWithin(candidate: itemURL, container: internalDir) {
                return nil
            }
            let entryPath = relativePath.isEmpty ? name : "\(relativePath)/\(name)"
            guard permitsEntry(itemURL: itemURL, name: name, realDir: realDir, entryPath: entryPath) else {
                return nil
            }
            var itemIsDir: ObjCBool = false
            guard fileManager.fileExists(atPath: itemURL.path, isDirectory: &itemIsDir) else { return nil }

            let normalizedPath = entryPath.precomposedStringWithCanonicalMapping
            if compiledNameGlob?.matches(name.precomposedStringWithCanonicalMapping) ?? true {
                entries.append((path: normalizedPath, isDir: itemIsDir.boolValue))
            }
            guard itemIsDir.boolValue && currentDepth < levels else { return nil }
            return (itemURL, normalizedPath)
        }

        private mutating func permitsEntry(
            itemURL: URL,
            name: String,
            realDir: String,
            entryPath: String
        ) -> Bool {
            let isLink = (try? itemURL.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink ?? false
            let realItem = isLink
                ? SandboxPathResolver.canonicalPath(itemURL.path)
                : (realDir as NSString).appendingPathComponent(name)
            guard resolver.permits(canonicalPath: realItem) else {
                if isLink, !resolver.hides(canonicalPath: realItem) {
                    linksOutside.append(entryPath)
                }
                return false
            }
            return true
        }
    }

    static func trimmedNameGlob(from args: [String: Any]) -> String? {
        optionalString(args, "name_glob").flatMap { rawGlob in
            let trimmed = rawGlob.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
    }

    func validateDirectory(at dirURL: URL, path: String, args: [String: Any]) -> ToolExecutionResult? {
        var isDir: ObjCBool = false
        guard fileManager.fileExists(atPath: dirURL.path, isDirectory: &isDir) else {
            return makeErrorResult(
                toolName: Self.name, args: args,
                code: .fileNotFound,
                message: "Nothing exists at \(path). Check the path — "
                    + "list_files on the parent directory shows what is there."
            )
        }
        guard isDir.boolValue else {
            return makeErrorResult(
                toolName: Self.name, args: args,
                code: .notADirectory,
                message: "\(path) is a file, not a directory. Use read_file to read it."
            )
        }
        return nil
    }

    func rootRelativePrefix(for dirURL: URL) -> String {
        let rootComponents = resolver.workFolderRoot.standardizedFileURL.pathComponents
        let dirComponents = dirURL.standardizedFileURL.pathComponents
        guard dirComponents.count > rootComponents.count else { return "" }
        return dirComponents
            .dropFirst(rootComponents.count)
            .joined(separator: "/")
            .precomposedStringWithCanonicalMapping
    }

    static func partitionEntries(_ entries: [(path: String, isDir: Bool)]) -> (files: [String], dirs: [String]) {
        var files: [String] = []
        var dirs: [String] = []
        for entry in entries {
            if entry.isDir {
                dirs.append(entry.path)
            } else {
                files.append(entry.path)
            }
        }
        return (files, dirs)
    }

    static func listWarnings(truncated: Bool, maxEntries: Int, linksOutside: [String]) -> [String] {
        var warnings: [String] = []
        if truncated {
            warnings.append("Listing capped at \(maxEntries) entries. Narrow with name_glob, or list a subdirectory.")
        }
        if !linksOutside.isEmpty {
            warnings.append(
                "Not listed, symlink points outside the work folder: "
                    + linksOutside.sorted().joined(separator: ", ")
            )
        }
        return warnings
    }
}

private nonisolated extension SearchTool {
    struct SearchParameters {
        let query: String
        let trimmedQuery: String
        let mode: SearchMode
        let caseSensitive: Bool
        let countOnly: Bool
        let paths: [String]?
        let fileGlob: String?
        let maxResults: Int
        let offset: Int
        let contextBefore: Int
        let contextAfter: Int

        var isCountOnly: Bool { countOnly && !trimmedQuery.isEmpty }
        var hasConstraint: Bool { fileGlob != nil || (paths?.isEmpty == false) }
    }

    struct SearchData: Codable {
        var query: String
        var matches: [SearchFileGroup]
        var count: Int
        var offset: Int?
        var has_more: Bool?
        var next_offset: Int?
        var total_matches: Int?
        var hit_files: Int?
        var file_counts: [SearchFileCount]?
        var filename_matches: [FilenameMatch]?
        var skipped_files: [SkippedFileGroup]?
        var skipped_binary_count: Int?
    }

    func parseSearchParameters(from args: [String: Any]) throws -> SearchParameters {
        let query = optionalString(args, "query") ?? ""
        let rawMode = optionalString(args, "mode")
        guard let mode = SearchMode(strict: rawMode) else {
            throw ToolArgumentError.invalidValue(
                key: "mode",
                detail: "must be one of: substring, regex; received '\(rawMode ?? "")'. Fix the value, or omit the argument."
            )
        }
        let paths = Self.normalizedPaths(from: args)
        let fileGlob = try Self.normalizeFileGlob(optionalString(args, "file_glob"))
        return SearchParameters(
            query: query,
            trimmedQuery: query.trimmingCharacters(in: .whitespacesAndNewlines),
            mode: mode,
            caseSensitive: optionalBool(args, "case_sensitive", default: false),
            countOnly: optionalBool(args, "count_only", default: false),
            paths: paths,
            fileGlob: fileGlob,
            maxResults: optionalInt(args, "max_results") ?? defaultMaxResults,
            offset: optionalInt(args, "offset") ?? 0,
            contextBefore: optionalInt(args, "context_before") ?? defaultContextBefore,
            contextAfter: optionalInt(args, "context_after") ?? defaultContextAfter
        )
    }

    static func normalizedPaths(from args: [String: Any]) -> [String]? {
        optionalStringArray(args, "paths")?
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    func makeEarlySearchResult(
        parameters: SearchParameters,
        exploratory: Bool,
        args: [String: Any]
    ) throws -> ToolExecutionResult? {
        if parameters.trimmedQuery.isEmpty {
            guard parameters.hasConstraint else {
                return makeErrorResult(
                    toolName: Self.name, args: args,
                    code: .invalidArgs,
                    message: "empty query requires file_glob or paths to list files; otherwise provide a search keyword"
                )
            }
            return nil
        }
        guard exploratory && !parameters.countOnly else { return nil }
        let payload = try ExploratorySearchPayload(
            query: parameters.query,
            mode: parameters.mode,
            paths: parameters.paths,
            fileGlob: parameters.fileGlob,
            contextBefore: parameters.contextBefore,
            contextAfter: parameters.contextAfter,
            maxResults: parameters.maxResults,
            offset: parameters.offset,
            caseSensitive: parameters.caseSensitive,
            countOnly: false
        )
        return ToolExecutionResult(
            toolName: Self.name,
            argumentsJSON: encodeArgsToJSON(args),
            outputJSON: makeSuccessEnvelope(data: ["query": parameters.query, "status": "exploring"]),
            isError: false,
            signal: .exploratorySearch(payload)
        )
    }

    func runPlainSearch(parameters: SearchParameters, args: [String: Any]) async throws -> ToolExecutionResult {
        do {
            let output = try await SearchExecutor.run(SearchExecutorInput(
                workFolderRoot: workFolderRoot,
                resolver: resolver,
                fileManager: fileManager,
                queries: [parameters.query],
                mode: parameters.mode,
                paths: parameters.paths,
                fileGlob: parameters.fileGlob,
                contextBefore: parameters.contextBefore,
                contextAfter: parameters.contextAfter,
                maxResults: parameters.maxResults,
                offset: parameters.offset,
                internalDir: internalDir,
                caseSensitive: parameters.caseSensitive,
                countOnly: parameters.isCountOnly
            ))
            return makeSearchSuccessResult(parameters: parameters, output: output, args: args)
        } catch let error as SearchExecutorError {
            if case .pathsNotFound = error {
                return makeErrorResult(
                    toolName: Self.name, args: args,
                    code: .fileNotFound,
                    message: error.errorDescription
                        ?? "Path not found. Check the path spelling, or omit paths to search the work folder."
                )
            }
            throw error
        }
    }

    func makeSearchSuccessResult(
        parameters: SearchParameters,
        output: SearchExecutorOutput,
        args: [String: Any]
    ) -> ToolExecutionResult {
        let data = Self.buildSearchData(parameters: parameters, output: output)
        return makeSuccessResult(
            toolName: Self.name, args: args,
            data: data,
            meta: ToolResultMeta(truncated: output.truncated, warnings: output.warnings)
        )
    }

    static func buildSearchData(
        parameters: SearchParameters,
        output: SearchExecutorOutput
    ) -> SearchData {
        let isCountOnly = parameters.isCountOnly
        let paging = searchPagingFields(offset: parameters.offset, truncated: output.truncated, pageCount: output.pageCount)
        let matches = isCountOnly ? [] : SearchFileGroup.group(output.matches)
        let filenameMatches = output.filenameMatches.isEmpty ? nil : output.filenameMatches
        let skippedFiles = output.skipped.isEmpty ? nil : SkippedFileGroup.group(output.skipped)
        return SearchData(
            query: parameters.query,
            matches: matches,
            count: output.pageCount,
            offset: paging.offset,
            has_more: paging.hasMore,
            next_offset: paging.nextOffset,
            total_matches: output.totalMatches,
            hit_files: isCountOnly ? output.hitFiles : nil,
            file_counts: isCountOnly ? output.fileCounts : nil,
            filename_matches: filenameMatches,
            skipped_files: skippedFiles,
            skipped_binary_count: output.skippedBinaryCount > 0 ? output.skippedBinaryCount : nil
        )
    }

    private static func searchPagingFields(
        offset: Int, truncated: Bool, pageCount: Int
    ) -> (offset: Int?, hasMore: Bool?, nextOffset: Int?) {
        (
            offset: offset > 0 ? offset : nil,
            hasMore: truncated ? true : nil,
            nextOffset: truncated ? offset + pageCount : nil
        )
    }
}
