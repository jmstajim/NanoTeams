import Foundation

private typealias TN = ToolNames
private typealias JS = JSONSchema

// MARK: - git_status

nonisolated struct GitStatusTool: ToolHandler {
    static let name = TN.gitStatus
    static let schema = ToolSchema(
        name: TN.gitStatus,
        description: "Get git status.",
        parameters: JS.object(properties: [:])
    )
    static let category: ToolCategory = .gitRead
    static let blockedInDefaultStorage = true

    let workFolderRoot: URL
    let resolver: SandboxPathResolver

    static func makeInstance(dependencies: ToolHandlerDependencies) -> Self {
        Self(workFolderRoot: dependencies.workFolderRoot, resolver: dependencies.resolver)
    }

    func handle(context _: ToolExecutionContext, args: [String: Any]) async -> ToolExecutionResult {
        await ToolErrorHandler.execute(toolName: Self.name, args: args) {
            // A work folder that IS a credential store (`~/.ssh`, `~/.claude` opened as a
            // project) is no more git's to touch than the file tools' — asked by every git tool,
            // not only by the five that take paths (#382).
            if resolver.hidesRoot { throw SandboxPathError.protectedWorkFolder }
            // Scoped like every other git read: the repository may enclose the work folder, and
            // a hidden location inside it is no more this tool's to name than to read (#376).
            let result = try ProcessRunner.runRoleGit(
                ["status", "--porcelain=v1", "-b", "--"] + resolver.gitPathspecs(forPaths: nil),
                in: workFolderRoot)

            guard result.success else {
                if GitErrorClassifier.isNotARepository(stderr: result.stderr) {
                    return GitErrorClassifier.notARepositoryError(toolName: Self.name, args: args)
                }
                // git's own first line is the fact the model can act on (a broken
                // `.git/config`, a stale `index.lock`); the absolute work-folder path it
                // may embed is not (playbook R1.8.2), and the sentence after it is the
                // repair (R1.8.1).
                let reason = result.stderr
                    .split(separator: "\n", omittingEmptySubsequences: true)
                    .first.map { String($0).replacingOccurrences(of: workFolderRoot.path, with: ".") }
                    ?? "no output"
                return makeErrorResult(
                    toolName: Self.name, args: args,
                    code: .commandFailed,
                    message: "git status failed: \(reason). Repair what it names (for example a broken .git/config or a stale index.lock), or continue without git_* tools."
                )
            }

            let lines = result.stdout.split(separator: "\n", omittingEmptySubsequences: false)
            var branch = "HEAD"
            var files: [GitPathStatus] = []

            for line in lines {
                let str = String(line)
                if str.hasPrefix("##") {
                    // Porcelain v1 announces an unborn HEAD as `## No commits yet on main`.
                    // Without stripping the prose the whole sentence became the branch name —
                    // and that is the state EVERY freshly `git init`-ed work folder is in.
                    var branchPart = str.dropFirst(3)
                    let unbornPrefix = "No commits yet on "
                    if branchPart.hasPrefix(unbornPrefix) {
                        branchPart = branchPart.dropFirst(unbornPrefix.count)
                    }
                    if let dotRange = branchPart.range(of: "...") {
                        branch = String(branchPart[..<dotRange.lowerBound])
                    } else {
                        branch = String(branchPart).trimmingCharacters(in: .whitespaces)
                    }
                } else if str.count >= 3 {
                    let indexStatus = String(str.prefix(1))
                    let worktreeStatus = String(str.dropFirst(1).prefix(1))
                    let path = String(str.dropFirst(3))

                    var status = ""
                    if indexStatus != " " && indexStatus != "?" {
                        status += indexStatus
                    }
                    if worktreeStatus != " " {
                        status += worktreeStatus
                    }
                    if indexStatus == "?" {
                        status = "?"
                    }

                    if !path.isEmpty {
                        // `R  old.txt -> new.txt` — split so `path` stays usable verbatim
                        // as a `read_file` / `git_add` argument, like every other tool's.
                        if let arrow = path.range(of: " -> ") {
                            files.append(GitPathStatus(
                                path: String(path[arrow.upperBound...]),
                                status: status,
                                old_path: String(path[..<arrow.lowerBound])
                            ))
                        } else {
                            files.append(GitPathStatus(path: path, status: status))
                        }
                    }
                }
            }

            struct StatusData: Codable {
                var branch: String
                var files: [GitPathStatus]
                var clean: Bool
            }

            return makeSuccessResult(
                toolName: Self.name, args: args,
                data: StatusData(branch: branch, files: files, clean: files.isEmpty)
            )
        }
    }
}

// MARK: - git_branch_list

