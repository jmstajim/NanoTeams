import Foundation

private typealias TN = ToolNames
private typealias JS = JSONSchema

// MARK: - git_add

nonisolated struct GitAddTool: GitToolHandler {
    static let name = TN.gitAdd
    static let schema = ToolSchema(
        name: TN.gitAdd,
        description: "Add files to git staging area for commit.",
        parameters: JS.object(
            properties: [
                "paths": JS.array(items: JS.string()),
            ],
            required: ["paths"]
        )
    )
    static let category: ToolCategory = .gitWrite
    static let undeclaredArguments = ToolArgumentVocabulary.aliases(["files", "path", "file"], of: "paths")

    let workFolderRoot: URL
    let resolver: SandboxPathResolver

    func handleProtected(args: [String: Any]) async throws -> ToolExecutionResult {
        // `files` / `path` / `file` arrive here as `paths` (`undeclaredArguments`); a bare
        // string coerces to a one-element list.
        let paths = try requiredStringArray(args, "paths")

        // `{"paths": []}` reaches here intact (coerceStringArray keeps an explicitly
        // empty list), and a bare `git add` exits 0 — so the model asked to stage
        // files, staged none, and read ok:true. Same success-envelope-for-a-no-op
        // shape as the git_pull regression fixed 2026-08-07.
        guard !paths.isEmpty else {
            throw ToolArgumentError.invalidValue(
                key: "paths",
                detail: "is empty — name at least one file, or \".\" to stage everything.")
        }

        // Absolute and redundant-work-folder-name forms are tolerated, as in the file
        // tools; a path those tools REFUSE is refused here too (#378).
        //
        // The positives are EXPANDED here rather than handed to git with the hidden
        // locations as `:(exclude)` beside them: measured on git 2.54, an exclude next to a
        // directory positive makes `git add` stage NOTHING for some directory names and
        // everything for others, silently, under exit 0 — and the envelope then reported
        // what the caller asked for rather than what git did. Expanding means every path
        // staged is one this tool judged and can name (#378).
        let positives = try resolver.gitPositives(forPaths: paths)
        let found = try Self.filesToStage(
            positives: positives, resolver: resolver, in: workFolderRoot)
        switch found {
        case .gitRefused(let failure):
            return Self.addRefusalResult(failure: failure, args: args)
        case .found(let files):
            return try stageFoundFiles(files, positives: positives, args: args)
        }
    }

    private static func addRefusalResult(failure: String, args: [String: Any]) -> ToolExecutionResult {
        if GitErrorClassifier.isNotARepository(stderr: failure) {
            return GitErrorClassifier.notARepositoryError(toolName: Self.name, args: args)
        }
        return makeErrorResult(
            toolName: Self.name, args: args,
            code: .commandFailed,
            message: failure.isEmpty
                ? "git add failed with no output — check that the paths exist inside the work folder."
                : failure)
    }

    private func stageFoundFiles(
        _ files: [String], positives: [String], args: [String: Any]
    ) throws -> ToolExecutionResult {
        struct AddData: Codable {
            var staged: [String]
        }
        guard !files.isEmpty else {
            return Self.emptyStageResult(positives: positives, args: args)
        }
        var gitArgs = ["add", "--"]
        gitArgs.append(contentsOf: files.map(resolver.gitLiteral))
        let result = try ProcessRunner.runRoleGit(gitArgs, in: workFolderRoot)
        guard result.success else {
            return makeErrorResult(
                toolName: Self.name, args: args,
                code: .commandFailed,
                message: result.stderr.isEmpty
                    ? "git add failed with no output — check that the paths exist inside the work folder."
                    : result.stderr)
        }
        return makeSuccessResult(toolName: Self.name, args: args, data: AddData(staged: files))
    }

    private static func emptyStageResult(positives: [String], args: [String: Any]) -> ToolExecutionResult {
        struct AddData: Codable {
            var staged: [String]
        }
        guard positives.allSatisfy({ $0 == "." }) else {
            return makeErrorResult(
                toolName: Self.name, args: args,
                code: .commandFailed,
                message: "did not match any files that are new, changed or deleted: "
                    + positives.joined(separator: ", ")
                    + ". Check the path with list_files, or pass \".\" to stage the whole work folder.")
        }
        return makeSuccessResult(
            toolName: Self.name, args: args,
            data: AddData(staged: []),
            meta: ToolResultMeta(
                truncated: false,
                warnings: ["Nothing to stage under \(positives.joined(separator: ", "))"
                    + " — no file there is new, changed or deleted."]))
    }
}

extension GitAddTool {
    /// Every file under `positives` that `git add` would touch — new, changed or deleted — as
    /// work-folder-relative paths the resolver permits.
    ///
    /// Two queries, because they answer different halves and disagree about their root:
    /// `ls-files --others` prints paths relative to the CWD, `diff --name-only` relative to the
    /// REPOSITORY (measured), so the diff side takes `--relative`. Both are read-only.
    enum StageCandidates {
        case found([String])
        /// git's own first line — the arm `git add` had before, kept so a broken repository
        /// still reports what git said rather than an empty stage.
        case gitRefused(String)
    }

