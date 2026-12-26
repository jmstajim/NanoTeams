import Foundation

private typealias TN = ToolNames
private typealias JS = JSONSchema

// MARK: - git_status

nonisolated struct GitStatusTool: GitToolHandler {
    static let name = TN.gitStatus
    static let schema = ToolSchema(
        name: TN.gitStatus,
        description: "Get git status.",
        parameters: JS.object(properties: [:])
    )
    static let category: ToolCategory = .gitRead

    let workFolderRoot: URL
    let resolver: SandboxPathResolver

    func handleProtected(args: [String: Any]) async throws -> ToolExecutionResult {
        // Scoped like every other git read: the repository may enclose the work folder, and
        // a hidden location inside it is no more this tool's to name than to read (#376).
        let result = try ProcessRunner.runRoleGit(
            ["status", "--porcelain=v1", "-b", "--"] + resolver.gitPathspecs(forPaths: nil),
            in: workFolderRoot)

        guard result.success else {
            return statusFailureResult(stderr: result.stderr, args: args)
        }
        let parsed = Self.parsePorcelainStatus(result.stdout)
        struct StatusData: Codable {
            var branch: String
            var files: [GitPathStatus]
            var clean: Bool
        }
        return makeSuccessResult(
            toolName: Self.name, args: args,
            data: StatusData(branch: parsed.branch, files: parsed.files, clean: parsed.files.isEmpty)
        )
    }

    private func statusFailureResult(stderr: String, args: [String: Any]) -> ToolExecutionResult {
        if GitErrorClassifier.isNotARepository(stderr: stderr) {
            return GitErrorClassifier.notARepositoryError(toolName: Self.name, args: args)
        }
        let reason = stderr
            .split(separator: "\n", omittingEmptySubsequences: true)
            .first.map { String($0).replacingOccurrences(of: workFolderRoot.path, with: ".") }
            ?? "no output"
        return makeErrorResult(
            toolName: Self.name, args: args,
            code: .commandFailed,
            message: "git status failed: \(reason). Repair what it names (for example a broken .git/config or a stale index.lock), or continue without git_* tools."
        )
    }

    private static func parsePorcelainStatus(_ stdout: String) -> (branch: String, files: [GitPathStatus]) {
        var branch = "HEAD"
        var files: [GitPathStatus] = []
        for line in stdout.split(separator: "\n", omittingEmptySubsequences: false) {
            let lineText = String(line)
            if lineText.hasPrefix("##") {
                branch = parseStatusBranch(lineText)
            } else if lineText.count >= 3 {
                if let entry = parseStatusPathEntry(lineText) { files.append(entry) }
            }
        }
        return (branch, files)
    }

    private static func parseStatusBranch(_ lineText: String) -> String {
        var branchPart = lineText.dropFirst(3)
        let unbornPrefix = "No commits yet on "
        if branchPart.hasPrefix(unbornPrefix) {
            branchPart = branchPart.dropFirst(unbornPrefix.count)
        }
        if let dotRange = branchPart.range(of: "...") {
            return String(branchPart[..<dotRange.lowerBound])
        }
        return String(branchPart).trimmingCharacters(in: .whitespaces)
    }

    private static func parseStatusPathEntry(_ lineText: String) -> GitPathStatus? {
        let indexStatus = String(lineText.prefix(1))
        let worktreeStatus = String(lineText.dropFirst(1).prefix(1))
        let path = String(lineText.dropFirst(3))
        guard !path.isEmpty else { return nil }
        var status = ""
        if indexStatus != " " && indexStatus != "?" { status += indexStatus }
        if worktreeStatus != " " { status += worktreeStatus }
        if indexStatus == "?" { status = "?" }
        if let arrow = path.range(of: " -> ") {
            return GitPathStatus(
                path: String(path[arrow.upperBound...]),
                status: status,
                old_path: String(path[..<arrow.lowerBound]))
        }
        return GitPathStatus(path: path, status: status)
    }
}

// MARK: - git_branch_list

