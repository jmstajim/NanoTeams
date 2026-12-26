import Foundation

private typealias TN = ToolNames
private typealias JS = JSONSchema

// MARK: - Git Tool Protocol

nonisolated protocol GitToolHandler: ToolHandler {
    var resolver: SandboxPathResolver { get }
    init(workFolderRoot: URL, resolver: SandboxPathResolver)
    func handleProtected(args: [String: Any]) async throws -> ToolExecutionResult
}

nonisolated extension GitToolHandler {
    static var blockedInDefaultStorage: Bool { true }

    static func makeInstance(dependencies: ToolHandlerDependencies) -> Self {
        Self(workFolderRoot: dependencies.workFolderRoot, resolver: dependencies.resolver)
    }

    func handle(context _: ToolExecutionContext, args: [String: Any]) async -> ToolExecutionResult {
        await GitErrorClassifier.runProtected(toolName: Self.name, args: args, resolver: resolver) {
            try await handleProtected(args: args)
        }
    }
}

// MARK: - Git Error Classifier (shared helper)

nonisolated enum GitErrorClassifier {
    static func classify(
        stderr: String, toolName: String, args: [String: Any], subject: String
    ) -> ToolExecutionResult? {
        if isNotARepository(stderr: stderr) {
            return notARepositoryError(toolName: toolName, args: args)
        }
        if stderr.contains("already exists") {
            return makeErrorResult(
                toolName: toolName, args: args,
                code: .conflict,
                message: "\(subject) already exists — choose a different name, or use the existing one."
            )
        }
        if stderr.contains("not found") || stderr.contains("did not match") {
            return makeErrorResult(
                toolName: toolName, args: args,
                code: .fileNotFound,
                message: "\(subject) not found — check the name against the existing branches."
            )
        }
        if stderr.contains("CONFLICT") || stderr.contains("Merge conflict") {
            return makeErrorResult(
                toolName: toolName, args: args,
                // No path list here: this classifier only ever sees stderr, and the
                // callers that CAN parse paths pass them (see the two `git_merge` arms).
                code: .conflict, message: GitConflictParser.conflictMessage(paths: [])
            )
        }
        return nil
    }

    /// True when stderr indicates the working folder isn't a git repo.
    ///
    /// **git has TWO spellings for this, and `git diff` uses the second one.** Every other
    /// command says `fatal: not a git repository (or any of the parent directories): .git`;
    /// `diff` says `warning: Not a git repository. Use --no-index to compare two paths
    /// outside a working tree` — different severity word, different capitalisation, exit 128
    /// all the same. Matching only the first spelling made `git_diff` the one read tool that
    /// did NOT hand the model the skip-git guidance in a non-git folder: it fell through to
    /// the generic arm and returned git's own advice to pass `--no-index`, an argument the
    /// tool does not have. That reads to a model as a fixable argument error, so it retries —
    /// exactly the loop `notARepositoryError` was written to end (run EA190834).
    ///
    /// Still anchored on a git DIAGNOSTIC PREFIX rather than the bare phrase, because
    /// `git_commit` passes stdout through this classifier too and a commit message could
    /// otherwise mention "not a git repository" and be misread as one.
    static func isNotARepository(stderr: String) -> Bool {
        let lower = stderr.lowercased()
        return lower.contains("fatal: not a git repository")
            || lower.contains("warning: not a git repository")
    }

    /// Whether this folder has no repository, ASKED rather than read off a message.
    ///
    /// `git diff` outside a repository, given two or more path operands, chooses `--no-index`
    /// mode instead of saying so, and then reports a pathspec it could not stat — the shape
    /// every git read now has, since each carries `.` plus one `:(exclude)` per hidden location
    /// (#378). The text it prints is not stable enough to match (git rewrites the operand before
    /// quoting it, measured), and a file NAMED like that message would make any match a lie. One
    /// extra process, only on the failure path.
    static func hasNoRepository(in root: URL) -> Bool {
        guard let result = try? ProcessRunner.runRoleGit(["rev-parse", "--git-dir"], in: root) else {
            return false
        }
        // Only git's OWN "not a repository" counts: `rev-parse` fails for a broken `.git/config`
        // too, and answering that with "skip all git tools" would hide the one sentence that
        // says what to repair.
        return !result.success && isNotARepository(stderr: result.stderr)
    }

    /// A branch, remote or ref the caller supplied, checked before it reaches git as an
    /// OPERAND — because git reads a leading `-` as an OPTION, and some of those options run
    /// commands: `git pull '--upload-pack=sh -c …' .` executes that text in the app's own
    /// process tree, outside Seatbelt, with the person's full rights (measured, git 2.54).
    /// The refusal is the whole guard: `--end-of-options` cannot be used here, because the
    /// flags these tools pass (`-b`, `-d`, `-m`) take the operand as their own argument and a
    /// separator in that position becomes the branch name (#382).
    static func validatedOperand(
        _ raw: String, named: String, toolName: String, args: [String: Any]
    ) -> (value: String, rejection: ToolExecutionResult?) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.hasPrefix("-") else {
            return (trimmed, makeErrorResult(
                toolName: toolName, args: args,
                code: .invalidArgs,
                message: "\(named) may not begin with \"-\": git would read \(trimmed) as an option, and some options run commands. Name the branch or remote itself."))
        }
        return (trimmed, nil)
    }

    /// Helpful error envelope for non-git folders. Tells the model to skip git operations
    /// and continue with the actual work.
    static func notARepositoryError(toolName: String, args: [String: Any]) -> ToolExecutionResult {
        makeErrorResult(
            toolName: toolName, args: args,
            code: .commandFailed,
            message: "This work folder is not a git repository. Skip all git_* tools for this run — this folder isn't under version control. Continue with file edits, builds, and tests; submit your deliverables when done."
        )
    }

    /// Runs a git tool body under the standard error envelope after enforcing #382:
    /// a work folder that IS a credential store (`~/.ssh`, `~/.claude`) is never touched by git.
    static func runProtected(
        toolName: String,
        args: [String: Any],
        resolver: SandboxPathResolver,
        body: () async throws -> ToolExecutionResult
    ) async -> ToolExecutionResult {
        await ToolErrorHandler.execute(toolName: toolName, args: args) {
            if resolver.hidesRoot { throw SandboxPathError.protectedWorkFolder }
            return try await body()
        }
    }

    /// Returns a classified failure envelope (or `notARepositoryError` when `subject` is `nil`
    /// and stderr indicates no git repository), falling back to `.commandFailed`.
    static func failureResult(
        stderr: String,
        fallbackMessage: String? = nil,
        toolName: String,
        args: [String: Any],
        subject: String? = nil
    ) -> ToolExecutionResult {
        if let subject {
            if let classified = classify(stderr: stderr, toolName: toolName, args: args, subject: subject) {
                return classified
            }
        } else if isNotARepository(stderr: stderr) {
            return notARepositoryError(toolName: toolName, args: args)
        }
        return makeErrorResult(
            toolName: toolName, args: args, code: .commandFailed, message: fallbackMessage ?? stderr)
    }

    /// Validates a required primary operand and an optional secondary operand, builds the git
    /// argument vector, and executes it via `ProcessRunner.runRoleGit`.
    static func withTwoOperandCommand(
        subcommand: String,
        flag: String? = nil,
        primary: (value: String, name: String),
        secondary: (value: String, name: String)?,
        in workFolderRoot: URL,
        toolName: String,
        args: [String: Any],
        handleResult: (ProcessRunner.Result) -> ToolExecutionResult
    ) throws -> ToolExecutionResult {
        switch try runTwoOperandCommand(
            subcommand: subcommand, flag: flag, primary: primary, secondary: secondary,
            in: workFolderRoot, toolName: toolName, args: args
        ) {
        case .failure(let rejection): return rejection
        case .success(let ran): return handleResult(ran)
        }
    }

    static func runTwoOperandCommand(
        subcommand: String,
        flag: String? = nil,
        primary: (value: String, name: String),
        secondary: (value: String, name: String)?,
        in workFolderRoot: URL,
        toolName: String,
        args: [String: Any]
    ) throws -> Result<ProcessRunner.Result, ToolExecutionResult> {
        let checkedPrimary = validatedOperand(
            primary.value, named: primary.name, toolName: toolName, args: args)
        if let rejection = checkedPrimary.rejection { return .failure(rejection) }
        let checkedSecondary = secondary.map {
            validatedOperand($0.value, named: $0.name, toolName: toolName, args: args)
        }
        if let rejection = checkedSecondary?.rejection { return .failure(rejection) }
        var gitArgs = [subcommand]
        if let flag { gitArgs.append(flag) }
        gitArgs.append(checkedPrimary.value)
        if let secondaryValue = checkedSecondary?.value {
            gitArgs.append(secondaryValue)
        }
        return .success(try ProcessRunner.runRoleGit(gitArgs, in: workFolderRoot))
    }

    static func conflictResultIfReported(
        output: String, toolName: String, args: [String: Any], omitEmptyDetails: Bool
    ) -> ToolExecutionResult? {
        guard output.contains("CONFLICT") || output.contains("Merge conflict") else { return nil }
        let conflictFiles = GitConflictParser.conflictedPaths(in: output)
        let details = (omitEmptyDetails && conflictFiles.isEmpty)
            ? [:] : ["conflicts": conflictFiles.joined(separator: ", ")]
        return makeErrorResult(
            toolName: toolName, args: args,
            code: .conflict,
            message: GitConflictParser.conflictMessage(paths: conflictFiles),
            details: details
        )
    }

    /// Checks the git index (`ls-files -u`) after a seemingly successful merge/pull.
    /// With `merge.autoStash` / `rebase.autoStash`, git can conflict applying the stash and exit 0.
    static func conflictResultIfUnmerged(
        in workFolderRoot: URL, toolName: String, args: [String: Any]
    ) -> ToolExecutionResult? {
        let unmerged = (try? ProcessRunner.runRoleGit(["ls-files", "-u"], in: workFolderRoot))
            .map { GitConflictParser.unmergedPaths(inLsFilesOutput: $0.stdout) } ?? []
        guard !unmerged.isEmpty else { return nil }
        return makeErrorResult(
            toolName: toolName, args: args,
            code: .conflict,
            message: GitConflictParser.conflictMessage(paths: unmerged),
            details: ["conflicts": unmerged.joined(separator: ", ")]
        )
    }
}