    static func filesToStage(
        positives: [String], resolver: SandboxPathResolver, in root: URL
    ) throws -> StageCandidates {
        var found: Set<String> = []
        for positive in positives {
            let spec = resolver.gitLiteral(positive)
            for query in [
                ["ls-files", "--others", "--exclude-standard", "--", spec],
                ["diff", "--relative", "--name-only", "--", spec],
            ] {
                let result = try ProcessRunner.runRoleGit(query, in: root)
                guard result.success else { return .gitRefused(result.stderr) }
                found.formUnion(
                    result.stdout.split(separator: "\n", omittingEmptySubsequences: true)
                        .map(String.init))
            }
        }
        // Judged one by one, so nothing hidden can ride in on a directory the caller named.
        let permitted = found.filter { relative in
            let path = (root.path as NSString).appendingPathComponent(relative)
            return resolver.permits(canonicalPath: SandboxPathResolver.canonicalPath(path))
        }
        return .found(permitted.sorted())
    }
}

// MARK: - git_commit

nonisolated struct GitCommitTool: GitToolHandler {
    static let name = TN.gitCommit
    static let schema = ToolSchema(
        name: TN.gitCommit,
        description: "Commit staged changes.",
        parameters: JS.object(
            properties: [
                "message": JS.string(),
                "amend": JS.boolean(),
            ],
            required: ["message"]
        )
    )
    static let category: ToolCategory = .gitWrite

    let workFolderRoot: URL
    let resolver: SandboxPathResolver

    func handleProtected(args: [String: Any]) async throws -> ToolExecutionResult {
        let message = try requiredString(args, "message")
        let amend = optionalBool(args, "amend", default: false)

        var gitArgs = ["commit", "-m", message]
        if amend {
            gitArgs.append("--amend")
        }

        let result = try ProcessRunner.runRoleGit(gitArgs, in: workFolderRoot)

        guard result.success else {
            let errorMessage = result.stderr + result.stdout
            if GitErrorClassifier.isNotARepository(stderr: errorMessage) {
                return GitErrorClassifier.notARepositoryError(toolName: Self.name, args: args)
            }
            // Git spells the same situation two ways: "nothing to commit" normally,
            // and "nothing added to commit but untracked files present" when the tree
            // holds only untracked files. Matching one left the other as COMMAND_FAILED
            // — two error codes for one failure class, which `ToolErrorNotePolicy.direction`
            // then routes differently.
            if errorMessage.contains("nothing to commit")
                || errorMessage.contains("nothing added to commit") {
                // Keep git's actionable half. Collapsing both spellings to a bare
                // "Nothing to commit" would fix the error CODE and lose the only
                // sentence that tells the model what to do next.
                let untrackedOnly = errorMessage.contains("untracked files present")
                    || errorMessage.contains("nothing added to commit")
                return makeErrorResult(
                    toolName: Self.name, args: args,
                    code: .conflict,
                    message: untrackedOnly
                        ? "Nothing to commit — only untracked files are present. Stage them with git_add first."
                        : "Nothing to commit — the working tree is clean. Continue with the next step."
                )
            }
            return makeErrorResult(
                toolName: Self.name, args: args,
                code: .commandFailed, message: errorMessage
            )
        }

        let hashResult = try ProcessRunner.runRoleGit(["rev-parse", "HEAD"], in: workFolderRoot)
        let hash =
            hashResult.success
                ? hashResult.stdout.trimmingCharacters(in: .whitespacesAndNewlines) : ""

        struct CommitData: Codable {
            var hash: String
            var message: String
        }

        return makeSuccessResult(
            toolName: Self.name, args: args,
            data: CommitData(hash: hash, message: message)
        )
    }
}

// MARK: - git_pull

