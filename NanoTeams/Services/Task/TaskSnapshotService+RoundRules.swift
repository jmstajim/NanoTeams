import Foundation

/// A round staged under the rules it STARTED under (`SnapshotIgnoreRules` says why).
///
/// git stages under the `.gitignore` files on disk, and nothing makes it read other ones. So
/// a snapshot stages as git does, with the round's `info/exclude` written back, and then — only
/// when the `.gitignore` files moved — corrects the difference by asking git itself, through
/// `check-ignore` over a scratch work tree that holds the round's `.gitignore` files and nothing
/// else: what the moved rules hide and the round's did not is added with `-f`, what a removed
/// rule exposed and the round's ignore is taken out again.
///
/// «Added with `-f`» has a price, and the role sets it: the ordinary first round of a project
/// writes `.gitignore` with `node_modules/` and runs `npm install`, and forcing that in put tens
/// of thousands of files into the private repository and onto the `task_changes` pages (review
/// of 2026-11-12). The point of reading a round by its start rules is that a role cannot HIDE
/// its files from the agent — not that their content reaches a snapshot at any cost. So a
/// directory new in the round that the moved rules hide is reported, not read; single files are
/// staged up to `RoundHiddenStagingLimit`; and what the round's start held is always restored,
/// whatever its size, because leaving it out reads as a deletion (N18).
extension TaskSnapshotService {

    // MARK: - The record

    func storeRoundRules(
        _ rules: SnapshotIgnoreRules, taskID: Int, runID: Int, round: Int, workFolder: URL, gitDir: URL
    ) async throws {
        let scratch = gitDir.appendingPathComponent("nanoteams-rules-\(UUID().uuidString).json")
        defer { try? fileManager.removeItem(at: scratch) }
        try JSONEncoder().encode(rules).write(to: scratch, options: .atomic)
        let hashResult = try await runPrivateGit(
            ["--git-dir=\(gitDir.path)", "hash-object", "-w", "--no-filters", scratch.path],
            in: workFolder, gitDir: gitDir)
        guard hashResult.exitCode == 0 else {
            throw ExternalAutovisorError("Snapshot rules hash-object failed: \(hashResult.stderr)", code: .commandFailed)
        }
        let sha = hashResult.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        let refResult = try await runPrivateGit(
            ["--git-dir=\(gitDir.path)", "update-ref",
             SnapshotIgnoreRules.refName(taskID: taskID, runID: runID, round: round), sha],
            in: workFolder, gitDir: gitDir)
        guard refResult.exitCode == 0 else {
            throw ExternalAutovisorError("Snapshot rules update-ref failed: \(refResult.stderr)", code: .commandFailed)
        }
    }

    /// The rules a round started under, or `nil` for a round recorded before they were kept.
    func loadRoundRules(taskID: Int, runID: Int, round: Int, workFolder: URL, gitDir: URL) async -> SnapshotIgnoreRules? {
        let ref = SnapshotIgnoreRules.refName(taskID: taskID, runID: runID, round: round)
        guard let result = try? await runPrivateGit(
                  ["--git-dir=\(gitDir.path)", "cat-file", "blob", ref], in: workFolder, gitDir: gitDir),
            result.exitCode == 0
        else { return nil }
        return try? JSONDecoder().decode(SnapshotIgnoreRules.self, from: result.stdoutData)
    }

    func deleteRoundRules(taskID: Int, workFolder: URL, gitDir: URL) async {
        guard let result = try? await runPrivateGit(
            ["--git-dir=\(gitDir.path)", "for-each-ref", "--format=%(refname)",
             SnapshotIgnoreRules.refPrefix(taskID: taskID)],
            in: workFolder, gitDir: gitDir)
        else { return }
        for ref in result.stdout.split(separator: "\n").map(String.init) where !ref.isEmpty {
            _ = try? await runPrivateGit(
                ["--git-dir=\(gitDir.path)", "update-ref", "-d", ref], in: workFolder, gitDir: gitDir)
        }
    }

    // MARK: - Files a snapshot could not show