nonisolated struct GitBranchListTool: GitToolHandler {
    static let name = TN.gitBranchList
    static let schema = ToolSchema(
        name: TN.gitBranchList,
        description: "List git branches.",
        parameters: JS.object(
            properties: [
                "all": JS.boolean("List all branches including remote")
            ]
        )
    )
    static let category: ToolCategory = .gitRead

    let workFolderRoot: URL
    let resolver: SandboxPathResolver

    func handleProtected(args: [String: Any]) async throws -> ToolExecutionResult {
        let all = optionalBool(args, "all", default: false)

        var gitArgs = ["branch", "-v"]
        if all {
            gitArgs.append("-a")
        }

        let result = try ProcessRunner.runRoleGit(gitArgs, in: workFolderRoot)

        guard result.success else {
            return GitErrorClassifier.failureResult(
                stderr: result.stderr, toolName: Self.name, args: args
            )
        }

        let parsed = Self.parseBranchList(result.stdout)
        struct BranchListData: Codable {
            var branches: [BranchInfo]
            var current: String
            var detached: Bool?
        }
        return makeSuccessResult(
            toolName: Self.name, args: args,
            data: BranchListData(
                branches: parsed.branches, current: parsed.current, detached: parsed.detached ? true : nil)
        )
    }

    private static func parseBranchList(
        _ stdout: String
    ) -> (branches: [BranchInfo], current: String, detached: Bool) {
        var branches: [BranchInfo] = []
        var currentBranch = ""
        var detached = false
        for line in stdout.split(separator: "\n") {
            guard let parsed = parseBranchLine(String(line)) else { continue }
            branches.append(parsed.info)
            if parsed.isDetachedCurrent {
                detached = true
                currentBranch = ""
            } else if parsed.info.current {
                currentBranch = parsed.info.name
            }
        }
        return (branches, currentBranch, detached)
    }

    private static func parseBranchLine(_ lineText: String) -> (info: BranchInfo, isDetachedCurrent: Bool)? {
        let isCurrent = lineText.hasPrefix("*")
        let branchLine = String(lineText.dropFirst(2)).trimmingCharacters(in: .whitespaces)
        if branchLine.hasPrefix("("), let close = branchLine.firstIndex(of: ")") {
            let descriptor = String(branchLine[branchLine.index(after: branchLine.startIndex)..<close])
            return (BranchInfo(name: descriptor, current: isCurrent, upstream: nil, is_remote: false), isCurrent)
        }
        guard let name = branchLine.split(separator: " ", maxSplits: 1).first else { return nil }
        let branchName = String(name)
        let isRemote = branchName.hasPrefix("remotes/")
        let displayName = isRemote ? String(branchName.dropFirst(8)) : branchName
        return (BranchInfo(name: displayName, current: isCurrent, upstream: nil, is_remote: isRemote), false)
    }
}

// MARK: - git_log

