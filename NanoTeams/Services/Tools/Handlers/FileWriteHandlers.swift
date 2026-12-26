import Foundation

private typealias TN = ToolNames
private typealias JS = JSONSchema

// MARK: - write_file

nonisolated struct WriteFileTool: SandboxFileToolHandler {
    static let name = TN.writeFile
    static let schema = ToolSchema(
        name: TN.writeFile,
        description: "Write content to a file, replacing the entire file (partial content loses the rest). Creates parent directories if needed.",
        parameters: JS.object(
            properties: [
                "path": JS.string("Relative path to file"),
                "content": JS.string(),
            ],
            required: ["path", "content"]
        )
    )
    static let category: ToolCategory = .fileWrite
    /// `create_dirs` was this tool's own argument until 2026-09-06 (missing parents have been
    /// created unconditionally since), and models that learned it still send it.
    static let undeclaredArguments: [String: UndeclaredArgument] = ToolArgumentVocabulary.aliases(
        ToolArgumentVocabulary.bodyAlternatives, of: "content"
    ).merging([
        "file_path": .alias(of: "path"),
        "create_dirs": .ignored(reason: "missing parent folders are always created"),
    ]) { _, new in new }
    static let blockedInDefaultStorage = true

    let resolver: SandboxPathResolver
    // `nonisolated(unsafe)`: see `ToolHandlerDependencies.fileManager`.
    nonisolated(unsafe) let fileManager: FileManager

    func handleSafely(args: [String: Any]) async throws -> ToolExecutionResult {
        let path = try requiredString(args, "path")
        let content = try requiredString(args, "content")

        let fileURL = try resolver.resolveFileURL(relativePath: path)
        let trimmedPath = path.trimmingCharacters(in: .whitespacesAndNewlines)
        var targetIsDir: ObjCBool = false
        let targetExists = fileManager.fileExists(atPath: fileURL.path, isDirectory: &targetIsDir)
        if trimmedPath.isEmpty
            || trimmedPath == "."
            || fileURL.standardizedFileURL == resolver.workFolderRoot.standardizedFileURL
            || (targetExists && targetIsDir.boolValue) {
            return makeErrorResult(
                toolName: Self.name, args: args,
                code: .notAFile,
                message: "Path '\(path)' is a directory, not a file — pass a relative file path inside the work folder.",
                next: NextHint.listing(trimmedPath.isEmpty ? "." : path)
            )
        }

        let parentDir = fileURL.deletingLastPathComponent()

        var isDir: ObjCBool = false
        let parentExists = fileManager.fileExists(atPath: parentDir.path, isDirectory: &isDir)

        // Missing parents are created — what the description promises and what every
        // caller gets. Until 2026-09-06 an undeclared `create_dirs` argument could switch
        // that off, and the one branch it opened rejected the write with a hint to send
        // the argument back — a parameter the schema never showed the model (R3.4.4).
        // The rejection below names the parent RELATIVE to the work folder
        // (`parentDir.path` was absolute — the one thing `SandboxPathResolver` is careful
        // never to leak) and says what to send next (playbook R1.8.1).
        let parentRelative = (path as NSString).deletingLastPathComponent
        if !parentExists {
            try fileManager.createDirectory(at: parentDir, withIntermediateDirectories: true)
        } else if !isDir.boolValue {
            return makeErrorResult(
                toolName: Self.name, args: args,
                code: .notADirectory,
                message: "Parent path is not a directory: \(parentRelative) is a file — name a directory path.",
                next: NextHint.listingParent(of: parentRelative)
            )
        }

        let fileExisted = fileManager.fileExists(atPath: fileURL.path)
        // Written through a directory this holds open and has verified, so neither the
        // directory nor the name can be swapped for a link under the write (#376).
        try VerifiedFile.writeAtomically(Data(content.utf8), to: fileURL, resolver: resolver)

        struct WriteFileData: Codable {
            var path: String
            var size: Int
            var created: Bool
        }

        return makeSuccessResult(
            toolName: Self.name, args: args,
            data: WriteFileData(
                path: path,
                size: content.utf8.count,
                created: !fileExisted
            )
        )
    }
}

// MARK: - edit_file