    /// The commit-message line an end snapshot keeps its not-shown files in, so a later
    /// `task_changes` of that round reports them as the live diff did.
    nonisolated static let notShownTrailer = "Not-Shown: "

    nonisolated static func base64TrailerLine(prefix: String, items: [String]) -> String? {
        guard !items.isEmpty, let json = try? JSONEncoder().encode(items) else { return nil }
        return prefix + json.base64EncodedString()
    }

    nonisolated static func notShownTrailerLine(_ paths: [String]) -> String? {
        base64TrailerLine(prefix: notShownTrailer, items: paths)
    }

    func readNotShown(endRef: String, workFolder: URL, gitDir: URL) async -> [String] {
        guard let result = try? await runPrivateGit(
                  ["--git-dir=\(gitDir.path)", "cat-file", "commit", endRef], in: workFolder, gitDir: gitDir),
            result.exitCode == 0
        else { return [] }
        for line in result.stdout.split(separator: "\n") where line.hasPrefix(Self.notShownTrailer) {
            let encoded = String(line.dropFirst(Self.notShownTrailer.count))
            if let data = Data(base64Encoded: encoded),
               let paths = try? JSONDecoder().decode([String].self, from: data) {
                return paths
            }
        }
        return []
    }

    // MARK: - The correction

    /// Brings the private index from "staged under the rules on disk" to "staged under the
    /// round's rules". Returns what the round's rules show and the snapshot does not: the files
    /// that could not be staged, the files past `RoundHiddenStagingLimit`, and every directory
    /// new in the round that the moved rules hide (with a trailing `/`, never read).
    func restoreRoundRules(
        _ rules: SnapshotIgnoreRules,
        workFolder: URL,
        gitDir: URL,
        resolver: SandboxPathResolver,
        exclusions: [String],
        embedded: Set<String>,
        startRef: String?
    ) async throws -> [String] {
        let scratchTree = try makeRoundRulesScratchTree(for: rules)
        defer { try? fileManager.removeItem(at: scratchTree) }
        let level = try await listPermittedHiddenEntries(
            gitDir: gitDir, workFolder: workFolder,
            resolver: resolver, exclusions: exclusions, embedded: embedded
        )
        let start = try await startTreeEntries(
            startRef, under: level, workFolder: workFolder, gitDir: gitDir)
        let walked = try await walkRevealedRoundEntries(
            startingAt: level, start: start, scratchTree: scratchTree,
            workFolder: workFolder, gitDir: gitDir, resolver: resolver, embedded: embedded
        )
        let plan = Self.planRoundHiddenStaging(
            walked.fresh.map { ($0, fileSize(workFolder.appendingPathComponent($0))) }, limit: .standard)
        let failed = try await forceAdd(walked.restored + plan.stage, workFolder: workFolder, gitDir: gitDir)
        let notShown = Set(
            walked.unreadDirectories + Self.listedSkippedPaths(plan.skipped, limit: .standard) + failed
        ).sorted()
        try await unstageExposedRoundEntries(
            startRef: startRef, scratchTree: scratchTree, workFolder: workFolder, gitDir: gitDir
        )
        return notShown
    }