nonisolated struct GitLogTool: GitToolHandler {
    static let name = TN.gitLog
    static let schema = ToolSchema(
        name: TN.gitLog,
        description: "Show git log.",
        parameters: JS.object(
            properties: [
                "max": JS.integer("Cap on commits returned (20 when omitted).", minimum: 1),
                "oneline": JS.boolean("Oneline format"),
                "paths": JS.array(items: JS.string()),
            ]
        )
    )
    static let category: ToolCategory = .gitRead
    /// The singular `path` every file tool takes; `limit` for the count, which is what a
    /// test of this tool sent for a year while the default 20 hid that it was dropped.
    static let undeclaredArguments: [String: UndeclaredArgument] = [
        "path": .alias(of: "paths"),
        "limit": .alias(of: "max"),
    ]

    let workFolderRoot: URL
    let resolver: SandboxPathResolver

    func handleProtected(args: [String: Any]) async throws -> ToolExecutionResult {
        let maxCount = optionalInt(args, "max") ?? 20
        guard maxCount >= 1 else {
            throw ToolArgumentError.invalidValue(
                key: "max",
                detail: "must be >= 1; received \(maxCount). Send a positive integer or omit max.")
        }
        let oneline = optionalBool(args, "oneline", default: true)
        // Judged, not guessed, and always scoped: `git log` with no pathspec reports the
        // whole REPOSITORY, which encloses the work folder whenever the person opened a
        // subdirectory of one (#376).
        let paths = try resolver.gitPathspecs(forPaths: optionalStringArray(args, "paths"))

        var gitArgs = ["log", "-\(maxCount)"]

        if oneline {
            gitArgs.append("--oneline")
        } else {
            // %x1f (ASCII Unit Separator) cannot appear in a commit subject; `|` can, and
            // `feat: a | b` scrambled three fields — the message truncated at the pipe,
            // the author became a message fragment, the date swallowed the author.
            gitArgs.append("--format=%H%x1f%s%x1f%an%x1f%ai")
        }

        gitArgs.append("--")
        gitArgs.append(contentsOf: paths)

        let result = try ProcessRunner.runRoleGit(gitArgs, in: workFolderRoot)

        guard result.success else {
            return GitErrorClassifier.failureResult(
                stderr: result.stderr, toolName: Self.name, args: args
            )
        }

        let commits = Self.parseLogCommits(stdout: result.stdout, oneline: oneline)
        struct LogData: Codable {
            var commits: [Commit]
        }
        return makeSuccessResult(
            toolName: Self.name, args: args,
            data: LogData(commits: commits)
        )
    }

    private static func parseLogCommits(stdout: String, oneline: Bool) -> [Commit] {
        stdout.split(separator: "\n").compactMap { rawLine in
            let lineText = String(rawLine)
            return oneline ? parseOnelineCommit(lineText) : parseFormattedCommit(lineText)
        }
    }

    private static func parseOnelineCommit(_ lineText: String) -> Commit? {
        let parts = lineText.split(separator: " ", maxSplits: 1)
        guard !parts.isEmpty else { return nil }
        let message = parts.count > 1 ? String(parts[1]) : ""
        return Commit(hash: String(parts[0]), message: message, author: nil, date: nil)
    }

    private static func parseFormattedCommit(_ lineText: String) -> Commit? {
        let parts = lineText.split(separator: "\u{1F}", maxSplits: 3)
        guard parts.count >= 2 else { return nil }
        return Commit(
            hash: String(parts[0]),
            message: String(parts[1]),
            author: parts.count > 2 ? String(parts[2]) : nil,
            date: parts.count > 3 ? String(parts[3]) : nil)
    }
}

// MARK: - git_diff

