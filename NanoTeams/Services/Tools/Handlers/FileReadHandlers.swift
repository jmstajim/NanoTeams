import Foundation

/// Names skipped by `list_files` and `search` directory traversal.
/// Allows useful dotfiles (.gitignore, .env, .eslintrc) while filtering noise.
// `list_files` asks the SAME question every other walk asks — see `WalkSkipRules.shouldSkip`.
// It used to hold a copy of the name set, which is one layer further from a grep for the rule
// than the direct callers are, and is exactly how a consumer survives a migration unnoticed.

private typealias TN = ToolNames
private typealias JS = JSONSchema

// MARK: - read_file

nonisolated struct ReadFileTool: ToolHandler {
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

    static func makeInstance(dependencies: ToolHandlerDependencies) -> Self {
        Self(resolver: dependencies.resolver, fileManager: dependencies.fileManager, lineLimit: dependencies.readFileMaxLines)
    }

    func handle(context _: ToolExecutionContext, args: [String: Any]) async -> ToolExecutionResult {
        await ToolErrorHandler.execute(toolName: Self.name, args: args) {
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
            case .rejected(let err): return err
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
            case .text(let content, let enc): fullContent = content; encoding = enc
            case .failure(let err): return err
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
            if let byteErr = Self.oversizeByteError(
                args: args, path: path, byteCount: fullContent.utf8.count,
                totalLines: totalLines, lineLimit: lineLimit) {
                return byteErr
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
}

// MARK: - read_lines

nonisolated struct ReadLinesTool: ToolHandler {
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

    static func makeInstance(dependencies: ToolHandlerDependencies) -> Self {
        Self(resolver: dependencies.resolver, fileManager: dependencies.fileManager, lineLimit: dependencies.readFileMaxLines)
    }

    func handle(context _: ToolExecutionContext, args: [String: Any]) async -> ToolExecutionResult {
        await ToolErrorHandler.execute(toolName: Self.name, args: args) {
            let path = try requiredString(args, "path")
            let startLineRaw = try requiredInt(args, "start_line")
            let endLineRaw = optionalInt(args, "end_line") ?? 0
            let includeLineNumbers = optionalBool(args, "include_line_numbers", default: true)

            // `endLineRaw <= 0` is the "read to EOF" intent (omitted / 0 / -1
            // all collapse here). Per CORE_PRINCIPLES the runtime absorbs
            // LLM sloppiness silently — no error envelope.
            let readToEOF = endLineRaw <= 0

            // Transposed range (e.g. start: 100, end: 50) clearly meant 50..100.
            // Swap and proceed per R1.8.4, surfacing a warning note per REC.5.
            let startLine: Int
            let endLine: Int
            var swapWarnings: [String] = []
            if !readToEOF && endLineRaw < startLineRaw {
                startLine = endLineRaw
                endLine = startLineRaw
                swapWarnings.append(
                    "start_line (\(startLineRaw)) exceeded end_line (\(endLineRaw)); swapped to \(startLine)\u{2013}\(endLine). Omit end_line to read forward from start_line.")
            } else {
                startLine = startLineRaw
                endLine = endLineRaw
            }

            guard startLine >= 1 else {
                throw ToolArgumentError.invalidValue(
                    key: "start_line", detail: "must be >= 1 (lines are numbered from 1).")
            }

            // Resolve + validate. read_lines omits the not-found hint.
            let fileURL: URL
            switch try FileReadSupport.resolveReadableFile(
                toolName: Self.name, args: args, path: path,
                resolver: resolver, fileManager: fileManager, notFoundNext: nil
            ) {
            case .file(let url): fileURL = url
            case .rejected(let err): return err
            }

            let content: String
            switch try FileReadSupport.extractContent(
                toolName: Self.name, args: args, path: path, fileURL: fileURL, resolver: resolver
            ) {
            case .text(let extracted, _): content = extracted
            case .failure(let err): return err
            }
            // `TextLines` — the same model `read_file`, `write_file` and `edit_file` number by.
            let allLines = TextLines.split(content)
            let totalLines = allLines.count

            struct ReadRangeData: Codable {
                var path: String
                var content: String
                var start_line: Int
                var end_line: Int
                var total_lines: Int
                /// Where to resume when the requested range was capped by `lineLimit`, or `nil`
                /// when the requested range completed uncapped.
                var next_start_line: Int?
            }

            // An empty file has no lines, so no `start_line` is past its end: it reads as what it
            // is — nothing — the way `read_file` answers it, rather than as a range error naming
            // "between 1 and 0".
            if totalLines == 0 {
                return makeSuccessResult(
                    toolName: Self.name, args: args,
                    data: ReadRangeData(
                        path: path, content: "", start_line: 0, end_line: 0, total_lines: 0,
                        next_start_line: nil),
                    meta: ToolResultMeta(warnings: swapWarnings))
            }

            guard startLine <= totalLines else {
                // The fault AND the repair in one sentence (playbook R1.8.1): the value form
                // to send next, plus the machine-copyable call in `next` — the same shape
                // `read_file`'s over-cap rejection hands back.
                return makeErrorResult(
                    toolName: Self.name, args: args,
                    code: .rangeOutOfBounds,
                    message: "start_line \(startLine) exceeds file length \(totalLines) — send start_line between 1 and \(totalLines).",
                    next: NextHint(
                        suggested_cmd: ToolNames.readLines,
                        suggested_args: ["path": .string(path), "start_line": .int(1)],
                        reason: "Read from the top of the file (auto-capped; follow next_start_line for the rest)"
                    )
                )
            }

            let requestedEndLine = readToEOF ? totalLines : min(endLine, totalLines)

            // `lineLimit == 0` is the "unlimited" sentinel. A capped read is signalled by
            // `next_start_line` in the envelope rather than by asking the model to notice
            // `end_line < total_lines` and then compute `end_line + 1` — the same arithmetic
            // instruction removed from `search`'s paging, on a much hotter path.
            let actualEndLine: Int
            if lineLimit > 0 {
                actualEndLine = min(requestedEndLine, startLine + lineLimit - 1)
            } else {
                actualEndLine = requestedEndLine
            }
            let selectedLines = Array(allLines[(startLine - 1)..<actualEndLine])

            let resultContent: String
            if includeLineNumbers {
                let maxLineNum = actualEndLine
                let padWidth = max(4, String(maxLineNum).count + 1)
                resultContent = selectedLines.enumerated().map { idx, line in
                    let num = String(startLine + idx)
                    let padded = num.padding(toLength: padWidth, withPad: " ", startingAt: 0)
                    return "\(padded)\u{2502} \(line)"
                }.joined(separator: "\n")
            } else {
                resultContent = selectedLines.joined(separator: "\n")
            }

            return makeSuccessResult(
                toolName: Self.name, args: args,
                data: ReadRangeData(
                    path: path,
                    content: resultContent,
                    start_line: startLine,
                    end_line: actualEndLine,
                    total_lines: totalLines,
                    next_start_line: actualEndLine < requestedEndLine ? actualEndLine + 1 : nil
                ),
                meta: ToolResultMeta(warnings: swapWarnings)
            )
        }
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
            let nameGlob = optionalString(args, "name_glob").flatMap {
                let trimmed = $0.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            }
            // Validate up front so a bad glob surfaces as a typed error instead of fail-closing
            // on every entry, rewritten in `name_glob`'s vocabulary (R1.8.3).
            let compiledNameGlob = try Self.compileNameGlob(nameGlob, depth: depth)

            let dirURL = try resolver.resolveFileURL(relativePath: path)

            // Two states, two codes. One guard used to cover both and the message
            // asserted the SECOND: a path that does not exist at all was answered
            // "Not a directory: x", so the model concluded the path was a file and
            // reached for `read_file` — a second failure for the same typo.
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

            // Entry paths are relative to the WORK-FOLDER ROOT, not to the listed
            // directory — mirrors SearchExecutor, and makes every entry a verbatim
            // valid argument for the file tools (which all resolve from the root
            // via SandboxPathResolver). Derived from the RESOLVED url rather than
            // the raw arg so it reflects whatever the resolver actually did with
            // absolute paths and redundant work-folder-name components.
            let rootPrefix: String = {
                let rootComponents = resolver.workFolderRoot.standardizedFileURL.pathComponents
                let dirComponents = dirURL.standardizedFileURL.pathComponents
                guard dirComponents.count > rootComponents.count else { return "" }
                return dirComponents.dropFirst(rootComponents.count).joined(separator: "/").precomposedStringWithCanonicalMapping
            }()

            var entries: [(path: String, isDir: Bool)] = []
            // Links that lead out of the work folder, named rather than silently dropped:
            // `bash`'s own `ls` shows them and `search` reports them, so a listing that just
            // omits them reads as a broken tool. A hidden location stays silent, as the
            // internal directory always has.
            var linksOutside: [String] = []
            let maxEntries = ToolConstants.maxDirectoryEntries
            let fm = fileManager
            let internalDir = self.internalDir

            // Collect ONE entry past the cap as a probe. Stopping exactly at the cap
            // cannot distinguish "the directory holds exactly `maxEntries`" from
            // "there was more", so the old `>= maxEntries` flagged a complete listing
            // as truncated and provoked a needless narrowing re-call.
            func listDir(at url: URL, relativePath: String, currentDepth: Int) {
                guard currentDepth <= levels else { return }
                guard entries.count <= maxEntries else { return }

                guard let rawContents = try? fm.contentsOfDirectory(atPath: url.path) else { return }
                // Sort BEFORE capping at `maxEntries` so truncated listings are deterministic across
                // runs and preserve prefix-cache stability (KF6 / R4.2.1).
                let contents = rawContents.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
                // Each entry is judged where it really is, as `read_file` would judge it: a link
                // a role's bash planted must not list what lies outside the work folder, and a
                // hidden location inside it (a credential store, an agent token) is left
                // out silently, like the internal directory (#375). One `realpath` per DIRECTORY;
                // only a symlink entry pays its own.
                let realDir = SandboxPathResolver.canonicalPath(url.path)

                for name in contents {
                    guard entries.count <= maxEntries else { return }
                    guard !WalkSkipRules.shouldSkip(name: name) else { continue }

                    let itemURL = url.appendingPathComponent(name)
                    if let internalDir, SandboxPathResolver.isWithin(candidate: itemURL, container: internalDir) { continue }
                    let isLink = (try? itemURL.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink ?? false
                    let realItem = isLink
                        ? SandboxPathResolver.canonicalPath(itemURL.path)
                        : (realDir as NSString).appendingPathComponent(name)
                    guard resolver.permits(canonicalPath: realItem) else {
                        if isLink, !resolver.hides(canonicalPath: realItem) {
                            linksOutside.append(
                                relativePath.isEmpty ? name : "\(relativePath)/\(name)")
                        }
                        continue
                    }
                    var itemIsDir: ObjCBool = false
                    guard fm.fileExists(atPath: itemURL.path, isDirectory: &itemIsDir) else {
                        continue
                    }

                    let entryPath = (relativePath.isEmpty ? name : "\(relativePath)/\(name)").precomposedStringWithCanonicalMapping

                    // `name_glob` filters which entries are LISTED; recursion
                    // below is unconditional so nested matches under a non-
                    // matching subdirectory are still reachable (mirrors
                    // SearchExecutor's file-glob-filters-files / always-recurse).
                    let matchesGlob = compiledNameGlob?.matches(name.precomposedStringWithCanonicalMapping) ?? true

                    if matchesGlob {
                        entries.append((path: entryPath, isDir: itemIsDir.boolValue))
                    }

                    if itemIsDir.boolValue && currentDepth < levels {
                        listDir(at: itemURL, relativePath: entryPath, currentDepth: currentDepth + 1)
                    }
                }
            }

            listDir(at: dirURL, relativePath: rootPrefix, currentDepth: 1)

            // Drop the probe BEFORE sorting: in `contentsOfDirectory` order the last
            // element is already arbitrary, whereas after sorting it would be a
            // semantically meaningful entry.
            let truncated = entries.count > maxEntries
            if truncated { entries.removeLast() }

            // Sorted by full PATH, not by basename. Basename order was a natural fit
            // while each entry carried its own `name`; against a bare path list it
            // interleaves directories (`b/apple.txt` before `a/zebra.txt`) and reads
            // as unsorted — a known trigger for re-calling the tool. Path order keeps
            // each subtree contiguous. `localizedStandardCompare` still gives natural
            // numeric ordering, so `f2.txt` precedes `f10.txt`.
            entries.sort { $0.path.localizedStandardCompare($1.path) == .orderedAscending }

            var files: [String] = []
            var dirs: [String] = []
            for entry in entries {
                if entry.isDir { dirs.append(entry.path) } else { files.append(entry.path) }
            }

            /// Files and directories are split into two arrays rather than carried as
            /// tagged objects: the key names are self-describing, so the discriminator
            /// costs no schema text (which ships on every request), a file structurally
            /// cannot appear under `dirs`, and no marker rides inside the path string
            /// the model copies verbatim into the other file tools.
            ///
            /// Both arrays are always emitted, including empty ones — unlike
            /// `SearchData`'s nil-out of `skipped_files`, an empty `dirs` here is the
            /// real answer ("no subdirectories"), not an absent exception marker.
            ///
            /// `count` is the number of entries RETURNED, not the size of the
            /// directory: when truncated it equals the cap, and `meta` carries that
            /// fact.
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
                    count: files.count + dirs.count,
                    files: files,
                    dirs: dirs
                ),
                meta: ToolResultMeta(
                    truncated: truncated,
                    warnings: (truncated
                        ? ["Listing capped at \(maxEntries) entries. Narrow with name_glob, or list a subdirectory."]
                        : [])
                        + (linksOutside.isEmpty
                            ? []
                            : ["Not listed, symlink points outside the work folder: "
                                + linksOutside.sorted().joined(separator: ", ")])
                )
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
            // `query` is optional: an empty/omitted query is the "list files"
            // trigger (paired with file_glob or paths). `requiredString` would
            // reject an omitted key and block that path.
            let query = optionalString(canonicalArgs, "query") ?? ""
            let rawMode = optionalString(canonicalArgs, "mode")
            guard let mode = SearchMode(strict: rawMode) else {
                throw ToolArgumentError.invalidValue(
                    key: "mode",
                    detail: "must be one of: substring, regex; received '\(rawMode ?? "")'. Fix the value, or omit the argument."
                )
            }
            let caseSensitive = optionalBool(canonicalArgs, "case_sensitive", default: false)
            let countOnly = optionalBool(canonicalArgs, "count_only", default: false)
            // Normalize constraints so a present-but-empty value can't pose as a real one.
            let paths = optionalStringArray(canonicalArgs, "paths")?
                .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            let fileGlob = try Self.normalizeFileGlob(optionalString(canonicalArgs, "file_glob"))
            let maxResults = optionalInt(canonicalArgs, "max_results") ?? defaultMaxResults
            let offset = optionalInt(canonicalArgs, "offset") ?? 0
            let contextBefore = optionalInt(canonicalArgs, "context_before") ?? defaultContextBefore
            let contextAfter = optionalInt(canonicalArgs, "context_after") ?? defaultContextAfter

            let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
            let hasConstraint = fileGlob != nil || (paths?.isEmpty == false)

            // Empty query + a narrowing constraint = "list matching files".
            // Handled here, BEFORE the exploratory branch, because an empty
            // query has nothing to expand semantically. `count_only: true` also
            // runs the exact plain count pass rather than semantic expansion.
            if trimmedQuery.isEmpty {
                guard hasConstraint else {
                    return makeErrorResult(
                        toolName: Self.name, args: canonicalArgs,
                        code: .invalidArgs,
                        message: "empty query requires file_glob or paths to list files; otherwise provide a search keyword"
                    )
                }
                // Falls through to the plain executor below in list mode.
            } else if exploratory && !countOnly {
                let payload = try ExploratorySearchPayload(
                    query: query,
                    mode: mode,
                    paths: paths,
                    fileGlob: fileGlob,
                    contextBefore: contextBefore,
                    contextAfter: contextAfter,
                    maxResults: maxResults,
                    offset: offset,
                    caseSensitive: caseSensitive,
                    countOnly: false
                )
                return ToolExecutionResult(
                    toolName: Self.name,
                    argumentsJSON: encodeArgsToJSON(canonicalArgs),
                    outputJSON: makeSuccessEnvelope(
                        data: ["query": query, "status": "exploring"]
                    ),
                    isError: false,
                    signal: .exploratorySearch(payload)
                )
            }

            // Plain search path: delegate to SearchExecutor.
            let output: SearchExecutorOutput
            do {
                output = try await SearchExecutor.run(SearchExecutorInput(
                    workFolderRoot: workFolderRoot,
                    resolver: resolver,
                    fileManager: fileManager,
                    queries: [query],
                    mode: mode,
                    paths: paths,
                    fileGlob: fileGlob,
                    contextBefore: contextBefore,
                    contextAfter: contextAfter,
                    maxResults: maxResults,
                    offset: offset,
                    internalDir: internalDir,
                    caseSensitive: caseSensitive,
                    countOnly: countOnly && !trimmedQuery.isEmpty
                ))
            } catch let error as SearchExecutorError {
                if case .pathsNotFound = error {
                    return makeErrorResult(
                        toolName: Self.name, args: canonicalArgs,
                        code: .fileNotFound,
                        message: error.errorDescription
                            ?? "Path not found. Check the path spelling, or omit paths to search the work folder."
                    )
                }
                throw error
            }

            let isCountOnly = countOnly && !trimmedQuery.isEmpty

            struct SearchData: Codable {
                var query: String
                /// Content hits folded by file — see `SearchFileGroup` for why the envelope
                /// carries a different shape from the executor's per-hit `SearchMatch`.
                var matches: [SearchFileGroup]
                /// Results on this page that `offset` advances over — content hits normally,
                /// `file_counts` in `count_only` mode, or `filename_matches` in list mode.
                var count: Int
                /// Echoed so a paging caller can see which slice it got back.
                var offset: Int?
                /// Another page exists. Repeat the call with `offset: next_offset`.
                var has_more: Bool?
                /// Where the next page starts. Present exactly when `has_more` is.
                var next_offset: Int?
                /// Exact total for the paged list (or exact corpus match count in `count_only` mode).
                var total_matches: Int?
                /// Exact number of files with >= 1 match when `count_only: true`.
                var hit_files: Int?
                /// Per-file exact match counts (paged) when `count_only: true`.
                var file_counts: [SearchFileCount]?
                var filename_matches: [FilenameMatch]?
                var skipped_files: [SkippedFileGroup]?
                var skipped_binary_count: Int?
            }

            return makeSuccessResult(
                toolName: Self.name, args: canonicalArgs,
                data: SearchData(
                    query: query,
                    matches: isCountOnly ? [] : SearchFileGroup.group(output.matches),
                    count: output.pageCount,
                    offset: offset > 0 ? offset : nil,
                    has_more: output.truncated ? true : nil,
                    next_offset: output.truncated ? offset + output.pageCount : nil,
                    total_matches: output.totalMatches,
                    hit_files: isCountOnly ? output.hitFiles : nil,
                    file_counts: isCountOnly ? output.fileCounts : nil,
                    filename_matches: output.filenameMatches.isEmpty ? nil : output.filenameMatches,
                    skipped_files: output.skipped.isEmpty ? nil : SkippedFileGroup.group(output.skipped),
                    skipped_binary_count: output.skippedBinaryCount > 0 ? output.skippedBinaryCount : nil
                ),
                meta: ToolResultMeta(truncated: output.truncated, warnings: output.warnings)
            )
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