// MARK: - git_checkout

nonisolated struct GitCheckoutTool: GitToolHandler {
    static let name = TN.gitCheckout
    static let schema = ToolSchema(
        name: TN.gitCheckout,
        description: "Checkout a branch or commit.",
        parameters: JS.object(
            properties: [
                "branch": JS.string("Branch or commit to checkout"),
                "create": JS.boolean("Create new branch"),
                "from": JS.string("Start point for new branch"),
            ],
            required: ["branch"]
        )
    )
    static let category: ToolCategory = .gitWrite

    let workFolderRoot: URL
    let resolver: SandboxPathResolver

    func handleProtected(args: [String: Any]) async throws -> ToolExecutionResult {
        let branch = try requiredString(args, "branch")
        let create = optionalBool(args, "create", default: false)
        let from = optionalString(args, "from")

        // `from` is a START POINT, which only exists for a branch being created —
        // `git checkout <branch> <start>` means nothing. It used to be dropped SILENTLY,
        // so `git_checkout(branch: "main", from: "v1.0")` reported success while checking
        // out plain `main`: the model asked to land on a specific commit, was told it had,
        // and every later read described a tree it never selected. An argument accepted and
        // ignored is the mirror of advertise-then-reject — say so instead.
        if from != nil, !create {
            return makeErrorResult(
                toolName: Self.name, args: args, code: .invalidArgs,
                message: "`from` is a start point for a NEW branch and applies only with "
                    + "`create: true`. To move onto an existing commit or branch, pass it as "
                    + "`branch` instead."
            )
        }

        let currentResult = try ProcessRunner.runRoleGit(["branch", "--show-current"], in: workFolderRoot)
        let previousBranch = currentResult.stdout.trimmingCharacters(in: .whitespacesAndNewlines)

        return try GitErrorClassifier.withTwoOperandCommand(
            subcommand: "checkout",
            flag: create ? "-b" : nil,
            primary: (value: branch, name: "branch"),
            secondary: from.map { (value: $0, name: "from") },
            in: workFolderRoot,
            toolName: Self.name,
            args: args
        ) { result in
            guard result.success else {
                return GitErrorClassifier.failureResult(
                    stderr: result.stderr, toolName: Self.name, args: args,
                    subject: "Branch '\(branch)'"
                )
            }

            struct CheckoutData: Codable {
                var branch: String
                var previous: String
            }

            return makeSuccessResult(
                toolName: Self.name, args: args,
                data: CheckoutData(branch: branch, previous: previousBranch)
            )
        }
    }
}