nonisolated struct GitDiffTool: GitToolHandler {
    static let name = TN.gitDiff
    static let schema = ToolSchema(
        name: TN.gitDiff,
        description: "Show git diff. Result includes `diff`, `files_changed`, and `untracked_files`. Untracked files are not part of `diff` — their content is not returned here.",
        parameters: JS.object(
            properties: [
                "cached": JS.boolean("Show staged changes"),
                "paths": JS.array(items: JS.string()),
                "max_lines": JS.integer("Cap on diff lines (400 when omitted).", minimum: 0),
            ]
        )
    )
    static let category: ToolCategory = .gitRead
    /// The singular `path` every file tool takes — without it the diff widened to the repo.
    static let undeclaredArguments = ToolArgumentVocabulary.aliases(["path"], of: "paths")

    let workFolderRoot: URL
    let resolver: SandboxPathResolver

    func handleProtected(args: [String: Any]) async throws -> ToolExecutionResult {
        let cached = optionalBool(args, "cached", default: false)
        // Scoped to the work folder and away from every hidden location: a `git diff` with
        // no pathspec printed the enclosing repository's changes, and a tracked token file
        // its whole content (#376).
        let paths = try resolver.gitPathspecs(forPaths: optionalStringArray(args, "paths"))
        let maxLines = optionalInt(args, "max_lines") ?? 400
        guard maxLines >= 0 else {
            throw ToolArgumentError.invalidValue(
                key: "max_lines",
                detail: "must be >= 0; received \(maxLines). Send a non-negative integer or omit max_lines.")
        }

        var gitArgs = ["diff"]
        if cached {
            gitArgs.append("--cached")
        }

        gitArgs.append("--")
        gitArgs.append(contentsOf: paths)

        // The two reads are independent processes over the same repository, so they run
        // concurrently. `git diff` is the slow one on a large working tree; the untracked
        // probe used to wait behind it for no reason.
        //
        // Both are awaited before the branch below rather than only on the success path: an
        // `async let` left unawaited is implicitly awaited at scope exit ANYWAY —
        // `ProcessRunner.runGit` blocks and cancellation cannot interrupt it — so an early
        // `return` would suspend at the closing brace instead, which reads as if it returned
        // promptly and does not.
        let root = workFolderRoot
        // `gitArgs` is a `var` built above; capturing it directly in the `async let` is a
        // warning under `-swift-version 5` (what the mirror CI builds with) and an ERROR in
        // the Swift 6 language mode. Same immutable-copy shape as `root` on the line above.
        let diffArgs = gitArgs
        async let diffTask = Self.git(diffArgs, in: root)
        async let untrackedTask = Self.untrackedFiles(paths: paths, cached: cached, in: root)
        let result = try await diffTask
        let probe = await untrackedTask

        guard result.success else {
            if GitErrorClassifier.isNotARepository(stderr: result.stderr)
                || GitErrorClassifier.hasNoRepository(in: root) {
                return GitErrorClassifier.notARepositoryError(toolName: Self.name, args: args)
            }
            return makeErrorResult(
                toolName: Self.name, args: args,
                code: .commandFailed, message: result.stderr
            )
        }

        let lines = result.stdout.split(separator: "\n", omittingEmptySubsequences: false)
        let truncated = lines.count > maxLines
        let outputLines = truncated ? Array(lines.prefix(maxLines)) : lines
        let diff = outputLines.joined(separator: "\n")

        let filesChanged = lines.count { $0.hasPrefix("diff --git") }

        let untracked = probe.files
        let warnings = probe.warnings

        struct DiffData: Codable {
            var diff: String
            var files_changed: Int
            var untracked_files: [String]
        }

        return makeSuccessResult(
            toolName: Self.name, args: args,
            data: DiffData(diff: diff, files_changed: filesChanged, untracked_files: untracked),
            meta: ToolResultMeta(truncated: truncated, warnings: warnings)
        )
    }

    /// `ProcessRunner.runGit` behind an `async` face, so two independent reads can be started
    /// with `async let`.
    ///
    /// `@concurrent` rather than plain `nonisolated`: under `SWIFT_APPROACHABLE_CONCURRENCY` a
    /// `nonisolated async` function runs on the CALLER's executor (SE-0461), which would put
    /// both `async let`s on the same one and serialise the very thing this exists to overlap.
    @concurrent
    private static func git(_ arguments: [String], in root: URL) async throws
        -> ProcessRunner.Result
    {
        try ProcessRunner.runRoleGit(arguments, in: root)
    }

    /// `git diff` reports tracked changes only; list untracked working-tree files so reviewers
    /// don't miss brand-new files the engineer hasn't `git add`-ed yet.
    ///
    /// Skipped when `cached` (staging-only view) — staged content is always tracked. Scoped by
    /// `paths` when provided so the field still reflects the caller's query.
    @concurrent
    private static func untrackedFiles(
        paths: [String], cached: Bool, in root: URL
    ) async -> (files: [String], warnings: [String]) {
        guard !cached else { return ([], []) }
        var probeArgs = ["ls-files", "--others", "--exclude-standard"]
        probeArgs.append("--")
        probeArgs.append(contentsOf: paths)
        do {
            let others = try ProcessRunner.runRoleGit(probeArgs, in: root)
            guard others.success else {
                let detail = others.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                return ([], ["untracked_files probe failed: "
                        + "\(detail.isEmpty ? "non-zero exit" : detail)"])
            }
            return (
                others.stdout.split(separator: "\n", omittingEmptySubsequences: true)
                    .map(String.init),
                [])
        } catch {
            // This warning rides `meta.warnings` into the model's context, so it obeys the
            // same rule as an error message: no localized system text, no absolute paths.
            return ([], ["untracked_files probe failed: \(ToolErrorHandler.classify(error).message)"])
        }
    }
}