nonisolated struct GitBranchListTool: ToolHandler {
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
    static let blockedInDefaultStorage = true

    let workFolderRoot: URL
    let resolver: SandboxPathResolver

    static func makeInstance(dependencies: ToolHandlerDependencies) -> Self {
        Self(workFolderRoot: dependencies.workFolderRoot, resolver: dependencies.resolver)
    }

    func handle(context _: ToolExecutionContext, args: [String: Any]) async -> ToolExecutionResult {
        await ToolErrorHandler.execute(toolName: Self.name, args: args) {
            // A work folder that IS a credential store (`~/.ssh`, `~/.claude` opened as a
            // project) is no more git's to touch than the file tools' — asked by every git tool,
            // not only by the five that take paths (#382).
            if resolver.hidesRoot { throw SandboxPathError.protectedWorkFolder }
            let all = optionalBool(args, "all", default: false)

            var gitArgs = ["branch", "-v"]
            if all {
                gitArgs.append("-a")
            }

            let result = try ProcessRunner.runRoleGit(gitArgs, in: workFolderRoot)

            guard result.success else {
                if GitErrorClassifier.isNotARepository(stderr: result.stderr) {
                    return GitErrorClassifier.notARepositoryError(toolName: Self.name, args: args)
                }
                return makeErrorResult(
                    toolName: Self.name, args: args,
                    code: .commandFailed, message: result.stderr
                )
            }

            var branches: [BranchInfo] = []
            var currentBranch = ""
            var detached = false

            for line in result.stdout.split(separator: "\n") {
                let str = String(line)
                let isCurrent = str.hasPrefix("*")
                var branchLine = isCurrent ? String(str.dropFirst(2)) : String(str.dropFirst(2))
                branchLine = branchLine.trimmingCharacters(in: .whitespaces)

                // `* (HEAD detached at 076e07c) 076e07c first` — splitting on the first
                // space yielded a "branch" literally named `(HEAD`, and reported it as
                // current, so the model was told to be on something no git_checkout accepts.
                if branchLine.hasPrefix("("), let close = branchLine.firstIndex(of: ")") {
                    let descriptor = String(branchLine[branchLine.index(after: branchLine.startIndex)..<close])
                    if isCurrent {
                        detached = true
                        currentBranch = ""   // there IS no current branch while detached
                    }
                    branches.append(BranchInfo(
                        name: descriptor, current: isCurrent, upstream: nil, is_remote: false))
                    continue
                }

                let parts = branchLine.split(separator: " ", maxSplits: 1)
                guard let name = parts.first else { continue }

                let branchName = String(name)
                let isRemote = branchName.hasPrefix("remotes/")

                let displayName = isRemote ? String(branchName.dropFirst(8)) : branchName

                if isCurrent {
                    currentBranch = displayName
                }

                branches.append(
                    BranchInfo(
                        name: displayName,
                        current: isCurrent,
                        upstream: nil,
                        is_remote: isRemote
                    ))
            }

            struct BranchListData: Codable {
                var branches: [BranchInfo]
                var current: String
                /// Present only while HEAD is detached, so the normal shape is unchanged.
                /// `current` is deliberately empty in that state — naming a non-branch
                /// there is what sent the model into an impossible `git_checkout`.
                var detached: Bool?
            }

            return makeSuccessResult(
                toolName: Self.name, args: args,
                data: BranchListData(
                    branches: branches, current: currentBranch, detached: detached ? true : nil)
            )
        }
    }
}

// MARK: - git_log

nonisolated struct GitLogTool: ToolHandler {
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
    static let blockedInDefaultStorage = true

    let workFolderRoot: URL
    let resolver: SandboxPathResolver

    static func makeInstance(dependencies: ToolHandlerDependencies) -> Self {
        Self(workFolderRoot: dependencies.workFolderRoot, resolver: dependencies.resolver)
    }

    func handle(context _: ToolExecutionContext, args: [String: Any]) async -> ToolExecutionResult {
        await ToolErrorHandler.execute(toolName: Self.name, args: args) {
            // A work folder that IS a credential store (`~/.ssh`, `~/.claude` opened as a
            // project) is no more git's to touch than the file tools' — asked by every git tool,
            // not only by the five that take paths (#382).
            if resolver.hidesRoot { throw SandboxPathError.protectedWorkFolder }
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
                if GitErrorClassifier.isNotARepository(stderr: result.stderr) {
                    return GitErrorClassifier.notARepositoryError(toolName: Self.name, args: args)
                }
                return makeErrorResult(
                    toolName: Self.name, args: args,
                    code: .commandFailed, message: result.stderr
                )
            }

            var commits: [Commit] = []

            for line in result.stdout.split(separator: "\n") {
                let str = String(line)
                if oneline {
                    let parts = str.split(separator: " ", maxSplits: 1)
                    if parts.count >= 1 {
                        let hash = String(parts[0])
                        let message = parts.count > 1 ? String(parts[1]) : ""
                        commits.append(
                            Commit(hash: hash, message: message, author: nil, date: nil))
                    }
                } else {
                    let parts = str.split(separator: "\u{1F}", maxSplits: 3)
                    if parts.count >= 2 {
                        commits.append(
                            Commit(
                                hash: String(parts[0]),
                                message: String(parts[1]),
                                author: parts.count > 2 ? String(parts[2]) : nil,
                                date: parts.count > 3 ? String(parts[3]) : nil
                            ))
                    }
                }
            }

            struct LogData: Codable {
                var commits: [Commit]
            }

            return makeSuccessResult(
                toolName: Self.name, args: args,
                data: LogData(commits: commits)
            )
        }
    }
}

// MARK: - git_diff

nonisolated struct GitDiffTool: ToolHandler {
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
    static let blockedInDefaultStorage = true

    let workFolderRoot: URL
    let resolver: SandboxPathResolver

    static func makeInstance(dependencies: ToolHandlerDependencies) -> Self {
        Self(workFolderRoot: dependencies.workFolderRoot, resolver: dependencies.resolver)
    }

    func handle(context _: ToolExecutionContext, args: [String: Any]) async -> ToolExecutionResult {
        await ToolErrorHandler.execute(toolName: Self.name, args: args) {
            // A work folder that IS a credential store (`~/.ssh`, `~/.claude` opened as a
            // project) is no more git's to touch than the file tools' — asked by every git tool,
            // not only by the five that take paths (#382).
            if resolver.hidesRoot { throw SandboxPathError.protectedWorkFolder }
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
