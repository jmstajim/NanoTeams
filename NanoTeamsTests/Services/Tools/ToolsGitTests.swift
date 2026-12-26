import XCTest

@testable import NanoTeams

final class ToolsGitTests: XCTestCase {
    private let fileManager = FileManager.default
    private var tempDir: URL!
    private var runtime: ToolRuntime!
    private var context: ToolExecutionContext!

    override func setUpWithError() throws {
        try super.setUpWithError()
        // Use standardizedFileURL to resolve symlinks (/var -> /private/var on macOS)
        tempDir = fileManager.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .standardizedFileURL
        try fileManager.createDirectory(at: tempDir, withIntermediateDirectories: true)

        // Create .nanoteams directory
        let paths = NTMSPaths(workFolderRoot: tempDir)
        try fileManager.createDirectory(at: paths.nanoteamsDir, withIntermediateDirectories: true)

        // Initialize git repository
        try initGitRepo()

        // Create registry with git tools
        let (_, run) = ToolRegistry.defaultRegistry(
            workFolderRoot: tempDir,
            toolCallsLogURL: paths.toolCallsJSONL(taskID: 0, runID: 0)
        )
        runtime = run

        context = ToolExecutionContext(
            workFolderRoot: tempDir,
            taskID: Int(),
            runID: 0,
            roleID: "test_role"
        )
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? fileManager.removeItem(at: tempDir)
        }
//        registry = nil
//        runtime = nil
        context = nil
        tempDir = nil
        try super.tearDownWithError()
    }

    private func initGitRepo() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["init"]
        process.currentDirectoryURL = tempDir
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()

        // Configure git user for commits
        configureGitUser()
    }

    private func configureGitUser() {
        let configCommands = [
            ["config", "user.email", "test@example.com"],
            ["config", "user.name", "Test User"]
        ]

        for args in configCommands {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            process.arguments = args
            process.currentDirectoryURL = tempDir
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try? process.run()
            process.waitUntilExit()
        }
    }

    private func runGitCommand(_ args: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = args
        process.currentDirectoryURL = tempDir

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice

        try process.run()
        process.waitUntilExit()

        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        return String(data: data, encoding: .utf8) ?? ""
    }

    // MARK: - git_status Tests

    func testGitStatus_emptyRepo() async {
        let call = StepToolCall(name: "git_status", argumentsJSON: "{}")
        let results = await runtime.executeAll(context: context, toolCalls: [call])

        XCTAssertEqual(results.count, 1)
        XCTAssertFalse(results[0].isError)
        XCTAssertTrue(results[0].outputJSON.contains("clean\":true") || results[0].outputJSON.contains("clean\": true"))
    }

    func testGitStatus_withUntrackedFile() async throws {
        // Create an untracked file
        try "New content".write(to: tempDir.appendingPathComponent("untracked.txt"), atomically: true, encoding: .utf8)

        let call = StepToolCall(name: "git_status", argumentsJSON: "{}")
        let results = await runtime.executeAll(context: context, toolCalls: [call])

        XCTAssertFalse(results[0].isError)
        XCTAssertTrue(results[0].outputJSON.contains("untracked.txt"))
        XCTAssertTrue(results[0].outputJSON.contains("clean\":false") || results[0].outputJSON.contains("clean\": false"))
    }

    func testGitStatus_showsBranchName() async throws {
        // Create initial commit to have a branch
        try "Initial".write(to: tempDir.appendingPathComponent("initial.txt"), atomically: true, encoding: .utf8)
        _ = try runGitCommand(["add", "initial.txt"])
        _ = try runGitCommand(["commit", "-m", "Initial commit"])

        let call = StepToolCall(name: "git_status", argumentsJSON: "{}")
        let results = await runtime.executeAll(context: context, toolCalls: [call])

        XCTAssertFalse(results[0].isError)
        // Should contain branch name (main or master)
        let output = results[0].outputJSON
        XCTAssertTrue(output.contains("branch"))
    }

    // MARK: - git_add Tests

    func testGitAdd_stagesFile() async throws {
        try "Content".write(to: tempDir.appendingPathComponent("to_stage.txt"), atomically: true, encoding: .utf8)

        let call = StepToolCall(
            name: "git_add",
            argumentsJSON: "{\"paths\": [\"to_stage.txt\"]}"
        )
        let results = await runtime.executeAll(context: context, toolCalls: [call])

        XCTAssertFalse(results[0].isError)
        XCTAssertTrue(results[0].outputJSON.contains("to_stage.txt"))

        // Verify file is staged
        let statusOutput = try runGitCommand(["status", "--porcelain"])
        XCTAssertTrue(statusOutput.contains("A  to_stage.txt") || statusOutput.contains("A to_stage.txt"))
    }

    func testGitAdd_stagesMultipleFiles() async throws {
        try "A".write(to: tempDir.appendingPathComponent("file_a.txt"), atomically: true, encoding: .utf8)
        try "B".write(to: tempDir.appendingPathComponent("file_b.txt"), atomically: true, encoding: .utf8)

        let call = StepToolCall(
            name: "git_add",
            argumentsJSON: "{\"paths\": [\"file_a.txt\", \"file_b.txt\"]}"
        )
        let results = await runtime.executeAll(context: context, toolCalls: [call])

        XCTAssertFalse(results[0].isError)
        XCTAssertTrue(results[0].outputJSON.contains("file_a.txt"))
        XCTAssertTrue(results[0].outputJSON.contains("file_b.txt"))
    }

    func testGitAdd_singularPathAlias() async throws {
        try "content".write(to: tempDir.appendingPathComponent("alias_test.txt"), atomically: true, encoding: .utf8)

        let call = StepToolCall(
            name: "git_add",
            argumentsJSON: "{\"path\": \"alias_test.txt\"}"
        )
        let results = await runtime.executeAll(context: context, toolCalls: [call])

        XCTAssertFalse(results[0].isError)
        XCTAssertTrue(results[0].outputJSON.contains("alias_test.txt"))
    }

    func testGitAdd_filesArrayAlias() async throws {
        try "A".write(to: tempDir.appendingPathComponent("files_alias_a.txt"), atomically: true, encoding: .utf8)
        try "B".write(to: tempDir.appendingPathComponent("files_alias_b.txt"), atomically: true, encoding: .utf8)

        let call = StepToolCall(
            name: "git_add",
            argumentsJSON: "{\"files\": [\"files_alias_a.txt\", \"files_alias_b.txt\"]}"
        )
        let results = await runtime.executeAll(context: context, toolCalls: [call])

        XCTAssertFalse(results[0].isError)
        XCTAssertTrue(results[0].outputJSON.contains("files_alias_a.txt"))
        XCTAssertTrue(results[0].outputJSON.contains("files_alias_b.txt"))
    }

    func testGitAdd_fileSingularAlias() async throws {
        try "content".write(to: tempDir.appendingPathComponent("file_alias.txt"), atomically: true, encoding: .utf8)

        let call = StepToolCall(
            name: "git_add",
            argumentsJSON: "{\"file\": \"file_alias.txt\"}"
        )
        let results = await runtime.executeAll(context: context, toolCalls: [call])

        XCTAssertFalse(results[0].isError)
        XCTAssertTrue(results[0].outputJSON.contains("file_alias.txt"))
    }

    // MARK: - git_add path normalization (absolute / redundant-prefix / glob)

    /// An absolute path under the repo root stages the file AND reports the repo-relative
    /// form in `staged:` (not the absolute string).
    func testGitAdd_absolutePathUnderRoot_stagesRelativeAndReportsRelative() async throws {
        try fileManager.createDirectory(
            at: tempDir.appendingPathComponent("sub"), withIntermediateDirectories: true)
        let fileURL = tempDir.appendingPathComponent("sub/file.txt")
        try "content".write(to: fileURL, atomically: true, encoding: .utf8)

        let call = StepToolCall(name: "git_add", argumentsJSON: "{\"paths\": [\"\(fileURL.path)\"]}")
        let results = await runtime.executeAll(context: context, toolCalls: [call])

        // The envelope JSON-escapes `/` as `\/`; normalize before substring checks.
        let out = results[0].outputJSON.replacingOccurrences(of: "\\/", with: "/")
        XCTAssertFalse(results[0].isError, "got: \(out)")
        XCTAssertTrue(out.contains("sub/file.txt"), "staged should report the relative path: \(out)")
        XCTAssertFalse(out.contains(fileURL.path), "should not echo the absolute path: \(out)")
        let status = try runGitCommand(["status", "--porcelain"])
        XCTAssertTrue(status.contains("A  sub/file.txt") || status.contains("A sub/file.txt"), "got: \(status)")
    }

    /// A redundant leading work-folder-name component is stripped end-to-end through the handler.
    func testGitAdd_redundantWorkFolderNamePrefix_stripsAndStages() async throws {
        try "content".write(to: tempDir.appendingPathComponent("redundant.txt"), atomically: true, encoding: .utf8)
        let prefix = tempDir.lastPathComponent
        let call = StepToolCall(name: "git_add", argumentsJSON: "{\"paths\": [\"\(prefix)/redundant.txt\"]}")
        let results = await runtime.executeAll(context: context, toolCalls: [call])

        XCTAssertFalse(results[0].isError, "got: \(results[0].outputJSON)")
        XCTAssertTrue(results[0].outputJSON.contains("redundant.txt"))
        let status = try runGitCommand(["status", "--porcelain"])
        XCTAssertTrue(status.contains("A  redundant.txt") || status.contains("A redundant.txt"), "got: \(status)")
    }

    /// A glob pathspec passes through untouched so git itself expands it.
    /// A wildcard is refused rather than passed through, because it cannot be SERVED beside the
    /// `:(exclude)` list every git call carries: measured on git 2.54, a wildcard positive next
    /// to any exclude stages NOTHING and exits 0 (#378). The refusal names the repair, and `.`
    /// or the files themselves still work.
    func testGitAdd_globPathspec_isRefusedAndNamesTheRepair() async throws {
        try "A".write(to: tempDir.appendingPathComponent("g1.txt"), atomically: true, encoding: .utf8)
        try "B".write(to: tempDir.appendingPathComponent("g2.txt"), atomically: true, encoding: .utf8)
        let call = StepToolCall(name: "git_add", argumentsJSON: "{\"paths\": [\"*.txt\"]}")
        let results = await runtime.executeAll(context: context, toolCalls: [call])

        XCTAssertTrue(results[0].isError, "got: \(results[0].outputJSON)")
        XCTAssertTrue(results[0].outputJSON.contains("patterns are not accepted"), results[0].outputJSON)
        XCTAssertEqual(try runGitCommand(["diff", "--cached", "--name-only"]), "")

        let named = StepToolCall(name: "git_add", argumentsJSON: "{\"paths\": [\"g1.txt\", \"g2.txt\"]}")
        let staged = await runtime.executeAll(context: context, toolCalls: [named])
        XCTAssertFalse(staged[0].isError, "got: \(staged[0].outputJSON)")
        let status = try runGitCommand(["status", "--porcelain"])
        XCTAssertTrue(status.contains("g1.txt"), "got: \(status)")
        XCTAssertTrue(status.contains("g2.txt"), "got: \(status)")
    }

    /// git_diff's `paths` filter is normalized too. Uses a REDUNDANT-PREFIX scope (not an
    /// absolute path) deliberately: git resolves absolute pathspecs natively, so an
    /// absolute-scope test would pass even with normalization removed (tautological). With
    /// the raw `<rootName>/scoped.txt` git finds nothing (literal nonexistent path); only
    /// `relativizePathspec` stripping the prefix to `scoped.txt` surfaces the change — so
    /// this test fails if the `.map { relativizePathspec }` is dropped from git_diff.
    func testGitDiff_redundantPrefixScope_normalizes() async throws {
        try "v1\n".write(to: tempDir.appendingPathComponent("scoped.txt"), atomically: true, encoding: .utf8)
        _ = try runGitCommand(["add", "scoped.txt"])
        _ = try runGitCommand(["commit", "-m", "init"])
        try "v2\n".write(to: tempDir.appendingPathComponent("scoped.txt"), atomically: true, encoding: .utf8)

        let scoped = "\(tempDir.lastPathComponent)/scoped.txt"
        let call = StepToolCall(name: "git_diff", argumentsJSON: "{\"paths\": [\"\(scoped)\"]}")
        let results = await runtime.executeAll(context: context, toolCalls: [call])

        XCTAssertFalse(results[0].isError, "got: \(results[0].outputJSON)")
        XCTAssertTrue(results[0].outputJSON.contains("scoped.txt"),
                      "diff scoped by a redundant-prefix path should show the change: \(results[0].outputJSON)")
    }

    /// git_log's `paths` filter is normalized too. REDUNDANT-PREFIX scope (see git_diff
    /// sibling for why absolute would be tautological): raw `<rootName>/logged.txt` finds no
    /// commits; only `relativizePathspec` stripping to `logged.txt` surfaces the commit, so
    /// this fails if the `.map { relativizePathspec }` is dropped from git_log.
    func testGitLog_redundantPrefixScope_normalizes() async throws {
        try "x\n".write(to: tempDir.appendingPathComponent("logged.txt"), atomically: true, encoding: .utf8)
        _ = try runGitCommand(["add", "logged.txt"])
        _ = try runGitCommand(["commit", "-m", "add logged file"])

        let scoped = "\(tempDir.lastPathComponent)/logged.txt"
        let call = StepToolCall(name: "git_log", argumentsJSON: "{\"paths\": [\"\(scoped)\"]}")
        let results = await runtime.executeAll(context: context, toolCalls: [call])

        XCTAssertFalse(results[0].isError, "got: \(results[0].outputJSON)")
        XCTAssertTrue(results[0].outputJSON.contains("add logged file"),
                      "git_log scoped by a redundant-prefix path should find the commit: \(results[0].outputJSON)")
    }

    func testGitAdd_missingPathsArgument() async {
        let call = StepToolCall(name: "git_add", argumentsJSON: "{}")
        let results = await runtime.executeAll(context: context, toolCalls: [call])

        XCTAssertTrue(results[0].isError)
        XCTAssertTrue(results[0].outputJSON.contains("INVALID_ARGS"))
        // The error names the tool's own argument only (R1.8.3): `files` / `path` / `file`
        // are taught by the rename note when the model sends them, never advertised here.
        XCTAssertTrue(
            results[0].outputJSON.contains("Missing required argument: paths"),
            "Got: \(results[0].outputJSON)")
        XCTAssertFalse(results[0].outputJSON.contains("files"), "Got: \(results[0].outputJSON)")
    }

    // MARK: - git_commit Tests

    func testGitCommit_commitsStaged() async throws {
        try "Content".write(to: tempDir.appendingPathComponent("commit_me.txt"), atomically: true, encoding: .utf8)
        _ = try runGitCommand(["add", "commit_me.txt"])

        let call = StepToolCall(
            name: "git_commit",
            argumentsJSON: "{\"message\": \"Test commit message\"}"
        )
        let results = await runtime.executeAll(context: context, toolCalls: [call])

        XCTAssertFalse(results[0].isError)

        // Verify commit was made
        let logOutput = try runGitCommand(["log", "--oneline", "-1"])
        XCTAssertTrue(logOutput.contains("Test commit message"))
    }

    func testGitCommit_nothingToCommit() async throws {
        // Create initial commit first
        try "Initial".write(to: tempDir.appendingPathComponent("initial.txt"), atomically: true, encoding: .utf8)
        _ = try runGitCommand(["add", "initial.txt"])
        _ = try runGitCommand(["commit", "-m", "Initial"])

        // Try to commit with nothing staged
        let call = StepToolCall(
            name: "git_commit",
            argumentsJSON: "{\"message\": \"Empty commit\"}"
        )
        let results = await runtime.executeAll(context: context, toolCalls: [call])

        XCTAssertTrue(results[0].isError)
        XCTAssertTrue(
            results[0].outputJSON.contains("CONFLICT") ||
                results[0].outputJSON.contains("nothing to commit")
        )
    }

    func testGitCommit_missingMessage() async {
        let call = StepToolCall(name: "git_commit", argumentsJSON: "{}")
        let results = await runtime.executeAll(context: context, toolCalls: [call])

        XCTAssertTrue(results[0].isError)
        XCTAssertTrue(results[0].outputJSON.contains("INVALID_ARGS"))
    }

    // MARK: - git_diff Tests

    func testGitDiff_showsUnstagedChanges() async throws {
        // Create and commit a file
        try "Original".write(to: tempDir.appendingPathComponent("diff_test.txt"), atomically: true, encoding: .utf8)
        _ = try runGitCommand(["add", "diff_test.txt"])
        _ = try runGitCommand(["commit", "-m", "Initial"])

        // Modify the file
        try "Modified".write(to: tempDir.appendingPathComponent("diff_test.txt"), atomically: true, encoding: .utf8)

        let call = StepToolCall(name: "git_diff", argumentsJSON: "{}")
        let results = await runtime.executeAll(context: context, toolCalls: [call])

        XCTAssertFalse(results[0].isError)
        XCTAssertTrue(results[0].outputJSON.contains("diff_test.txt"))
    }

    /// Run 12 regression: Code Reviewer called `git_diff`, saw only `.aicorp/*` legacy
    /// deletions in the tracked diff, and wrote a factually wrong review claiming SWE's
    /// calculator files didn't exist — they were untracked. `git_diff` must expose
    /// untracked files so downstream reviewers aren't blind to them.
    func testGitDiff_includesUntrackedFilesInResult() async throws {
        // Seed a committed file so the repo has history
        try "seed".write(to: tempDir.appendingPathComponent("seed.txt"), atomically: true, encoding: .utf8)
        _ = try runGitCommand(["add", "seed.txt"])
        _ = try runGitCommand(["commit", "-m", "Initial"])

        // Add an untracked file (never `git add`-ed) — what SWE's new files looked like in Run 12
        try "brand new".write(to: tempDir.appendingPathComponent("NewCalculator.swift"), atomically: true, encoding: .utf8)

        let call = StepToolCall(name: "git_diff", argumentsJSON: "{}")
        let results = await runtime.executeAll(context: context, toolCalls: [call])

        XCTAssertFalse(results[0].isError)
        let out = results[0].outputJSON
        XCTAssertTrue(out.contains("untracked_files"), "result envelope should include untracked_files: \(out)")
        XCTAssertTrue(out.contains("NewCalculator.swift"), "untracked file should be surfaced: \(out)")
    }

    /// With `paths` scope, the untracked probe scopes to those same paths so the
    /// `untracked_files` field still reflects the caller's query. Untracked files
    /// under the scoped path must appear; untracked files outside must not.
    func testGitDiff_withPathsScope_scopesUntrackedProbe() async throws {
        try "seed".write(to: tempDir.appendingPathComponent("seed.txt"), atomically: true, encoding: .utf8)
        _ = try runGitCommand(["add", "seed.txt"])
        _ = try runGitCommand(["commit", "-m", "Initial"])

        let subdir = tempDir.appendingPathComponent("subdir")
        try FileManager.default.createDirectory(at: subdir, withIntermediateDirectories: true)
        try "inside".write(to: subdir.appendingPathComponent("InsideScope.swift"), atomically: true, encoding: .utf8)
        try "outside".write(to: tempDir.appendingPathComponent("OutsideScope.swift"), atomically: true, encoding: .utf8)

        let call = StepToolCall(name: "git_diff", argumentsJSON: "{\"paths\": [\"subdir\"]}")
        let results = await runtime.executeAll(context: context, toolCalls: [call])

        XCTAssertFalse(results[0].isError)
        let out = results[0].outputJSON
        XCTAssertTrue(out.contains("untracked_files"), "envelope must include untracked_files: \(out)")
        XCTAssertTrue(out.contains("InsideScope.swift"),
                      "untracked file under scoped path must be surfaced: \(out)")
        XCTAssertFalse(out.contains("OutsideScope.swift"),
                       "untracked file outside the scoped path must not leak: \(out)")
    }

    /// When `cached:true`, the user wants a staging-only view — untracked files would
    /// be confusing and double-counted. Skip the `ls-files --others` probe entirely.
    func testGitDiff_cached_omitsUntrackedListing() async throws {
        try "seed".write(to: tempDir.appendingPathComponent("seed.txt"), atomically: true, encoding: .utf8)
        _ = try runGitCommand(["add", "seed.txt"])
        _ = try runGitCommand(["commit", "-m", "Initial"])

        try "brand new".write(to: tempDir.appendingPathComponent("Untracked.swift"), atomically: true, encoding: .utf8)

        let call = StepToolCall(name: "git_diff", argumentsJSON: "{\"cached\": true}")
        let results = await runtime.executeAll(context: context, toolCalls: [call])

        XCTAssertFalse(results[0].isError)
        let out = results[0].outputJSON
        // Key shows up (empty array), but the untracked filename must NOT leak
        XCTAssertFalse(out.contains("Untracked.swift"), "cached diff must not list untracked files: \(out)")
    }

    func testGitDiff_stagedChanges() async throws {
        try "Original".write(to: tempDir.appendingPathComponent("staged.txt"), atomically: true, encoding: .utf8)
        _ = try runGitCommand(["add", "staged.txt"])
        _ = try runGitCommand(["commit", "-m", "Initial"])

        try "Modified".write(to: tempDir.appendingPathComponent("staged.txt"), atomically: true, encoding: .utf8)
        _ = try runGitCommand(["add", "staged.txt"])

        let call = StepToolCall(
            name: "git_diff",
            argumentsJSON: "{\"cached\": true}"
        )
        let results = await runtime.executeAll(context: context, toolCalls: [call])

        XCTAssertFalse(results[0].isError)
        XCTAssertTrue(results[0].outputJSON.contains("staged.txt"))
    }

    // MARK: - git_log Tests

    func testGitLog_showsCommitHistory() async throws {
        // Create some commits
        for i in 1...3 {
            try "Content \(i)".write(to: tempDir.appendingPathComponent("file\(i).txt"), atomically: true, encoding: .utf8)
            _ = try runGitCommand(["add", "file\(i).txt"])
            _ = try runGitCommand(["commit", "-m", "Commit \(i)"])
        }

        let call = StepToolCall(name: "git_log", argumentsJSON: "{}")
        let results = await runtime.executeAll(context: context, toolCalls: [call])

        XCTAssertFalse(results[0].isError)
        XCTAssertTrue(results[0].outputJSON.contains("Commit 1"))
        XCTAssertTrue(results[0].outputJSON.contains("Commit 2"))
        XCTAssertTrue(results[0].outputJSON.contains("Commit 3"))
    }

    func testGitLog_respectsLimit() async throws {
        for i in 1...5 {
            try "Content \(i)".write(to: tempDir.appendingPathComponent("file\(i).txt"), atomically: true, encoding: .utf8)
            _ = try runGitCommand(["add", "file\(i).txt"])
            _ = try runGitCommand(["commit", "-m", "Commit \(i)"])
        }

        let call = StepToolCall(
            name: "git_log",
            argumentsJSON: "{\"limit\": 2}"
        )
        let results = await runtime.executeAll(context: context, toolCalls: [call])

        XCTAssertFalse(results[0].isError)
        // Should only show 2 commits (most recent)
        let output = results[0].outputJSON
        XCTAssertTrue(output.contains("Commit 5"))
        XCTAssertTrue(output.contains("Commit 4"))
    }

    // MARK: - git_branch_list Tests

    func testGitBranchList_showsBranches() async throws {
        // Create initial commit
        try "Content".write(to: tempDir.appendingPathComponent("init.txt"), atomically: true, encoding: .utf8)
        _ = try runGitCommand(["add", "init.txt"])
        _ = try runGitCommand(["commit", "-m", "Initial"])

        // Create a new branch
        _ = try runGitCommand(["branch", "feature-branch"])

        let call = StepToolCall(name: "git_branch_list", argumentsJSON: "{}")
        let results = await runtime.executeAll(context: context, toolCalls: [call])

        XCTAssertFalse(results[0].isError)
        XCTAssertTrue(results[0].outputJSON.contains("feature-branch"))
    }

    // MARK: - git_checkout Tests

    func testGitCheckout_switchesBranch() async throws {
        // Create initial commit
        try "Content".write(to: tempDir.appendingPathComponent("init.txt"), atomically: true, encoding: .utf8)
        _ = try runGitCommand(["add", "init.txt"])
        _ = try runGitCommand(["commit", "-m", "Initial"])

        // Create and switch to new branch
        _ = try runGitCommand(["branch", "new-branch"])

        let call = StepToolCall(
            name: "git_checkout",
            argumentsJSON: "{\"branch\": \"new-branch\"}"
        )
        let results = await runtime.executeAll(context: context, toolCalls: [call])

        XCTAssertFalse(results[0].isError)

        // Verify branch was switched
        let branchOutput = try runGitCommand(["branch", "--show-current"])
        XCTAssertTrue(branchOutput.contains("new-branch"))
    }

    func testGitCheckout_createNewBranch() async throws {
        // Create initial commit
        try "Content".write(to: tempDir.appendingPathComponent("init.txt"), atomically: true, encoding: .utf8)
        _ = try runGitCommand(["add", "init.txt"])
        _ = try runGitCommand(["commit", "-m", "Initial"])

        let call = StepToolCall(
            name: "git_checkout",
            argumentsJSON: "{\"branch\": \"created-branch\", \"create\": true}"
        )
        let results = await runtime.executeAll(context: context, toolCalls: [call])

        XCTAssertFalse(results[0].isError)

        // Verify new branch was created and checked out
        let branchOutput = try runGitCommand(["branch", "--show-current"])
        XCTAssertTrue(branchOutput.contains("created-branch"))
    }

    // MARK: - git_stash Tests

    func testGitStash_stashesChanges() async throws {
        // Create initial commit
        try "Original".write(to: tempDir.appendingPathComponent("stash.txt"), atomically: true, encoding: .utf8)
        _ = try runGitCommand(["add", "stash.txt"])
        _ = try runGitCommand(["commit", "-m", "Initial"])

        // Make changes
        try "Modified".write(to: tempDir.appendingPathComponent("stash.txt"), atomically: true, encoding: .utf8)

        let call = StepToolCall(
            name: "git_stash",
            argumentsJSON: "{\"action\": \"push\"}"
        )
        let results = await runtime.executeAll(context: context, toolCalls: [call])

        XCTAssertFalse(results[0].isError)

        // Verify changes were stashed
        let content = try String(contentsOf: tempDir.appendingPathComponent("stash.txt"), encoding: .utf8)
        XCTAssertEqual(content, "Original")
    }

    func testGitStash_listStashes() async throws {
        // Create initial commit
        try "Original".write(to: tempDir.appendingPathComponent("stash.txt"), atomically: true, encoding: .utf8)
        _ = try runGitCommand(["add", "stash.txt"])
        _ = try runGitCommand(["commit", "-m", "Initial"])

        // Make and stash changes
        try "Modified".write(to: tempDir.appendingPathComponent("stash.txt"), atomically: true, encoding: .utf8)
        _ = try runGitCommand(["stash", "push", "-m", "Test stash"])

        let call = StepToolCall(
            name: "git_stash",
            argumentsJSON: "{\"action\": \"list\"}"
        )
        let results = await runtime.executeAll(context: context, toolCalls: [call])

        XCTAssertFalse(results[0].isError)
        XCTAssertTrue(results[0].outputJSON.contains("Test stash"))
    }

    // MARK: - git_branch Tests

    func testGitBranch_createsBranch() async throws {
        // Create initial commit
        try "Content".write(to: tempDir.appendingPathComponent("init.txt"), atomically: true, encoding: .utf8)
        _ = try runGitCommand(["add", "init.txt"])
        _ = try runGitCommand(["commit", "-m", "Initial"])

        let call = StepToolCall(
            name: "git_branch",
            argumentsJSON: "{\"name\": \"my-feature\", \"action\": \"create\"}"
        )
        let results = await runtime.executeAll(context: context, toolCalls: [call])

        XCTAssertFalse(results[0].isError)

        // Verify branch was created
        let branchOutput = try runGitCommand(["branch"])
        XCTAssertTrue(branchOutput.contains("my-feature"))
    }

    func testGitBranch_deletesBranch() async throws {
        // Create initial commit and branch
        try "Content".write(to: tempDir.appendingPathComponent("init.txt"), atomically: true, encoding: .utf8)
        _ = try runGitCommand(["add", "init.txt"])
        _ = try runGitCommand(["commit", "-m", "Initial"])
        _ = try runGitCommand(["branch", "to-delete"])

        let call = StepToolCall(
            name: "git_branch",
            argumentsJSON: "{\"name\": \"to-delete\", \"action\": \"delete\"}"
        )
        let results = await runtime.executeAll(context: context, toolCalls: [call])

        XCTAssertFalse(results[0].isError)

        // Verify branch was deleted
        let branchOutput = try runGitCommand(["branch"])
        XCTAssertFalse(branchOutput.contains("to-delete"))
    }

    // MARK: - Not-a-repository handling (regression EA190834)

    /// Regression: Software Engineer in run EA190834 called `git_add` on a non-git folder
    /// (Sandbox/faang has no `.git`). The raw `fatal: not a git repository` stderr was
    /// surfaced to the model with no actionable guidance, and the SWE gave up — never
    /// finished UI components. The classifier now returns a helpful message telling the
    /// model to skip git operations and continue with the task.
    func testGitErrorClassifier_isNotARepository_detectsCanonicalStderr() {
        XCTAssertTrue(GitErrorClassifier.isNotARepository(
            stderr: "fatal: not a git repository (or any of the parent directories): .git\n"
        ))
        XCTAssertFalse(GitErrorClassifier.isNotARepository(
            stderr: "fatal: pathspec 'foo' did not match any files\n"
        ))
        XCTAssertFalse(GitErrorClassifier.isNotARepository(stderr: ""))
    }

    /// Anchor check: a user commit message that legitimately contains the phrase
    /// "not a git repository" (e.g. a commit describing a bug fix) must not be
    /// misclassified. `git_commit` passes `stdout + stderr` through the
    /// classifier, so stdout leakage is the real risk.
    func testGitErrorClassifier_isNotARepository_ignoresPhraseInCommitMessage() {
        XCTAssertFalse(GitErrorClassifier.isNotARepository(
            stderr: "[main abc1234] fix: handle case when working dir is not a git repository\n"
        ))
        XCTAssertFalse(GitErrorClassifier.isNotARepository(
            stderr: "Updated README to explain that not a git repository errors are actionable.\n"
        ))
    }

    func testGitErrorClassifier_notARepositoryError_hasActionableGuidance() {
        let result = GitErrorClassifier.notARepositoryError(
            toolName: ToolNames.gitAdd,
            args: [:]
        )
        XCTAssertTrue(result.isError)
        let lower = result.outputJSON.lowercased()
        XCTAssertTrue(
            lower.contains("not a git repository") || lower.contains("skip git"),
            "Expected actionable guidance, got: \(result.outputJSON)"
        )
        XCTAssertTrue(
            lower.contains("continue") || lower.contains("submit"),
            "Expected encouragement to continue, got: \(result.outputJSON)"
        )
    }

    func testGitAdd_inNonRepoFolder_returnsActionableError() async throws {
        // Create a fresh non-git folder (don't init).
        let nonRepoDir = fileManager.temporaryDirectory
            .appendingPathComponent("nonrepo-\(UUID().uuidString)", isDirectory: true)
            .standardizedFileURL
        try fileManager.createDirectory(at: nonRepoDir, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: nonRepoDir) }

        let paths = NTMSPaths(workFolderRoot: nonRepoDir)
        try fileManager.createDirectory(at: paths.nanoteamsDir, withIntermediateDirectories: true)
        let (_, nonRepoRuntime) = ToolRegistry.defaultRegistry(
            workFolderRoot: nonRepoDir,
            toolCallsLogURL: paths.toolCallsJSONL(taskID: 0, runID: 0)
        )
        let nonRepoContext = ToolExecutionContext(
            workFolderRoot: nonRepoDir, taskID: 0, runID: 0, roleID: "test_role"
        )
        try "x".write(to: nonRepoDir.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)

        let call = StepToolCall(
            name: ToolNames.gitAdd,
            argumentsJSON: #"{"paths":["a.txt"]}"#
        )
        let results = await nonRepoRuntime.executeAll(context: nonRepoContext, toolCalls: [call])

        XCTAssertEqual(results.count, 1)
        XCTAssertTrue(results[0].isError)
        XCTAssertTrue(
            results[0].outputJSON.lowercased().contains("not a git repository"),
            "Expected actionable not-a-repo message, got: \(results[0].outputJSON)"
        )
        XCTAssertFalse(
            results[0].outputJSON.contains("fatal:"),
            "Should not surface raw git stderr to the model: \(results[0].outputJSON)"
        )
    }

    // MARK: - T18, T24 & T17c validation regressions

    func testGitDiff_negativeMaxLines_isInvalidArgsWithoutCrashing() async throws {
        try "v1\n".write(to: tempDir.appendingPathComponent("f.txt"), atomically: true, encoding: .utf8)
        _ = try runGitCommand(["add", "f.txt"])
        _ = try runGitCommand(["commit", "-m", "init"])
        try "v2\n".write(to: tempDir.appendingPathComponent("f.txt"), atomically: true, encoding: .utf8)

        // Through ToolRuntime (hits schema minimum: 0)
        let call = StepToolCall(name: ToolNames.gitDiff, argumentsJSON: #"{"max_lines":-1}"#)
        let runtimeResult = await runtime.executeAll(context: context, toolCalls: [call])
        XCTAssertTrue(runtimeResult[0].isError, runtimeResult[0].outputJSON)
        XCTAssertTrue(runtimeResult[0].outputJSON.contains("INVALID_ARGS"), runtimeResult[0].outputJSON)

        // Direct handler call (defensive guard prevents lines.prefix(-1) fatal trap)
        let direct = await GitDiffTool(
            workFolderRoot: tempDir,
            resolver: SandboxPathResolver(workFolderRoot: tempDir)
        ).handle(context: context, args: ["max_lines": -1])
        XCTAssertTrue(direct.isError, direct.outputJSON)
        XCTAssertTrue(direct.outputJSON.contains("INVALID_ARGS"), direct.outputJSON)

        // max_lines: 0 is valid and must not trap
        let zero = await GitDiffTool(
            workFolderRoot: tempDir,
            resolver: SandboxPathResolver(workFolderRoot: tempDir)
        ).handle(context: context, args: ["max_lines": 0])
        XCTAssertFalse(zero.isError, zero.outputJSON)
    }

    func testGitLog_nonPositiveMax_isInvalidArgs() async throws {
        try "v1\n".write(to: tempDir.appendingPathComponent("f.txt"), atomically: true, encoding: .utf8)
        _ = try runGitCommand(["add", "f.txt"])
        _ = try runGitCommand(["commit", "-m", "init"])

        for bad in [0, -3] {
            let call = StepToolCall(name: ToolNames.gitLog, argumentsJSON: "{\"max\":\(bad)}")
            let runtimeResult = await runtime.executeAll(context: context, toolCalls: [call])
            XCTAssertTrue(runtimeResult[0].isError, "max=\(bad): \(runtimeResult[0].outputJSON)")
            XCTAssertTrue(runtimeResult[0].outputJSON.contains("INVALID_ARGS"), runtimeResult[0].outputJSON)

            let direct = await GitLogTool(
                workFolderRoot: tempDir,
                resolver: SandboxPathResolver(workFolderRoot: tempDir)
            ).handle(context: context, args: ["max": bad])
            XCTAssertTrue(direct.isError, "direct max=\(bad): \(direct.outputJSON)")
            XCTAssertTrue(direct.outputJSON.contains("INVALID_ARGS"), direct.outputJSON)
        }
    }

    func testGitAdd_dotSlashOnCleanTree_succeedsWithWarning() async throws {
        try "v1\n".write(to: tempDir.appendingPathComponent("f.txt"), atomically: true, encoding: .utf8)
        _ = try runGitCommand(["add", "f.txt"])
        _ = try runGitCommand(["commit", "-m", "init"])

        let call = StepToolCall(name: ToolNames.gitAdd, argumentsJSON: #"{"paths":["./"]}"#)
        let results = await runtime.executeAll(context: context, toolCalls: [call])
        XCTAssertFalse(results[0].isError, "./ resolves to '.' and should report nothing to stage: \(results[0].outputJSON)")
        XCTAssertTrue(results[0].outputJSON.contains("Nothing to stage"), results[0].outputJSON)
    }

    func testGitStash_nullIncludeUntrackedOnList_succeeds_andNegativeIndexRefused() async throws {
        try "v1\n".write(to: tempDir.appendingPathComponent("f.txt"), atomically: true, encoding: .utf8)
        _ = try runGitCommand(["add", "f.txt"])
        _ = try runGitCommand(["commit", "-m", "init"])

        let listCall = StepToolCall(
            name: ToolNames.gitStash,
            argumentsJSON: #"{"action":"list","include_untracked":null}"#)
        let listResult = await runtime.executeAll(context: context, toolCalls: [listCall])
        XCTAssertFalse(listResult[0].isError, "JSON null include_untracked must count as absent: \(listResult[0].outputJSON)")

        let badIndexCall = StepToolCall(
            name: ToolNames.gitStash,
            argumentsJSON: #"{"action":"apply","index":-1}"#)
        let badIndexResult = await runtime.executeAll(context: context, toolCalls: [badIndexCall])
        XCTAssertTrue(badIndexResult[0].isError, "negative stash index must be refused: \(badIndexResult[0].outputJSON)")
        XCTAssertTrue(badIndexResult[0].outputJSON.contains("INVALID_ARGS"), badIndexResult[0].outputJSON)
    }
}