// MARK: - git_merge

nonisolated struct GitMergeTool: GitToolHandler {
    static let name = TN.gitMerge
    static let schema = ToolSchema(
        name: TN.gitMerge,
        description: "Merge a branch.",
        parameters: JS.object(
            properties: [
                "branch": JS.string(),
                "no_ff": JS.boolean(),
                "squash": JS.boolean(),
            ],
            required: ["branch"]
        )
    )
    static let category: ToolCategory = .gitWrite

    let workFolderRoot: URL
    let resolver: SandboxPathResolver

    func handleProtected(args: [String: Any]) async throws -> ToolExecutionResult {
        let branch = try requiredString(args, "branch")
        let noFf = optionalBool(args, "no_ff", default: false)
        let squash = optionalBool(args, "squash", default: false)

        let checkedBranch = GitErrorClassifier.validatedOperand(
            branch, named: "branch", toolName: Self.name, args: args)
        if let rejection = checkedBranch.rejection { return rejection }

        var gitArgs = ["merge"]
        if noFf {
            gitArgs.append("--no-ff")
        }
        if squash {
            gitArgs.append("--squash")
        }
        gitArgs.append(checkedBranch.value)

        let result = try ProcessRunner.runRoleGit(gitArgs, in: workFolderRoot)

        // The EXIT STATUS decides, and it is consulted first. `git merge` exits non-zero on
        // a conflict, so a merge that SUCCEEDED cannot be one no matter what its output
        // happened to contain — and its output contains whatever the branch is called.
        // Probing the text first meant merging a branch named e.g. `fix-CONFLICT-handling`
        // could report `CONFLICT` for a merge that landed cleanly, leaving the model to
        // "resolve" conflicts that do not exist. Only once git has said it failed is the
        // text worth reading, and then only to tell a conflict from every other failure.
        //
        // Same reasoning as `GitErrorClassifier.isNotARepository`, which is deliberately
        // anchored so a path containing its marker text can't trigger it.
        guard result.success else {
            return Self.mergeFailureResult(
                result: result, branch: branch, args: args)
        }
        struct MergeData: Codable {
            var success: Bool
            var merged_branch: String
            var conflicts: [String]
        }
        if let conflict = GitErrorClassifier.conflictResultIfUnmerged(
            in: workFolderRoot, toolName: Self.name, args: args
        ) {
            return conflict
        }
        return makeSuccessResult(
            toolName: Self.name, args: args,
            data: MergeData(success: result.success, merged_branch: branch, conflicts: [])
        )
    }

    private static func mergeFailureResult(
        result: ProcessRunner.Result, branch: String, args: [String: Any]
    ) -> ToolExecutionResult {
        let output = result.stdout + result.stderr
        if let conflict = GitErrorClassifier.conflictResultIfReported(
            output: output, toolName: Self.name, args: args, omitEmptyDetails: true
        ) {
            return conflict
        }
        return GitErrorClassifier.failureResult(
            stderr: result.stderr,
            fallbackMessage: result.stderr.isEmpty ? output : result.stderr,
            toolName: Self.name, args: args,
            subject: "Branch '\(branch)'"
        )
    }
}