nonisolated struct EditFileTool: SandboxFileToolHandler {
    static let name = TN.editFile
    static let schema = ToolSchema(
        name: TN.editFile,
        description: "Replace `old_text` with `new_text` in a file. Leading, trailing and interior whitespace drift in `old_text` is tolerated.",
        parameters: JS.object(
            properties: [
                "path": JS.string("Relative path to file"),
                "old_text": JS.string("Text to find."),
                "new_text": JS.string("Replacement text."),
                "replace_all": JS.boolean("Replace every occurrence; without it an ambiguous `old_text` is rejected."),
            ],
            required: ["path", "old_text", "new_text"]
        )
    )
    static let category: ToolCategory = .fileWrite
    /// The agent-harness spellings (`ToolArgumentVocabulary.filePath`), all three.
    static let undeclaredArguments: [String: UndeclaredArgument] = [
        "file_path": .alias(of: "path"),
        "old_string": .alias(of: "old_text"),
        "new_string": .alias(of: "new_text"),
    ]
    static let blockedInDefaultStorage = true

    let resolver: SandboxPathResolver
    // `nonisolated(unsafe)`: see `ToolHandlerDependencies.fileManager`.
    nonisolated(unsafe) let fileManager: FileManager

    private struct EditMatchOutcome {
        let newContent: String
        let count: Int
        let matchedIgnoringTrailingWhitespace: Bool
        let matchedIgnoringIndentation: Bool
        let matchedIgnoringInteriorWhitespace: Bool
        let indentationPassedThroughLines: Int
    }

    private static func readEditableFileContent(
        at fileURL: URL, path: String, args: [String: Any],
        resolver: SandboxPathResolver, fileManager: FileManager
    ) throws -> Result<String, ToolExecutionResult> {
        var isDir: ObjCBool = false
        guard fileManager.fileExists(atPath: fileURL.path, isDirectory: &isDir) else {
            return .failure(makeErrorResult(
                toolName: name, args: args,
                code: .fileNotFound, message: "File not found: \(path)",
                next: NextHint.listingParent(of: path)
            ))
        }
        if isDir.boolValue {
            let trimmedPath = path.trimmingCharacters(in: .whitespacesAndNewlines)
            return .failure(makeErrorResult(
                toolName: name, args: args,
                code: .notAFile,
                message: "Path is a directory: \(path) — edit_file modifies files only; name a file inside it.",
                next: NextHint.listing(trimmedPath.isEmpty ? "." : path)
            ))
        }
        guard let content = String(
            data: try VerifiedFile.readData(fileURL, resolver: resolver), encoding: .utf8)
        else {
            return .failure(makeErrorResult(
                toolName: name, args: args,
                code: .commandFailed,
                message: "File is not valid UTF-8 — appears to be binary or in another encoding: \(path). Choose a text file, or use write_file to replace this one whole."
            ))
        }
        return .success(content)
    }

    private static func buildEditCandidates(oldText: String, newText: String) -> [EditCandidate] {
        let stripped = stripLineNumberPrefixes(oldText)
        let unescaped = unescapeJSONSequences(oldText)
        var candidates = [EditCandidate(old: oldText, new: newText)]
        if !stripped.isEmpty && stripped != oldText {
            candidates.append(EditCandidate(old: stripped, new: stripLineNumberPrefixes(newText)))
        }
        if unescaped != oldText {
            candidates.append(EditCandidate(old: unescaped, new: unescapeJSONSequences(newText)))
        }
        return candidates
    }

    private static func applyExactOrTolerantEdit(
        content: String,
        candidates: [EditCandidate],
        path: String,
        replaceAll: Bool,
        args: [String: Any]
    ) -> Result<EditMatchOutcome, ToolExecutionResult> {
        switch selectExactCandidate(in: content, candidates: candidates, replaceAll: replaceAll) {
        case .ambiguous(let count):
            return .failure(exactAmbiguityError(args: args, count: count))
        case .matched(let winner, let range):
            let count = replaceAll ? (content.components(separatedBy: winner.old).count - 1) : 1
            let newContent = replaceAll
                ? content.replacingOccurrences(of: winner.old, with: winner.new)
                : content.replacingCharacters(in: range, with: winner.new)
            return .success(EditMatchOutcome(
                newContent: newContent, count: count,
                matchedIgnoringTrailingWhitespace: false,
                matchedIgnoringIndentation: false,
                matchedIgnoringInteriorWhitespace: false,
                indentationPassedThroughLines: 0))
        case .none:
            return applyTolerantOutcome(
                whitespaceTolerantEdit(content: content, candidates: candidates, replaceAll: replaceAll),
                path: path, args: args)
        }
    }

    private enum ExactCandidateSelection {
        case matched(EditCandidate, Range<String.Index>)
        case ambiguous(Int)
        case none
    }

    private static func selectExactCandidate(
        in content: String, candidates: [EditCandidate], replaceAll: Bool
    ) -> ExactCandidateSelection {
        var transformedAmbiguousCount: Int?
        for (index, candidate) in candidates.enumerated() {
            guard let range = content.range(of: candidate.old) else { continue }
            if !replaceAll {
                let occurrences = content.components(separatedBy: candidate.old).count - 1
                if occurrences > 1 {
                    if index == 0 { return .ambiguous(occurrences) }
                    if transformedAmbiguousCount == nil { transformedAmbiguousCount = occurrences }
                    continue
                }
            }
            return .matched(candidate, range)
        }
        return transformedAmbiguousCount.map(ExactCandidateSelection.ambiguous) ?? .none
    }

    private static func applyTolerantOutcome(
        _ tolerant: TolerantEditOutcome, path: String, args: [String: Any]
    ) -> Result<EditMatchOutcome, ToolExecutionResult> {
        switch tolerant {
        case .replaced(let replacedContent, let replacedCount, let kind):
            return .success(makeTolerantMatchOutcome(
                content: replacedContent, count: replacedCount, kind: kind))
        case .ambiguous(let matchCount):
            return .failure(makeErrorResult(
                toolName: name, args: args,
                code: .anchorAmbiguous,
                message: "old_text matches \(matchCount) regions when ignoring trailing whitespace — include more surrounding lines to disambiguate."
            ))
        case .notFound(let diagnosis):
            return .failure(makeErrorResult(
                toolName: name, args: args,
                code: .anchorNotFound,
                message: diagnosis.message(path: path),
                details: diagnosis.details
            ))
        }
    }

    private static func makeTolerantMatchOutcome(
        content: String, count: Int, kind: TolerantMatchKind
    ) -> EditMatchOutcome {
        switch kind {
        case .trailingWhitespace:
            return EditMatchOutcome(
                newContent: content, count: count,
                matchedIgnoringTrailingWhitespace: true,
                matchedIgnoringIndentation: false,
                matchedIgnoringInteriorWhitespace: false,
                indentationPassedThroughLines: 0)
        case .indentation(let leadingRewritten, let passedThrough):
            return EditMatchOutcome(
                newContent: content, count: count,
                matchedIgnoringTrailingWhitespace: false,
                matchedIgnoringIndentation: leadingRewritten,
                matchedIgnoringInteriorWhitespace: false,
                indentationPassedThroughLines: passedThrough)
        case .interiorWhitespace(let alsoReindented, let passedThrough):
            return EditMatchOutcome(
                newContent: content, count: count,
                matchedIgnoringTrailingWhitespace: false,
                matchedIgnoringIndentation: alsoReindented,
                matchedIgnoringInteriorWhitespace: true,
                indentationPassedThroughLines: passedThrough)
        }
    }

    private static func buildNoOpWarning(
        outcome: EditMatchOutcome, oldText: String, newText: String
    ) -> String? {
        guard oldText != newText else { return nil }
        if outcome.matchedIgnoringInteriorWhitespace {
            return "The edit left the file unchanged: old_text and new_text differ only "
                + "inside whitespace runs, where the file's own spacing wins. To change "
                + "spacing itself, old_text must match the file exactly."
        }
        if outcome.matchedIgnoringIndentation {
            return "The edit left the file unchanged: old_text and new_text differ only "
                + "in leading whitespace, where the file's own indentation wins. To "
                + "change indentation itself, old_text must match the file exactly."
        }
        if outcome.matchedIgnoringTrailingWhitespace {
            return "The edit left the file unchanged: old_text and new_text differ only in trailing whitespace."
        }
        return nil
    }

    private static func buildPassThroughWarning(outcome: EditMatchOutcome) -> String? {
        let count = outcome.indentationPassedThroughLines
        guard count > 0 else { return nil }
        let rewriteClause = outcome.matchedIgnoringIndentation
            ? "Anchor indentation was rewritten to match the file. " : ""
        let noun = count == 1 ? "line" : "lines"
        let pronoun = count == 1 ? "it" : "them"
        return rewriteClause
            + "\(count) new \(noun) kept your own indentation — the anchor showed no depth for \(pronoun). "
            + "Re-read the region if it must match the file's style."
    }

    private struct EditFileData: Codable {
        var path: String
        var replacements_made: Int
        var matched_ignoring_trailing_whitespace: Bool?
        var matched_ignoring_indentation: Bool?
        var matched_ignoring_interior_whitespace: Bool?
        var start_line: Int?
        var end_line: Int?
    }

    func handleSafely(args: [String: Any]) async throws -> ToolExecutionResult {
        let path = try requiredString(args, "path")
        let oldText = try requiredString(args, "old_text")
        let newText = try requiredString(args, "new_text")
        let replaceAll = optionalBool(args, "replace_all", default: false)
        let fileURL = try resolver.resolveFileURL(relativePath: path)
        let content: String
        switch try Self.readEditableFileContent(
            at: fileURL, path: path, args: args, resolver: resolver, fileManager: fileManager
        ) {
        case .failure(let errorResult): return errorResult
        case .success(let loaded): content = loaded
        }
        let candidates = Self.buildEditCandidates(oldText: oldText, newText: newText)
        let outcome: EditMatchOutcome
        switch Self.applyExactOrTolerantEdit(
            content: content, candidates: candidates, path: path,
            replaceAll: replaceAll, args: args
        ) {
        case .failure(let errorResult): return errorResult
        case .success(let applied): outcome = applied
        }
        var warnings = [Self.buildPassThroughWarning(outcome: outcome)].compactMap { $0 }
        if let rejection = try Self.commitEditOutcome(
            outcome, originalContent: content, oldText: oldText, newText: newText,
            fileURL: fileURL, resolver: resolver, args: args, warnings: &warnings
        ) {
            return rejection
        }
        let editedSpan = EditedLineRange.compute(before: content, after: outcome.newContent)
        return makeSuccessResult(
            toolName: Self.name, args: args,
            data: EditFileData(
                path: path, replacements_made: outcome.count,
                matched_ignoring_trailing_whitespace: outcome.matchedIgnoringTrailingWhitespace ? true : nil,
                matched_ignoring_indentation: outcome.matchedIgnoringIndentation ? true : nil,
                matched_ignoring_interior_whitespace: outcome.matchedIgnoringInteriorWhitespace ? true : nil,
                start_line: editedSpan?.startLine,
                end_line: editedSpan?.endLine
            ),
            meta: ToolResultMeta(warnings: warnings)
        )
    }

    private static func commitEditOutcome(
        _ outcome: EditMatchOutcome,
        originalContent: String,
        oldText: String,
        newText: String,
        fileURL: URL,
        resolver: SandboxPathResolver,
        args: [String: Any],
        warnings: inout [String]
    ) throws -> ToolExecutionResult? {
        if outcome.newContent == originalContent {
            guard let noOpWarning = buildNoOpWarning(
                outcome: outcome, oldText: oldText, newText: newText
            ) else {
                return makeErrorResult(
                    toolName: Self.name, args: args, code: .invalidArgs,
                    message: "old_text and new_text are identical — no changes were written; pass different text in new_text to modify the file."
                )
            }
            warnings.append(noOpWarning)
            return nil
        }
        try VerifiedFile.writeAtomically(
            Data(outcome.newContent.utf8), to: fileURL, resolver: resolver)
        return nil
    }

    /// The exact path's ambiguity refusal. Same `ANCHOR_AMBIGUOUS` code as the tolerant path — so
    /// `ToolErrorNotePolicy.direction`'s `anchor_ambiguous` arm steers both identically — but a DIFFERENT
    /// sentence: the tolerant one says "when ignoring trailing whitespace", which is a false
    /// diagnosis here (this anchor matched byte-for-byte) and would send the model hunting a
    /// whitespace problem it does not have. Names `replace_all` because on this path, unlike the
    /// tolerant one, editing every occurrence is a coherent thing to have meant.
    static func exactAmbiguityError(args: [String: Any], count: Int) -> ToolExecutionResult {
        makeErrorResult(
            toolName: Self.name, args: args,
            code: .anchorAmbiguous,
            message: "old_text matches \(count) places in the file — include more surrounding lines to disambiguate, or pass replace_all: true to change every one."
        )
    }

    /// Matches the `read_lines` gutter forms: `6\t`, `6   │ `, `6  | `.
    /// Compiled once — the pattern is a literal, so `try!` either always succeeds
    /// or fails every test run; it cannot ship broken. NSRegularExpression is
    /// immutable, documented thread-safe, and now carries a `Sendable`
    /// conformance, so this needs no `nonisolated(unsafe)` escape hatch.
    private static let lineNumberPrefixPattern = try! NSRegularExpression(
        pattern: #"^\d+(\t|\s*[\x{2502}|]\s?)"#
    )

    /// Strips line-number prefixes from each line of text.
    /// Handles formats: `6\t`, `6   │ `, `6  | ` (from read_lines output).
    /// Only strips if ALL non-empty lines match the prefix pattern to avoid false
    /// positives — one pass: build the stripped lines while checking, and bail
    /// with the original text on the first non-matching non-empty line.
    private static func stripLineNumberPrefixes(_ text: String) -> String {
        let lines = text.components(separatedBy: "\n")
        var sawNonEmptyLine = false
        var stripped: [String] = []
        stripped.reserveCapacity(lines.count)
        for line in lines {
            guard !line.isEmpty else {
                stripped.append(line)
                continue
            }
            sawNonEmptyLine = true
            let range = NSRange(line.startIndex..., in: line)
            guard let match = lineNumberPrefixPattern.firstMatch(in: line, range: range) else {
                return text
            }
            stripped.append(String(line[Range(match.range, in: line)!.upperBound...]))
        }
        guard sawNonEmptyLine else { return text }
        return stripped.joined(separator: "\n")
    }

    /// Unescapes common JSON escape sequences that LLMs copy from read_file output.
    private static func unescapeJSONSequences(_ text: String) -> String {
        text.replacingOccurrences(of: "\\/", with: "/")
    }

    // MARK: Whitespace-tolerant fallback

    /// An anchor spelling paired with the replacement that belongs to it.
    ///
    /// The two anchor repairs (`stripLineNumberPrefixes`, `unescapeJSONSequences`) are applied to
    /// BOTH sides or neither, so a repair that located the region can never leave its own artefact
    /// in the file. Keeping them in one value is what makes that inseparable — the tolerant path
    /// picks its winner by index, several frames away from the caller that built the list, and a
    /// bare `[String]` of anchors beside a single `newText` is exactly how the two came apart.
    nonisolated struct EditCandidate {
        let old: String
        let new: String
    }

    /// Which tolerance located the window — disclosed to the model, because they
    /// differ in what they did to its `new_text` (nothing, vs re-indented it, vs
    /// kept the FILE's bytes for lines it merely reproduced).
    ///
    /// `indentation` carries how many replacement lines kept the model's OWN
    /// indentation because they pair with no window line (see
    /// `reindentToFileConvention`). It is a count rather than a flag so the
    /// disclosure can name a number instead of hedging. `leadingRewritten` gates
    /// the `matched_ignoring_indentation` flag: an emission that changed no leading
    /// whitespace (the replacement dropped every drifted anchor line) must not
    /// claim a re-indent that never happened.
    ///
    /// `interiorWhitespace` composes with the indentation repair (an anchor can
    /// drift in BOTH — CubeCraft attempts 3–4 dropped their leading indent after the
    /// old misdiagnosis told them whitespace was not the problem), so it carries the
    /// indentation facts alongside its own rather than suppressing them: a
    /// single-valued kind is exactly how the composed case would silently lose
    /// `matched_ignoring_indentation` and the pass-through warning.
    /// `alsoReindented` is true only when a line's leading whitespace actually
    /// changed — an identity emission must not disclose a re-indent that never
    /// happened.
    enum TolerantMatchKind {
        case trailingWhitespace
        case indentation(leadingRewritten: Bool, passedThroughLines: Int)
        case interiorWhitespace(alsoReindented: Bool, passedThroughLines: Int)
    }

    enum TolerantEditOutcome {
        /// `count` is always >= 1 — a zero-match scan returns `.notFound` instead.
        case replaced(newContent: String, count: Int, kind: TolerantMatchKind)
        /// The anchor trailing-trim-matched `count` (> 1) regions with replace_all off:
        /// it needs MORE surrounding lines, not a character-level correction.
        case ambiguous(count: Int)
        /// No window matched. The diagnosis is TYPED rather than a free string
        /// because the states disagree about what advice is even true — see
        /// `NotFoundDiagnosis`.
        case notFound(NotFoundDiagnosis)
    }

    /// Why `old_text` did not match, at the granularity the recovery differs at.
    ///
    /// This is typed rather than a `hint: String?` because the base sentence is not
    /// shared: telling a model to "match exactly including whitespace and
    /// indentation" is right when its anchor is nearly correct and actively WRONG
    /// when the text is not in the file at all — measured on a real run
    /// (MeditationApp task 24), 22 of 31 failures were anchors naming code that
    /// never existed, and every one of them was answered with whitespace advice.
    /// The model then perturbed indentation for another round. Each case therefore
    /// owns its whole message.
    enum NotFoundDiagnosis {
        /// Anchor is only whitespace — it would match any blank run anywhere.
        case whitespaceOnlyAnchor
        /// Anchor cannot fit: it has more lines than the file has.
        case anchorLongerThanFile(anchorLines: Int, fileLines: Int)
        /// SEVERAL windows match once indentation is ignored, so editing one would
        /// be a wrong-location guess. (A unique window always translates per line —
        /// see `reindentToFileConvention` — so ambiguity is the only refusal left
        /// on this route.) Carries the first window's exact bytes: matching one
        /// occurrence byte-for-byte is itself a way to disambiguate.
        case indentationMismatch(lines: [Int], fileText: String, replaceAllRequested: Bool = false)
        /// The anchor's first line was found, but the window breaks at
        /// `anchorLine` (0-based into the anchor).
        case diverges(anchorLine: Int, fileLine: Int, modelText: String, fileText: String?)
        /// The window exists once runs of spaces/tabs INSIDE the line are collapsed,
        /// but the edit was refused — the `cause` names why, because the two routes
        /// take different recoveries and prescribing the wrong one is the
        /// misdiagnosis class this state exists to remove. Carries the file's exact
        /// bytes, same as `indentationMismatch` and for the same reason.
        case interiorWhitespaceMismatch(lines: [Int], fileText: String, cause: InteriorRefusalCause)
        /// Not one line of the anchor appears in the file — under any ASCII
        /// spelling, interior-collapsed included. (Two shapes keep this message's
        /// whitespace denial imperfect, both accepted: a sub-line FRAGMENT with
        /// interior drift — the collapsed comparison is whole-line by design, a
        /// fragment's splice boundary inside a normalized line is undefined, and the
        /// motivating run's fragment attempt would have silently deleted the rest of
        /// the line — and interior UNICODE spaces (NBSP and friends), which
        /// `collapseInterior` deliberately leaves alone because inside a string
        /// literal they are content. Every whole-line ASCII anchor that reaches here
        /// makes the denial true.)
        case absent

        /// Why a collapse-located window was refused — only ambiguity remains (a
        /// unique window always translates per line). `ambiguous` carries whether
        /// `replace_all` was requested: the caller who asked for every occurrence
        /// must not be told to make the target unique — the occurrences differ in
        /// their spacing, which is a different blocker with a different cure.
        nonisolated enum InteriorRefusalCause {
            case ambiguous(replaceAllRequested: Bool)
        }

        /// The `details["diagnosis"]` key. Present for every state, because every
        /// state's message now SUPERSEDES the generic character-level steering in
        /// `ToolErrorNotePolicy.direction`.
        ///
        /// The two former "legacy" states were the exception until 2026-09-06, and for
        /// `.whitespaceOnlyAnchor` the composed result CONTRADICTED itself: the generic
        /// half says "make sure it matches exactly including whitespace and indentation"
        /// while the hint says "old_text is whitespace-only — anchor on adjacent
        /// non-blank lines instead". The first half is precisely the advice that produced
        /// the failure, and this file's own comment calls that shape "actively WRONG" for
        /// the states where it does not apply. `.anchorLongerThanFile` is the same class:
        /// an anchor with more lines than the file cannot be fixed by respelling its
        /// whitespace.
        var key: String? {
            switch self {
            case .indentationMismatch: "indentation_mismatch"
            case .diverges: "diverges"
            case .interiorWhitespaceMismatch: "interior_whitespace_mismatch"
            case .absent: "absent"
            case .whitespaceOnlyAnchor: "whitespace_only_anchor"
            case .anchorLongerThanFile: "anchor_longer_than_file"
            }
        }

        /// The structured half of the two shape diagnoses, kept in `details` for a reader
        /// that wants the fact without parsing prose. It is no longer concatenated onto
        /// `anchorNotFoundMessage` — see `key`.
        var hint: String? {
            switch self {
            case .whitespaceOnlyAnchor:
                "old_text is whitespace-only — anchor on adjacent non-blank lines instead."
            case .anchorLongerThanFile(let anchorLines, let fileLines):
                "old_text has more lines (\(anchorLines)) than the file (\(fileLines))."
            case .indentationMismatch, .diverges, .interiorWhitespaceMismatch, .absent:
                nil
            }
        }

        var details: [String: String]? {
            var dict: [String: String] = [:]
            if let hint { dict["hint"] = hint }
            if let key { dict["diagnosis"] = key }
            return dict.isEmpty ? nil : dict
        }

        func message(path: String) -> String {
            switch self {
            case .whitespaceOnlyAnchor:
                return "old_text is whitespace-only, so it cannot identify a location in "
                    + "\(path). Anchor on the nearest non-blank lines above and below the "
                    + "span you want to change, and put the blank lines inside old_text."
            case .anchorLongerThanFile(let anchorLines, let fileLines):
                return "old_text has \(anchorLines) lines but \(path) has \(fileLines), so it "
                    + "cannot match anywhere. Re-read the file and copy a span that fits it."
            case .indentationMismatch(let lines, let fileText, let replaceAllRequested):
                return Self.indentationMismatchMessage(
                    path: path, lines: lines, fileText: fileText, replaceAllRequested: replaceAllRequested)
            case .interiorWhitespaceMismatch(let lines, let fileText, let cause):
                return Self.interiorWhitespaceMessage(path: path, lines: lines, fileText: fileText, cause: cause)
            case .diverges(let anchorLine, let fileLine, let modelText, let fileText):
                let found = fileText.map { "the file has `\($0)`" } ?? "the file ends"
                return "old_text starts matching \(path) at line \(fileLine - anchorLine + 1), "
                    + "but line \(anchorLine + 1) of your old_text is `\(modelText)` while "
                    + "\(found) at line \(fileLine + 1). Re-read that region — your copy is stale."
            case .absent:
                return "old_text not found: none of its lines appear in \(path). "
                    + "Re-read the file before editing — this is not a whitespace problem. "
                    + "(If you copied from read_lines output, drop the line-number gutter.)"
            }
        }

        private static func indentationMismatchMessage(
            path: String, lines: [Int], fileText: String, replaceAllRequested: Bool
        ) -> String {
            let detailAndAdvice: String
            if replaceAllRequested {
                detailAndAdvice = "the occurrences differ in their indentation, so replace_all "
                    + "cannot treat them as one — edit each occurrence separately, anchored "
                    + "with a neighbouring line. "
            } else {
                detailAndAdvice = "the anchor fits several regions that differ only in their "
                    + "indentation, so editing one would be a wrong-location guess. "
                    + "Include a neighbouring line in old_text to make the target unique. "
            }
            let plural = lines.count > 1 ? "s" : ""
            return "old_text not found in \(path). Lines match ignoring indentation near "
                + "line\(plural) \(lines.prefix(3).map(String.init).joined(separator: ", "))"
                + " — \(detailAndAdvice)The first region's exact text is:\n\(fileText)"
        }

        private static func interiorWhitespaceMessage(
            path: String, lines: [Int], fileText: String, cause: InteriorRefusalCause
        ) -> String {
            let advice: String
            switch cause {
            case .ambiguous(replaceAllRequested: false):
                advice = "Include a neighbouring line in old_text to make the target unique."
            case .ambiguous(replaceAllRequested: true):
                advice = "The occurrences differ in their spacing, so replace_all cannot "
                    + "treat them as one — edit each occurrence separately, anchored with "
                    + "a neighbouring line."
            }
            let plural = lines.count > 1 ? "s" : ""
            return "old_text nearly matches \(path) at line\(plural) "
                + "\(lines.prefix(3).map(String.init).joined(separator: ", "))"
                + " — only the spacing inside the line differs (runs of spaces between words). "
                + "The file's exact text there is:\n\(fileText)\n\(advice)"
        }
    }

    /// Last-resort anchor matching for old_text that differs from the file only in
    /// whitespace (including the CR of CRLF line endings) — in either direction:
    /// whitespace dirt in the file is invisible in read output, and whitespace the
    /// model hallucinated into its own anchor is equally invisible to it. Whole-line
    /// windows only, in tiers: trailing whitespace (spliced away), then leading
    /// whitespace, then interior runs (both repaired per line — see
    /// `reindentToFileConvention`). A trailing newline on the anchor is a line terminator (see
    /// `splitAnchorLines`) and the same semantics are mirrored onto `newText` —
    /// notably, an empty `newText` then deletes the matched lines rather than
    /// leaving a blank line. Replacement lines adopt `\r` endings when the
    /// matched window is CRLF, so the file's line-ending convention survives.
    private typealias LineCandidate = (lines: [String], hadTerminator: Bool, newText: String)

    private static func makeLineCandidates(from candidates: [EditCandidate]) -> [LineCandidate] {
        candidates
            .map { candidate in
                let split = splitAnchorLines(candidate.old)
                return (lines: split.lines, hadTerminator: split.hadTerminator, newText: candidate.new)
            }
            .filter { candidate in
                candidate.lines.contains { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            }
    }

    private static func tryTrailingWhitespaceTier(
        contentLines: [String],
        scanBound: Int,
        lineCandidates: [LineCandidate],
        replaceAll: Bool
    ) -> TolerantEditOutcome? {
        var ambiguousCount: Int?
        for (index, candidate) in lineCandidates.enumerated() {
            let matches = windowMatches(
                contentLines: contentLines, oldLines: candidate.lines, scanBound: scanBound, trim: trimTrailing)
            guard !matches.isEmpty else { continue }
            if !replaceAll && matches.count > 1 {
                if index == 0 { return .ambiguous(count: matches.count) }
                if ambiguousCount == nil { ambiguousCount = matches.count }
                continue
            }
            let newLines = replacementLines(newText: candidate.newText, hadTerminator: candidate.hadTerminator)
            let windows = replaceAll ? matches : [matches[0]]
            return .replaced(
                newContent: spliceWindows(
                    contentLines: contentLines, windows: windows,
                    oldLineCount: candidate.lines.count, newLines: newLines),
                count: windows.count,
                kind: .trailingWhitespace
            )
        }
        return ambiguousCount.map(TolerantEditOutcome.ambiguous)
    }

    private static func windowSnippet(
        contentLines: [String], start: Int, lineCount: Int
    ) -> String {
        contentLines[start..<(start + lineCount)]
            .map { $0.hasSuffix("\r") ? String($0.dropLast()) : $0 }
            .joined(separator: "\n")
    }

    private static func tryReindentedTier(
        contentLines: [String],
        scanBound: Int,
        lineCandidates: [LineCandidate],
        tier: ReindentTier,
        replaceAll: Bool
    ) -> TolerantEditOutcome? {
        let trim: (String) -> String
        if tier == .leading {
            trim = Self.trimBoth
        } else {
            trim = Self.collapseInterior
        }
        for candidate in lineCandidates {
            let matches = windowMatches(
                contentLines: contentLines, oldLines: candidate.lines, scanBound: scanBound, trim: trim)
            guard !matches.isEmpty else { continue }
            guard matches.count == 1, let start = matches.first else {
                let snippet = windowSnippet(
                    contentLines: contentLines, start: matches[0], lineCount: candidate.lines.count)
                let lines = matches.prefix(3).map { $0 + 1 }
                return .notFound(tier == .leading
                    ? .indentationMismatch(lines: lines, fileText: snippet, replaceAllRequested: replaceAll)
                    : .interiorWhitespaceMismatch(
                        lines: lines, fileText: snippet, cause: .ambiguous(replaceAllRequested: replaceAll)))
            }
            let fileWindow = Array(contentLines[start..<(start + candidate.lines.count)])
            let newLines = replacementLines(newText: candidate.newText, hadTerminator: candidate.hadTerminator)
            let reindented = reindentToFileConvention(
                newLines: newLines, anchorLines: candidate.lines, fileLines: fileWindow, tier: tier)
            let kind: TolerantMatchKind = tier == .leading
                ? .indentation(leadingRewritten: reindented.leadingRewritten, passedThroughLines: reindented.passedThroughCount)
                : .interiorWhitespace(alsoReindented: reindented.leadingRewritten, passedThroughLines: reindented.passedThroughCount)
            return .replaced(
                newContent: spliceWindows(
                    contentLines: contentLines, windows: [start],
                    oldLineCount: candidate.lines.count, newLines: reindented.lines),
                count: 1,
                kind: kind
            )
        }
        return nil
    }

    private static func diagnoseNotFound(
        contentLines: [String], scanBound: Int, lineCandidates: [LineCandidate]
    ) -> NotFoundDiagnosis {
        if lineCandidates.allSatisfy({ $0.lines.count > scanBound }) {
            return .anchorLongerThanFile(anchorLines: lineCandidates[0].lines.count, fileLines: scanBound)
        }
        for candidate in lineCandidates {
            guard let partial = bestPartialMatch(
                contentLines: contentLines, oldLines: candidate.lines, scanBound: scanBound),
                  partial.matched < candidate.lines.count
            else { continue }
            let fileIndex = partial.start + partial.matched
            return .diverges(
                anchorLine: partial.matched,
                fileLine: fileIndex,
                modelText: trimBoth(candidate.lines[partial.matched]),
                fileText: fileIndex < scanBound ? trimBoth(contentLines[fileIndex]) : nil
            )
        }
        return .absent
    }

    static func whitespaceTolerantEdit(
        content: String, candidates: [EditCandidate], replaceAll: Bool
    ) -> TolerantEditOutcome {
        let contentLines = content.components(separatedBy: "\n")
        let scanBound = contentLines.last == "" ? contentLines.count - 1 : contentLines.count
        let lineCandidates = makeLineCandidates(from: candidates)
        guard !lineCandidates.isEmpty else { return .notFound(.whitespaceOnlyAnchor) }
        if let trailing = tryTrailingWhitespaceTier(
            contentLines: contentLines, scanBound: scanBound,
            lineCandidates: lineCandidates, replaceAll: replaceAll) {
            return trailing
        }
        if let leading = tryReindentedTier(
            contentLines: contentLines, scanBound: scanBound,
            lineCandidates: lineCandidates, tier: .leading, replaceAll: replaceAll) {
            return leading
        }
        if let interior = tryReindentedTier(
            contentLines: contentLines, scanBound: scanBound,
            lineCandidates: lineCandidates, tier: .interior, replaceAll: replaceAll) {
            return interior
        }
        return .notFound(diagnoseNotFound(
            contentLines: contentLines, scanBound: scanBound, lineCandidates: lineCandidates))
    }

    /// Splices `newLines` over each window, preserving the file's line-ending
    /// convention per window. Shared by tier 2 and tier 3 so CRLF handling cannot
    /// drift between the two paths.
    private static func spliceWindows(
        contentLines: [String], windows: [Int], oldLineCount: Int, newLines: [String]
    ) -> String {
        var lines = contentLines
        // Reversed so earlier indices stay valid as later windows are replaced.
        for start in windows.reversed() {
            let windowRange = start..<(start + oldLineCount)
            // Preserve the file's line-ending convention: a CRLF window keeps
            // CRLF after the edit (the model can't see line endings, so it
            // can't be asked to carry the \r itself).
            let windowIsCRLF = contentLines[windowRange].allSatisfy { $0.hasSuffix("\r") }
            let splice = windowIsCRLF ? newLines.map { $0 + "\r" } : newLines
            lines.replaceSubrange(windowRange, with: splice)
        }
        return lines.joined(separator: "\n")
    }

    /// Turns `new_text` into replacement lines, mirroring the anchor's terminator
    /// semantics: empty `new_text` under a terminator deletes the matched lines
    /// outright, and a trailing newline doesn't insert a blank line.
    ///
    /// Line endings are the TOOL's business (see `spliceWindows`), so whatever
    /// convention the model happened to emit is normalised away here. Without this,
    /// `read_file` — which returns a CRLF file's bytes verbatim — hands the model
    /// `\r\n`, it echoes `\r\n` back, and the CRLF reattach appends a SECOND `\r`,
    /// writing `\r\r\n`. That is not a valid line ending, and it shipped under
    /// `ok:true` with no disclosure.
    private static func replacementLines(newText: String, hadTerminator: Bool) -> [String] {
        let raw: [String]
        if hadTerminator {
            raw = newText.isEmpty ? [] : splitAnchorLines(newText).lines
        } else {
            raw = newText.components(separatedBy: "\n")
        }
        return raw.map { $0.hasSuffix("\r") ? String($0.dropLast()) : $0 }
    }

    private static func leadingWhitespace(_ line: String) -> String {
        String(line.prefix { $0 == " " || $0 == "\t" })
    }

    /// Which tier is asking, i.e. which equivalence located the window — it decides
    /// both the pairing key and what a PAIRED line is allowed to take from the file.
    ///
    /// `leading` (tier 3, window under `trimBoth`): a paired line's content is
    /// byte-identical to its file line's, so it takes the file line's LEADING
    /// whitespace and keeps the model's remainder — trailing stays the model's, the
    /// same splice rule tier 2 applies.
    ///
    /// `interior` (tier 3.5, window under `collapseInterior`): interior runs may
    /// differ too, so a paired line takes the file line's BYTES entire — the file's
    /// alignment padding is the very thing that tier exists to preserve.
    nonisolated enum ReindentTier {
        case leading
        case interior
    }

    /// Rewrites `new_text`'s whitespace into the file's convention, PER LINE.
    ///
    /// Replacement lines PAIR with the matched window's lines — positionally when
    /// the counts match (a pure rewrite; greedy matching there could let a line the
    /// model MOVED steal a later window line's bytes), greedy in-order otherwise:
    /// each replacement line claims the next unclaimed window line it equals under
    /// the tier's key. One rule covers append-after, insert-before, MID-insertion,
    /// delete-lines and grow-in-place edits alike. The pairing is order-preserving,
    /// so a replacement that REORDERS window lines keeps the model's bytes for
    /// whatever falls out of order — reordering is not "merely reproduced".
    ///
    /// A PAIRED line takes its own file line's whitespace (see `ReindentTier`).
    /// This is what dissolved the per-depth map's conflict refusal: a window whose
    /// own indentation is irregular ("    " maps to "     " on one line and "    "
    /// on the next — CubeCraft task 7, where the run's OWN earlier append wrote the
    /// irregularity) is only ambiguous in the per-depth abstraction, never per line.
    ///
    /// The UNPAIRED remainder is new content the file has no convention for. It
    /// consults the depth map (anchorIndent → fileIndent over the window, blanks
    /// skipped, CONFLICTED keys dropped as unusable) ALL-OR-NOTHING: either every
    /// non-blank unpaired depth is a usable key and the whole set is relabelled into
    /// the file's convention, or none of it is touched. That is a correctness
    /// requirement, not a simplification — the map is a per-depth RELABELLING, not
    /// order preserving. Measured, with a 2-space model against a 4-space file
    /// (map {2→4, 4→8}) and an inserted block at 4/6/4: a per-line map policy
    /// writes the opener at 8, its child at 6 — the child lands SHALLOWER than the
    /// block enclosing it, under `ok:true`. In Swift that is mangled but compiles;
    /// in Python it is an IndentationError, and `edit_file` has no extension gating.
    ///
    /// Injectivity of the map is deliberately NOT required. Two anchor depths
    /// collapsing onto one file depth is the commonest real repair: a model that
    /// opened a block with four spaces and closed it with five is describing one
    /// file depth twice.
    ///
    /// Zero-indent lines are exempt from the map only when `""` is not a key: if
    /// the anchor began at top level and the file's window is nested, top level
    /// means something here and the line is translated like any other.
    ///
    /// Total for a located window — the refusals this function used to return
    /// (conflicted key, unknown in-window depth) were measured on CubeCraft task 7
    /// run 0 to cost 10 of 24 `edit_file` calls, every one of which the model later
    /// achieved anyway by re-anchoring; the per-line result is the same edit
    /// without the burned round-trips.
    private static func buildIndentationMap(
        anchorLines: [String], fileLines: [String]
    ) -> [String: String] {
        var map: [String: String] = [:]
        var conflicted: Set<String> = []
        for (anchor, file) in zip(anchorLines, fileLines) where !trimBoth(anchor).isEmpty {
            let mapKey = leadingWhitespace(anchor)
            let value = leadingWhitespace(file)
            if let existing = map[mapKey], existing != value { conflicted.insert(mapKey) }
            map[mapKey] = value
        }
        for mapKey in conflicted { map.removeValue(forKey: mapKey) }
        return map
    }

    private static func pairReplacementLines(
        newLines: [String], fileLines: [String], key: (String) -> String
    ) -> [Int: String] {
        let newKeys = newLines.map(key)
        let fileKeys = fileLines.map(key)
        var paired: [Int: String] = [:]
        if newLines.count == fileLines.count {
            for index in newLines.indices where newKeys[index] == fileKeys[index] {
                paired[index] = fileLines[index]
            }
            return paired
        }
        var cursor = 0
        for index in newLines.indices {
            guard let probe = fileKeys[cursor...].firstIndex(of: newKeys[index]) else { continue }
            paired[index] = fileLines[probe]
            cursor = probe + 1
        }
        return paired
    }

    private static func emitReindentedLines(
        newLines: [String],
        pairedFileLine: [Int: String],
        map: [String: String],
        tier: ReindentTier
    ) -> (lines: [String], passedThrough: Int) {
        let unpairedTranslatable = newLines.indices.allSatisfy { index in
            if pairedFileLine[index] != nil { return true }
            let line = newLines[index]
            if trimBoth(line).isEmpty { return true }
            let prefix = leadingWhitespace(line)
            return prefix.isEmpty || map[prefix] != nil
        }
        var out: [String] = []
        out.reserveCapacity(newLines.count)
        var passedThrough = 0
        for (index, line) in newLines.enumerated() {
            if let fileLine = pairedFileLine[index] {
                out.append(reindentedPairedLine(newLine: line, fileLine: fileLine, tier: tier))
                continue
            }
            if trimBoth(line).isEmpty {
                out.append(line)
                continue
            }
            let prefix = leadingWhitespace(line)
            if unpairedTranslatable, let mapped = map[prefix] {
                out.append(mapped + line.dropFirst(prefix.count))
            } else {
                out.append(line)
                if !prefix.isEmpty { passedThrough += 1 }
            }
        }
        return (out, passedThrough)
    }

    private static func reindentedPairedLine(
        newLine: String, fileLine: String, tier: ReindentTier
    ) -> String {
        if tier == .interior {
            return stripTrailingCR(fileLine)
        }
        return leadingWhitespace(fileLine) + newLine.dropFirst(leadingWhitespace(newLine).count)
    }

    static func reindentToFileConvention(
        newLines: [String], anchorLines: [String], fileLines: [String], tier: ReindentTier
    ) -> Reindented {
        let key: (String) -> String
        if tier == .leading {
            key = Self.trimBoth
        } else {
            key = Self.collapseInterior
        }
        let map = buildIndentationMap(anchorLines: anchorLines, fileLines: fileLines)
        let pairedFileLine = pairReplacementLines(newLines: newLines, fileLines: fileLines, key: key)
        let emitted = emitReindentedLines(
            newLines: newLines, pairedFileLine: pairedFileLine, map: map, tier: tier)
        return Reindented(
            lines: emitted.lines,
            passedThroughCount: emitted.passedThrough,
            leadingRewritten: zip(emitted.lines, newLines).contains { emittedLine, raw in
                !trimBoth(raw).isEmpty && leadingWhitespace(emittedLine) != leadingWhitespace(raw)
            })
    }

    /// The outcome of translating a replacement's whitespace into the file's.
    nonisolated struct Reindented {
        let lines: [String]
        /// How many non-blank lines were emitted with the model's OWN indentation
        /// because they pair with no window line and carry a depth the anchor never
        /// showed. Disclosed — a model whose indentation was partly rewritten and
        /// partly kept cannot build its next anchor from memory unless it is told
        /// which.
        let passedThroughCount: Int
        /// Whether any emitted line's LEADING whitespace differs from the raw
        /// replacement's. Gates the `matched_ignoring_indentation` disclosure — an
        /// emission that changed no leading whitespace must not claim a re-indent
        /// that never happened.
        let leadingRewritten: Bool
    }

    /// The occurrence of the anchor's first line from which the most consecutive
    /// lines agree (ignoring leading and trailing whitespace), or nil when that line
    /// appears nowhere. Ties resolve to the earliest occurrence.
    ///
    /// Only used to DIAGNOSE — a partial match is never edited.
    static func bestPartialMatch(
        contentLines: [String], oldLines: [String], scanBound: Int
    ) -> (start: Int, matched: Int)? {
        guard let first = oldLines.first, scanBound > 0 else { return nil }
        let target = trimBoth(first)
        guard !target.isEmpty else { return nil }

        var best: (start: Int, matched: Int)?
        for i in 0..<scanBound where trimBoth(contentLines[i]) == target {
            var k = 0
            while k < oldLines.count, i + k < scanBound,
                  trimBoth(contentLines[i + k]) == trimBoth(oldLines[k]) {
                k += 1
            }
            if best == nil || k > best!.matched { best = (i, k) }
        }
        return best
    }

    /// Splits anchor/replacement text on "\n". A trailing newline is a line
    /// TERMINATOR (the model copied whole lines), not a request to match or
    /// insert a blank line — drop it and report so the replacement can mirror it.
    private static func splitAnchorLines(_ text: String) -> (lines: [String], hadTerminator: Bool) {
        var lines = text.components(separatedBy: "\n")
        guard lines.count > 1, lines.last == "" else { return (lines, false) }
        lines.removeLast()
        return (lines, true)
    }

    /// Start indices of greedy, leftmost non-overlapping line windows in `contentLines`
    /// whose lines all equal `oldLines` after per-line `trim` (after a match at `i`,
    /// scanning resumes at `i + n` — replace_all results depend on this selection).
    private static func windowMatches(
        contentLines: [String], oldLines: [String], scanBound: Int, trim: (String) -> String
    ) -> [Int] {
        let n = oldLines.count
        guard n > 0, scanBound >= n else { return [] }
        let trimmedOld = oldLines.map(trim)
        let trimmedContent = contentLines.map(trim)
        var matches: [Int] = []
        var i = 0
        while i + n <= scanBound {
            var isMatch = true
            for j in 0..<n where trimmedOld[j] != trimmedContent[i + j] {
                isMatch = false
                break
            }
            if isMatch {
                matches.append(i)
                i += n
            } else {
                i += 1
            }
        }
        return matches
    }

    /// The tier-3.5 line comparison: `trimBoth`, then every interior run of
    /// spaces/tabs collapsed to a single space. Strictly weaker than trimBoth
    /// equality, so the collapsed window set is a superset of tier 3's and a repair
    /// tier 3 would have made can never be lost to this tier. Tabs collapse into
    /// the same single space — interior tab-vs-space drift is the same class.
    private static func collapseInterior(_ line: String) -> String {
        let trimmed = trimBoth(line)
        var out = String()
        out.reserveCapacity(trimmed.count)
        var previousWasRun = false
        for character in trimmed {
            if character == " " || character == "\t" {
                if !previousWasRun { out.append(" ") }
                previousWasRun = true
            } else {
                out.append(character)
                previousWasRun = false
            }
        }
        return out
    }

    private static func stripTrailingCR(_ line: String) -> String {
        line.hasSuffix("\r") ? String(line.dropLast()) : line
    }

    /// Includes CR so CRLF files compare cleanly after splitting on "\n".
    private static let trailingWhitespace = CharacterSet.whitespaces.union(CharacterSet(charactersIn: "\r"))

    private static func trimTrailing(_ line: String) -> String {
        var sub = line[...]
        while let last = sub.last, last.unicodeScalars.allSatisfy(trailingWhitespace.contains) {
            sub.removeLast()
        }
        return String(sub)
    }

    private static func trimBoth(_ line: String) -> String {
        line.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - delete_file

nonisolated struct DeleteFileTool: SandboxFileToolHandler {
    static let name = TN.deleteFile
    static let schema = ToolSchema(
        name: TN.deleteFile,
        description: "Delete a file.",
        parameters: JS.object(
            properties: [
                "path": JS.string("Relative path to file"),
                "must_exist": JS.boolean("Fail if file does not exist"),
            ],
            required: ["path"]
        )
    )
    static let category: ToolCategory = .fileWrite
    static let undeclaredArguments = ToolArgumentVocabulary.filePath
    static let blockedInDefaultStorage = true

    let resolver: SandboxPathResolver
    // `nonisolated(unsafe)`: see `ToolHandlerDependencies.fileManager`.
    nonisolated(unsafe) let fileManager: FileManager

    func handleSafely(args: [String: Any]) async throws -> ToolExecutionResult {
        let path = try requiredString(args, "path")
        let mustExist = optionalBool(args, "must_exist", default: true)

        let fileURL = try resolver.resolveFileURL(relativePath: path)

        // Use non-symlink-following `attributesOfItem(atPath:)` (backed by `lstat`) so a
        // dangling symlink is recognised as an existing non-directory entry and removed by
        // `VerifiedFile.removeFile`, rather than falsely reported as missing.
        let itemAttributes = try? fileManager.attributesOfItem(atPath: fileURL.path)
        let exists = itemAttributes != nil
        let isDirectory = (itemAttributes?[.type] as? FileAttributeType) == .typeDirectory

        struct DeleteData: Codable {
            var path: String
            var deleted: Bool
        }

        if !exists {
            if mustExist {
                return makeErrorResult(
                    toolName: Self.name, args: args,
                    code: .fileNotFound,
                    message: "File not found: \(path) — nothing to delete; check the path.",
                    next: NextHint.listingParent(of: path)
                )
            } else {
                return makeSuccessResult(
                    toolName: Self.name, args: args,
                    data: DeleteData(path: path, deleted: false)
                )
            }
        }

        if isDirectory {
            return makeErrorResult(
                toolName: Self.name, args: args,
                code: .notAFile,
                message: "Path is a directory: \(path) — delete_file removes files only; name a file inside it.",
                next: NextHint.listing(path)
            )
        }

        try VerifiedFile.removeFile(fileURL, resolver: resolver)

        return makeSuccessResult(
            toolName: Self.name, args: args,
            data: DeleteData(path: path, deleted: true)
        )
    }
}