    private func makeRoundRulesScratchTree(for rules: SnapshotIgnoreRules) throws -> URL {
        let scratchTree = fileManager.temporaryDirectory
            .appendingPathComponent("nanoteams-round-rules-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: scratchTree, withIntermediateDirectories: true)
        for (relative, content) in rules.ignoreFiles {
            let url = scratchTree.appendingPathComponent(relative)
            try fileManager.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try content.write(to: url)
        }
        return scratchTree
    }

    private func listPermittedHiddenEntries(
        gitDir: URL,
        workFolder: URL,
        resolver: SandboxPathResolver,
        exclusions: [String],
        embedded: Set<String>
    ) async throws -> [String] {
        var listArgs = [
            "--git-dir=\(gitDir.path)", "--work-tree=\(workFolder.path)",
            "ls-files", "-o", "-i", "--exclude-standard", "--directory", "--no-empty-directory", "-z"
        ]
        if !exclusions.isEmpty {
            listArgs.append("--")
            listArgs.append(contentsOf: exclusions)
        }
        let listResult = try await runPrivateGit(listArgs, in: workFolder, gitDir: gitDir)
        guard listResult.exitCode == 0 else {
            throw ExternalAutovisorError("Snapshot ls-files failed: \(listResult.stderr)", code: .commandFailed)
        }
        return parseNullDelimitedTokens(data: listResult.stdoutData).filter { entry in
            guard !entry.isEmpty else { return false }
            let path = entry.hasSuffix("/") ? String(entry.dropLast()) : entry
            return !embedded.contains(path)
                && resolver.permits(canonicalPath: resolver.canonicalRoot + "/" + path)
        }
    }

    private func walkRevealedRoundEntries(
        startingAt initialLevel: [String],
        start: (files: Set<String>, directories: Set<String>),
        scratchTree: URL,
        workFolder: URL,
        gitDir: URL,
        resolver: SandboxPathResolver,
        embedded: Set<String>
    ) async throws -> (restored: [String], fresh: [String], unreadDirectories: [String]) {
        var level = initialLevel
        var restored: [String] = []
        var fresh: [String] = []
        var unreadDirectories: [String] = []
        while !level.isEmpty {
            let ignored = try await ignoredPaths(level, workTree: scratchTree, gitDir: gitDir)
            var next: [String] = []
            for entry in level where !ignored.contains(entry) {
                if entry.hasSuffix("/") {
                    let directory = String(entry.dropLast())
                    guard start.directories.contains(directory) else {
                        unreadDirectories.append(entry)
                        continue
                    }
                    next.append(contentsOf: children(
                        ofDirectory: directory, in: workFolder, resolver: resolver, embedded: embedded))
                } else if start.files.contains(entry) {
                    restored.append(entry)
                } else {
                    fresh.append(entry)
                }
            }
            level = next
        }
        return (restored, fresh, unreadDirectories)
    }

    private func unstageExposedRoundEntries(
        startRef: String?,
        scratchTree: URL,
        workFolder: URL,
        gitDir: URL
    ) async throws {
        guard let startRef else { return }
        let addedResult = try await runPrivateGit(
            ["--git-dir=\(gitDir.path)", "--work-tree=\(workFolder.path)",
             "diff-index", "--cached", "--name-only", "--no-renames", "--diff-filter=A", "-z", startRef],
            in: workFolder, gitDir: gitDir)
        guard addedResult.exitCode == 0 else { return }
        let added = parseNullDelimitedTokens(data: addedResult.stdoutData).filter { !$0.isEmpty }
        let exposed = try await ignoredPaths(added, workTree: scratchTree, gitDir: gitDir)
        guard !exposed.isEmpty else { return }
        try await runPathListCommand(
            ["rm", "--cached", "-f", "-q", "--ignore-unmatch"], paths: exposed.sorted(),
            workFolder: workFolder, gitDir: gitDir)
    }

    // MARK: - The start tree and the file sizes the limit reads

    /// The files and directories the round's start tree holds at or under `entries` (as
    /// `ls-files` names them, a directory with a trailing `/`), and their ancestor directories.
    /// Empty without a start — every entry is then new in the round.
    private func startTreeEntries(
        _ startRef: String?, under entries: [String], workFolder: URL, gitDir: URL
    ) async throws -> (files: Set<String>, directories: Set<String>) {
        guard let startRef, !entries.isEmpty else { return ([], []) }
        var files = Set<String>()
        var directories = Set<String>()
        let paths = entries.map { $0.hasSuffix("/") ? String($0.dropLast()) : $0 }
        for batch in Self.argumentBatches(paths) {
            let result = try await runPrivateGit(
                ["--git-dir=\(gitDir.path)", "--literal-pathspecs", "ls-tree", "-r", "-t", "-z", startRef, "--"]
                    + batch,
                in: workFolder, gitDir: gitDir)
            guard result.exitCode == 0 else {
                throw ExternalAutovisorError("Snapshot ls-tree failed: \(result.stderr)", code: .commandFailed)
            }
            // `<mode> SP <type> SP <object> TAB <path>`, NUL-terminated.
            for record in parseNullDelimitedTokens(data: result.stdoutData) {
                guard let tab = record.firstIndex(of: "\t") else { continue }
                let path = String(record[record.index(after: tab)...])
                if record[..<tab].split(separator: " ").dropFirst().first == "tree" {
                    directories.insert(path)
                } else {
                    files.insert(path)
                }
            }
        }
        return (files, directories)
    }

    /// The size of a file, a symlink counted as itself; 0 for what is gone — staging skips it.
    private func fileSize(_ url: URL) -> Int {
        ((try? fileManager.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.intValue ?? 0
    }

    /// The entries of one directory as `ls-files` names them — files bare, directories with a
    /// trailing `/` — leaving out what git never stages (`.git`, sockets) and what a snapshot
    /// never stages (an embedded repository, a hidden location).
    private func children(
        ofDirectory relative: String, in workFolder: URL, resolver: SandboxPathResolver, embedded: Set<String>
    ) -> [String] {
        let directory = workFolder.appendingPathComponent(relative, isDirectory: true)
        let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]
        guard let entries = try? fileManager.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: keys, options: [])
        else { return [] }
        let keySet = Set(keys)
        return entries.compactMap {
            classifiedChildEntry($0, relative: relative, keySet: keySet, resolver: resolver, embedded: embedded)
        }
    }

    private func classifiedChildEntry(
        _ entry: URL,
        relative: String,
        keySet: Set<URLResourceKey>,
        resolver: SandboxPathResolver,
        embedded: Set<String>
    ) -> String? {
        let name = entry.lastPathComponent
        guard name != ".git" else { return nil }
        let path = relative.isEmpty ? name : relative + "/" + name
        guard resolver.permits(canonicalPath: resolver.canonicalRoot + "/" + path) else { return nil }
        let values = try? entry.resourceValues(forKeys: keySet)
        if values?.isSymbolicLink == true || values?.isRegularFile == true { return path }
        guard values?.isDirectory == true,
              !embedded.contains(path),
              !fileManager.fileExists(atPath: entry.appendingPathComponent(".git").path)
        else { return nil }
        return path + "/"
    }

    /// Which of `paths` git's own matcher ignores in `workTree` — its `.gitignore` files, the
    /// store's `info/exclude` (written already) and the person's global file. Over the round's
    /// scratch tree that is the round's rules; over the work folder, the rules `add -A` reads.
    func ignoredPaths(
        _ paths: [String], workTree: URL, gitDir: URL
    ) async throws -> Set<String> {
        var ignored = Set<String>()
        for batch in Self.argumentBatches(paths) {
            // `./` keeps a name that starts with `:` from reading as pathspec magic.
            let args = [
                "--git-dir=\(gitDir.path)", "--work-tree=\(workTree.path)",
                "-c", "core.quotePath=false", "check-ignore", "--no-index", "--"
            ] + batch.map { "./" + $0 }
            let result = try await runPrivateGit(args, in: workTree, gitDir: gitDir)
            guard result.exitCode == 0 || result.exitCode == 1 else {
                throw ExternalAutovisorError("Snapshot check-ignore failed: \(result.stderr)", code: .commandFailed)
            }
            for line in result.stdoutData.split(separator: UInt8(ascii: "\n")) {
                var path = Self.unquotedGitPath(Data(line))
                if path.hasPrefix("./") { path.removeFirst(2) }
                ignored.insert(path)
            }
        }
        return ignored
    }

    /// `git add -f` of every path, and — when the batch fails — of each one alone. Returns the
    /// paths that exist and still could not be staged.
    private func forceAdd(_ paths: [String], workFolder: URL, gitDir: URL) async throws -> [String] {
        guard !paths.isEmpty else { return [] }
        do {
            try await runPathListCommand(["add", "-f"], paths: paths, workFolder: workFolder, gitDir: gitDir)
            return []
        } catch {
            var notShown: [String] = []
            for path in paths {
                guard (try? fileManager.attributesOfItem(
                    atPath: workFolder.appendingPathComponent(path).path)) != nil
                else { continue }   // gone since it was listed: nothing to show
                do {
                    try await runPathListCommand(["add", "-f"], paths: [path], workFolder: workFolder, gitDir: gitDir)
                } catch {
                    notShown.append(path)
                }
            }
            return notShown
        }
    }

    /// Runs a git command over a NUL-separated pathspec file of literal paths.
    private func runPathListCommand(
        _ command: [String], paths: [String], workFolder: URL, gitDir: URL
    ) async throws {
        let list = gitDir.appendingPathComponent("nanoteams-paths-\(UUID().uuidString)")
        defer { try? fileManager.removeItem(at: list) }
        var data = Data()
        for path in paths {
            data.append(Data(path.utf8))
            data.append(0)
        }
        try data.write(to: list, options: .atomic)
        let args = ["--git-dir=\(gitDir.path)", "--work-tree=\(workFolder.path)", "--literal-pathspecs"]
            + command + ["--pathspec-from-file=\(list.path)", "--pathspec-file-nul"]
        let result = try await runPrivateGit(args, in: workFolder, gitDir: gitDir)
        guard result.exitCode == 0 else {
            throw ExternalAutovisorError("Snapshot \(command.first ?? "git") failed: \(result.stderr)", code: .commandFailed)
        }
    }

    // MARK: - Helpers

    /// Path lists cut to stay well under the argument limit.
    nonisolated static func argumentBatches(_ paths: [String], maxBytes: Int = 128 * 1024) -> [[String]] {
        var batches: [[String]] = []
        var current: [String] = []
        var bytes = 0
        for path in paths {
            let size = path.utf8.count + 3
            if !current.isEmpty && bytes + size > maxBytes {
                batches.append(current)
                current = []
                bytes = 0
            }
            current.append(path)
            bytes += size
        }
        if !current.isEmpty { batches.append(current) }
        return batches
    }

    /// A path as git prints it outside `-z`: bare, or C-quoted (`"a\"b"`, `\n`, `\t`, octal)
    /// when it holds a quote, a backslash or a control character.
    private nonisolated static let singleByteGitEscapes: [UInt8: UInt8] = [
        UInt8(ascii: "a"): 0x07,
        UInt8(ascii: "b"): 0x08,
        UInt8(ascii: "t"): 0x09,
        UInt8(ascii: "n"): 0x0A,
        UInt8(ascii: "v"): 0x0B,
        UInt8(ascii: "f"): 0x0C,
        UInt8(ascii: "r"): 0x0D,
    ]

    nonisolated static func unquotedGitPath(_ line: Data) -> String {
        let bytes = [UInt8](line)
        guard bytes.count >= 2, bytes.first == UInt8(ascii: "\""), bytes.last == UInt8(ascii: "\"") else {
            return String(decoding: bytes, as: UTF8.self)
        }
        var out: [UInt8] = []
        var index = 1
        let end = bytes.count - 1
        while index < end {
            let byte = bytes[index]
            guard byte == UInt8(ascii: "\\"), index + 1 < end else {
                out.append(byte)
                index += 1
                continue
            }
            let (decoded, consumed) = decodeGitEscape(bytes: bytes, afterBackslashAt: index, end: end)
            out.append(decoded)
            index += consumed
        }
        return String(decoding: out, as: UTF8.self)
    }

    private nonisolated static func decodeGitEscape(
        bytes: [UInt8],
        afterBackslashAt index: Int,
        end: Int
    ) -> (byte: UInt8, consumed: Int) {
        let next = bytes[index + 1]
        if let mapped = singleByteGitEscapes[next] { return (mapped, 2) }
        guard (UInt8(ascii: "0")...UInt8(ascii: "7")).contains(next) else { return (next, 2) }
        var value = 0
        var digits = 0
        while digits < 3, index + 1 + digits < end,
              (UInt8(ascii: "0")...UInt8(ascii: "7")).contains(bytes[index + 1 + digits]) {
            value = value * 8 + Int(bytes[index + 1 + digits] - UInt8(ascii: "0"))
            digits += 1
        }
        return (UInt8(truncatingIfNeeded: value), 1 + digits)
    }
}