// MARK: - git_branch

nonisolated struct GitBranchTool: GitToolHandler {
    static let name = TN.gitBranch
    static let schema = ToolSchema(
        name: TN.gitBranch,
        description: "Manage branches.",
        parameters: JS.object(
            properties: [
                "action": JS.string(
                    "Branch operation to perform.",
                    enumValues: BranchAction.allCases.map(\.rawValue)),
                "name": JS.string(),
                "from": JS.string("Start point for action=create."),
                "new_name": JS.string("New name for rename"),
                "force": JS.boolean(),
            ],
            required: ["action", "name"]
        )
    )
    static let category: ToolCategory = .gitWrite

    /// The verbs, in the order the schema advertises them — one source for the `enum:` the
    /// model reads, the `requiredEnum` guard and the exhaustive dispatch below.
    enum BranchAction: String, CaseIterable {
        case create, delete, rename
    }

    let workFolderRoot: URL
    let resolver: SandboxPathResolver

    func handleProtected(args: [String: Any]) async throws -> ToolExecutionResult {
        let action = try requiredEnum(args, "action", as: BranchAction.self)
        let name = try requiredString(args, "name")
        let from = optionalString(args, "from")
        let newName = optionalString(args, "new_name")
        let force = optionalBool(args, "force", default: false)

        let checked = Self.validateBranchOperands(
            name: name, from: from, newName: newName, args: args)
        if let rejection = checked.rejection { return rejection }

        let command = Self.buildBranchGitArgs(
            action: action,
            checkedName: checked.name,
            checkedFrom: checked.from,
            checkedNewName: checked.newName,
            force: force,
            args: args
        )
        if let rejection = command.rejection { return rejection }

        let result = try ProcessRunner.runRoleGit(command.gitArgs, in: workFolderRoot)
        guard result.success else {
            return GitErrorClassifier.failureResult(
                stderr: result.stderr, toolName: Self.name, args: args,
                subject: "Branch '\(name)'"
            )
        }

        struct BranchData: Codable {
            var action: String
            var name: String
            var new_name: String?
        }

        return makeSuccessResult(
            toolName: Self.name, args: args,
            data: BranchData(action: action.rawValue, name: name, new_name: newName)
        )
    }

    private static func validateBranchOperands(
        name: String, from: String?, newName: String?, args: [String: Any]
    ) -> (name: String, from: String?, newName: String?, rejection: ToolExecutionResult?) {
        let checkedName = GitErrorClassifier.validatedOperand(
            name, named: "name", toolName: Self.name, args: args)
        if let rejection = checkedName.rejection {
            return (checkedName.value, nil, nil, rejection)
        }
        let checkedFrom = from.map {
            GitErrorClassifier.validatedOperand($0, named: "from", toolName: Self.name, args: args)
        }
        if let rejection = checkedFrom?.rejection {
            return (checkedName.value, nil, nil, rejection)
        }
        let checkedNewName = newName.map {
            GitErrorClassifier.validatedOperand($0, named: "new_name", toolName: Self.name, args: args)
        }
        if let rejection = checkedNewName?.rejection {
            return (checkedName.value, checkedFrom?.value, nil, rejection)
        }
        return (checkedName.value, checkedFrom?.value, checkedNewName?.value, nil)
    }

    private static func buildBranchGitArgs(
        action: BranchAction,
        checkedName: String,
        checkedFrom: String?,
        checkedNewName: String?,
        force: Bool,
        args: [String: Any]
    ) -> (gitArgs: [String], rejection: ToolExecutionResult?) {
        switch action {
        case .create:
            return buildCreateBranchArgs(
                name: checkedName, from: checkedFrom, hasNewName: checkedNewName != nil, force: force, args: args)
        case .delete:
            return buildDeleteBranchArgs(
                name: checkedName, hasFrom: checkedFrom != nil, hasNewName: checkedNewName != nil, force: force, args: args)
        case .rename:
            return buildRenameBranchArgs(
                name: checkedName, hasFrom: checkedFrom != nil, newName: checkedNewName, force: force, args: args)
        }
    }

    private static func buildCreateBranchArgs(
        name: String, from: String?, hasNewName: Bool, force: Bool, args: [String: Any]
    ) -> (gitArgs: [String], rejection: ToolExecutionResult?) {
        if let rejection = rejectInapplicable(
            "new_name", supplied: hasNewName, appliesTo: ["rename"], toolName: Self.name, args: args) {
            return ([], rejection)
        }
        var gitArgs = ["branch"]
        if force { gitArgs.append("--force") }
        gitArgs.append(name)
        if let from { gitArgs.append(from) }
        return (gitArgs, nil)
    }

    private static func buildDeleteBranchArgs(
        name: String, hasFrom: Bool, hasNewName: Bool, force: Bool, args: [String: Any]
    ) -> (gitArgs: [String], rejection: ToolExecutionResult?) {
        if let rejection = rejectInapplicable(
            "from", supplied: hasFrom, appliesTo: ["create"], toolName: Self.name, args: args) {
            return ([], rejection)
        }
        if let rejection = rejectInapplicable(
            "new_name", supplied: hasNewName, appliesTo: ["rename"], toolName: Self.name, args: args) {
            return ([], rejection)
        }
        return (["branch", force ? "-D" : "-d", name], nil)
    }

    private static func buildRenameBranchArgs(
        name: String, hasFrom: Bool, newName: String?, force: Bool, args: [String: Any]
    ) -> (gitArgs: [String], rejection: ToolExecutionResult?) {
        if let rejection = rejectInapplicable(
            "from", supplied: hasFrom, appliesTo: ["create"], toolName: Self.name, args: args) {
            return ([], rejection)
        }
        guard let newName else {
            return ([], makeErrorResult(
                toolName: Self.name, args: args,
                code: .invalidArgs, message: "Set new_name for the rename action."
            ))
        }
        return (["branch", force ? "-M" : "-m", name, newName], nil)
    }
}