nonisolated struct GitPullTool: GitToolHandler {
    static let name = TN.gitPull
    static let schema = ToolSchema(
        name: TN.gitPull,
        description: "Pull from remote.",
        parameters: JS.object(
            properties: [
                "remote": JS.string("Remote name; omit for origin."),
                "branch": JS.string(),
                "rebase": JS.boolean("Rebase instead of merge"),
            ]
        )
    )
    static let category: ToolCategory = .gitWrite

    let workFolderRoot: URL
    let resolver: SandboxPathResolver

    func handleProtected(args: [String: Any]) async throws -> ToolExecutionResult {
        let remote = optionalString(args, "remote") ?? "origin"
        let branch = optionalString(args, "branch")
        let rebase = optionalBool(args, "rebase", default: false)

        return try GitErrorClassifier.withTwoOperandCommand(
            subcommand: "pull",
            flag: rebase ? "--rebase" : nil,
            primary: (value: remote, name: "remote"),
            secondary: branch.map { (value: $0, name: "branch") },
            in: workFolderRoot,
            toolName: Self.name,
            args: args
        ) { result in
            let output = result.stdout + result.stderr

            struct PullData: Codable {
                var success: Bool
                var conflicts: [String]
                var output: String
            }

            guard result.success else {
                if let conflict = GitErrorClassifier.conflictResultIfReported(
                    output: output, toolName: Self.name, args: args, omitEmptyDetails: false
                ) {
                    return conflict
                }
                return GitErrorClassifier.failureResult(
                    stderr: result.stderr,
                    fallbackMessage: result.stderr.isEmpty ? output : result.stderr,
                    toolName: Self.name, args: args,
                    subject: "Remote '\(remote)'"
                )
            }

            if let conflict = GitErrorClassifier.conflictResultIfUnmerged(
                in: workFolderRoot, toolName: Self.name, args: args
            ) {
                return conflict
            }

            return makeSuccessResult(
                toolName: Self.name, args: args,
                data: PullData(success: result.success, conflicts: [], output: output)
            )
        }
    }
}

// MARK: - git_stash

nonisolated struct GitStashTool: GitToolHandler {
    static let name = TN.gitStash
    static let schema = ToolSchema(
        name: TN.gitStash,
        description: "Stash changes.",
        parameters: JS.object(
            properties: [
                "action": JS.string(
                    "Stash operation to perform.",
                    enumValues: StashAction.allCases.map(\.rawValue)),
                "message": JS.string(),
                "index": JS.integer("0-based index into the stash list.", minimum: 0),
                "include_untracked": JS.boolean(),
            ],
            required: ["action"]
        )
    )
    static let category: ToolCategory = .gitWrite

    /// The verbs, in the order the schema advertises them — one source for the `enum:` the
    /// model reads, the `requiredEnum` guard and the exhaustive dispatch below.
    enum StashAction: String, CaseIterable {
        case push, pop, apply, list, drop
    }

    let workFolderRoot: URL
    let resolver: SandboxPathResolver

    func handleProtected(args: [String: Any]) async throws -> ToolExecutionResult {
        let action = try requiredEnum(args, "action", as: StashAction.self)
        let message = optionalString(args, "message")
        let index = optionalInt(args, "index")
        let includeUntracked = optionalBool(args, "include_untracked", default: false)

        if let rejection = Self.validateStashArguments(
            action: action, message: message, index: index, args: args
        ) {
            return rejection
        }

        let gitArgs = try buildStashGitArgs(
            action: action, message: message, index: index, includeUntracked: includeUntracked
        )
        let result = try ProcessRunner.runRoleGit(gitArgs, in: workFolderRoot)

        guard result.success else {
            return makeErrorResult(
                toolName: Self.name, args: args,
                code: .commandFailed, message: result.stderr
            )
        }

        struct StashData: Codable {
            var action: String
            var output: String
        }

        return makeSuccessResult(
            toolName: Self.name, args: args,
            data: StashData(action: action.rawValue, output: result.stdout)
        )
    }

    private static let stashIndexVerbs: [StashAction] = [.pop, .apply, .drop]

    private static func validateStashArguments(
        action: StashAction,
        message: String?,
        index: Int?,
        args: [String: Any]
    ) -> ToolExecutionResult? {
        if action != .push {
            if let rejected = rejectInapplicable(
                "message", supplied: message != nil, appliesTo: ["push"],
                toolName: Self.name, args: args
            ) { return rejected }
            let suppliedUntracked = args["include_untracked"] != nil && !(args["include_untracked"] is NSNull)
            if let rejected = rejectInapplicable(
                "include_untracked", supplied: suppliedUntracked, appliesTo: ["push"],
                toolName: Self.name, args: args
            ) { return rejected }
        }
        if !stashIndexVerbs.contains(action) {
            return rejectInapplicable(
                "index", supplied: index != nil, appliesTo: stashIndexVerbs.map(\.rawValue),
                toolName: Self.name, args: args)
        }
        return nil
    }

    private func buildStashGitArgs(
        action: StashAction,
        message: String?,
        index: Int?,
        includeUntracked: Bool
    ) throws -> [String] {
        switch action {
        case .push:
            var gitArgs = ["stash", "push"]
            if includeUntracked { gitArgs.append("-u") }
            if let message {
                gitArgs.append("-m")
                gitArgs.append(message)
            }
            gitArgs.append("--")
            gitArgs.append(contentsOf: try resolver.gitPathspecs(forPaths: nil))
            return gitArgs
        case .pop, .apply, .drop:
            var gitArgs = ["stash", action.rawValue]
            if let index { gitArgs.append("stash@{\(index)}") }
            return gitArgs
        case .list:
            return ["stash", "list"]
        }
    }
}
