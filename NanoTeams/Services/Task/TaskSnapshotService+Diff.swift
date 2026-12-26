import Foundation

/// `task_changes`: what changed in a round, between its start and its end (or the work tree).
extension TaskSnapshotService {

    func parseNullDelimitedTokens(data: Data) -> [String] {
        var tokens: [String] = []
        var start = data.startIndex
        for i in data.indices {
            if data[i] == 0 {
                if i > start {
                    let subData = data[start..<i]
                    tokens.append(String(decoding: subData, as: UTF8.self))
                } else {
                    tokens.append("")
                }
                start = data.index(after: i)
            }
        }
        if start < data.endIndex {
            let subData = data[start..<data.endIndex]
            let token = String(decoding: subData, as: UTF8.self)
            if !token.isEmpty {
                tokens.append(token)
            }
        }
        return tokens
    }

    /// What changed in a round, paginated per file: its start against its last end snapshot —
    /// or against the work tree while `roundIsOpen`, or when it has no end snapshot. `runID` /
    /// `round` default to the latest recorded. The caller says whether the round is still
    /// going (N7): an end snapshot is not the end of a round that went on after it.
    private struct ResolvedDiffRefs {
        let runID: Int
        let round: Int
        let startRef: String
        let endRef: String?
    }

    func diffChanges(
        workFolder: URL,
        folderID: String,
        taskID: Int,
        runID: Int?,
        round: Int?,
        roundIsOpen: Bool,
        page: Int?,
        pageSize: Int?,
        filePath: String?
    ) async throws -> TaskChangesResult {
        try await withFolderLock(workFolder: workFolder) { _ in
            let (requestedPage, limit) = try validateDiffArguments(
                filePath: filePath, page: page, pageSize: pageSize, taskID: taskID
            )
            let resolver = SandboxPathResolver(workFolderRoot: workFolder, home: home)
            if resolver.hidesRoot {
                throw ExternalAutovisorError(
                    TaskChangesRefusal.protectedWorkFolder(workFolder.path),
                    code: .permissionDenied,
                    next: ExternalNextCall.protectedFolder.hint(taskID: taskID)
                )
            }
            let gitDir = NTMSPaths(workFolderRoot: workFolder).snapshotsGitDir
            let refs = try await resolveDiffRefs(
                workFolder: workFolder, gitDir: gitDir, taskID: taskID,
                runID: runID, round: round, roundIsOpen: roundIsOpen
            )
            let (targetTreeOrRef, notTracked) = try await resolveDiffTargetAndNotTracked(
                workFolder: workFolder, gitDir: gitDir, resolver: resolver, taskID: taskID, refs: refs
            )
            let roundRepairs = await storeRepairs(
                startRef: refs.startRef, endRef: refs.endRef, workFolder: workFolder, gitDir: gitDir
            )
            let allFiles = try await loadDiffChangedFiles(
                workFolder: workFolder, gitDir: gitDir, startRef: refs.startRef, targetTreeOrRef: targetTreeOrRef
            )
            var filesToInspect = filterChangedFiles(allFiles, matching: filePath)
            let totalPages = max(1, Int(ceil(Double(filesToInspect.count) / Double(limit))))
            let pageDiffs = try await loadRequestedPageDiffs(
                for: &filesToInspect, requestedPage: requestedPage, totalPages: totalPages, limit: limit,
                from: refs.startRef, to: targetTreeOrRef, workFolder: workFolder, gitDir: gitDir
            )
            return TaskChangesResult(
                folder_id: folderID,
                task_id: taskID,
                round: refs.round,
                files: filesToInspect,
                diff: pageDiffs.map(\.text).joined(),
                page: requestedPage,
                total_pages: totalPages,
                has_more: requestedPage < totalPages,
                not_tracked: notTracked,
                store_repairs: roundRepairs,
                page_diffs: pageDiffs
            )
        }
    }

    private func validateDiffArguments(
        filePath: String?,
        page: Int?,
        pageSize: Int?,
        taskID: Int
    ) throws -> (page: Int, limit: Int) {
        if let filePath, TaskChangesRefusal.refuses(filePath: filePath) {
            throw ExternalAutovisorError(
                TaskChangesRefusal.invalidFilePath(filePath),
                code: .invalidArgs,
                next: ExternalNextCall.fixArgument.hint(after: ExternalAutovisorToolNames.taskChanges, taskID: taskID)
            )
        }
        let requestedPage = page ?? 1
        if requestedPage < 1 {
            throw ExternalAutovisorError(
                TaskChangesRefusal.invalidPage,
                code: .invalidArgs,
                next: ExternalNextCall.firstPage.hint(taskID: taskID)
            )
        }
        let limit = pageSize ?? 5
        if limit < 1 {
            throw ExternalAutovisorError(
                TaskChangesRefusal.invalidPageSize,
                code: .invalidArgs,
                next: ExternalNextCall.fixArgument.hint(after: ExternalAutovisorToolNames.taskChanges, taskID: taskID)
            )
        }
        return (requestedPage, limit)
    }

    private func resolveDiffRefs(
        workFolder: URL,
        gitDir: URL,
        taskID: Int,
        runID: Int?,
        round: Int?,
        roundIsOpen: Bool
    ) async throws -> ResolvedDiffRefs {
        guard fileManager.fileExists(atPath: gitDir.appendingPathComponent("HEAD").path) else {
            throw Self.noSnapshotsTaken(taskID: taskID, missingRoundStart: round)
        }
        let index = try await taskRefIndex(gitDir: gitDir, taskID: taskID, workFolder: workFolder)
        guard let targetRunID = runID ?? index.latestRunID,
              let actualRound = round ?? index.latestRound(ofRun: targetRunID)
        else {
            throw Self.noSnapshotsTaken(taskID: taskID, missingRoundStart: round)
        }
        let recorded = index.recordedPhases(run: targetRunID, round: actualRound)
        guard recorded.contains(.start) else {
            if round != nil {
                throw Self.roundDoesNotExist(round: actualRound, taskID: taskID)
            }
            throw Self.noSnapshotsTaken(taskID: taskID, missingRoundStart: actualRound)
        }
        let resolvedStartRef = Self.refName(taskID: taskID, runID: targetRunID, round: actualRound, phase: .start)
        let resolvedEndRef = roundIsOpen
            ? nil
            : await latestEndRef(
                taskID: taskID, runID: targetRunID, round: actualRound, recorded: recorded,
                workFolder: workFolder, gitDir: gitDir)
        return ResolvedDiffRefs(
            runID: targetRunID, round: actualRound, startRef: resolvedStartRef, endRef: resolvedEndRef
        )
    }

    private func resolveDiffTargetAndNotTracked(
        workFolder: URL,
        gitDir: URL,
        resolver: SandboxPathResolver,
        taskID: Int,
        refs: ResolvedDiffRefs
    ) async throws -> (target: String, notTracked: [NotTrackedPath]) {
        if let resolvedEndRef = refs.endRef {
            var notTracked = await discoverEmbeddedRepositories(in: workFolder).map {
                NotTrackedPath(path: $0, reason: NotTrackedPath.embeddedRepository)
            }
            notTracked += await readNotShown(endRef: resolvedEndRef, workFolder: workFolder, gitDir: gitDir)
                .map { NotTrackedPath(path: $0, reason: NotTrackedPath.hiddenByRoundRules) }
            return (resolvedEndRef, notTracked)
        }
        let roundRules = await loadRoundRules(
            taskID: taskID, runID: refs.runID, round: refs.round, workFolder: workFolder, gitDir: gitDir)
        let staged = try await stageTree(
            workFolder: workFolder, gitDir: gitDir, resolver: resolver,
            roundRules: roundRules, startRef: refs.startRef)
        let notTracked = staged.embeddedRepositories.map {
            NotTrackedPath(path: $0, reason: NotTrackedPath.embeddedRepository)
        } + staged.notShown.map { NotTrackedPath(path: $0, reason: NotTrackedPath.hiddenByRoundRules) }
        return (staged.tree, notTracked)
    }

    private func loadDiffChangedFiles(
        workFolder: URL,
        gitDir: URL,
        startRef: String,
        targetTreeOrRef: String
    ) async throws -> [ChangedFile] {
        let nameStatusArgs = [
            "--git-dir=\(gitDir.path)",
            "-c", "core.quotePath=false",
            "diff",
            "-M",
            "-z",
            "--name-status",
            startRef,
            targetTreeOrRef
        ]
        let nameStatusResult = try await runPrivateGit(nameStatusArgs, in: workFolder, gitDir: gitDir, isDiff: true)
        if nameStatusResult.exitCode != 0 {
            throw ExternalAutovisorError("Snapshot diff failed: \(nameStatusResult.stderr)", code: .commandFailed)
        }
        return parseNameStatusChangedFiles(data: nameStatusResult.stdoutData)
    }

    private func parseNameStatusChangedFiles(data: Data) -> [ChangedFile] {
        let tokens = parseNullDelimitedTokens(data: data)
        var allFiles: [ChangedFile] = []
        var tokenIndex = 0
        while tokenIndex < tokens.count {
            let statusCode = tokens[tokenIndex]
            tokenIndex += 1
            guard !statusCode.isEmpty else { continue }
            guard let parsed = consumeNameStatusEntry(statusCode: statusCode, tokens: tokens, at: &tokenIndex) else {
                break
            }
            allFiles.append(parsed)
        }
        return allFiles
    }

    private func consumeNameStatusEntry(
        statusCode: String,
        tokens: [String],
        at tokenIndex: inout Int
    ) -> ChangedFile? {
        if statusCode.hasPrefix("R") || statusCode.hasPrefix("C") {
            guard tokenIndex + 1 < tokens.count else { return nil }
            let oldPath = tokens[tokenIndex]
            let newPath = tokens[tokenIndex + 1]
            tokenIndex += 2
            let changeType = statusCode.hasPrefix("R") ? "renamed" : "copied"
            return ChangedFile(path: newPath, change_type: changeType, old_path: oldPath)
        }
        guard tokenIndex < tokens.count else { return nil }
        let path = tokens[tokenIndex]
        tokenIndex += 1
        return ChangedFile(path: path, change_type: Self.singlePathChangeType(for: statusCode))
    }

    private nonisolated static func singlePathChangeType(for statusCode: String) -> String {
        if statusCode.hasPrefix("A") { return "added" }
        if statusCode.hasPrefix("D") { return "deleted" }
        return "modified"
    }

    private func filterChangedFiles(_ files: [ChangedFile], matching filePath: String?) -> [ChangedFile] {
        guard let filePath else { return files }
        let matches: (String?) -> Bool = { name in
            guard let name else { return false }
            return name == filePath || MCPTextSanitizer.taggedName(name).text == filePath
        }
        return files.filter { matches($0.path) || matches($0.old_path) }
    }

    private func loadRequestedPageDiffs(
        for filesToInspect: inout [ChangedFile],
        requestedPage: Int,
        totalPages: Int,
        limit: Int,
        from startRef: String,
        to targetTreeOrRef: String,
        workFolder: URL,
        gitDir: URL
    ) async throws -> [PageFileDiff] {
        guard !filesToInspect.isEmpty && requestedPage <= totalPages else { return [] }
        let startIndex = (requestedPage - 1) * limit
        let endIndex = min(startIndex + limit, filesToInspect.count)
        let diffs = try await self.pageDiffs(
            Array(filesToInspect[startIndex..<endIndex]), from: startRef, to: targetTreeOrRef,
            workFolder: workFolder, gitDir: gitDir)
        for (offset, fileDiff) in diffs.enumerated() {
            if fileDiff.binary { filesToInspect[startIndex + offset].binary = true }
            if fileDiff.notUTF8 { filesToInspect[startIndex + offset].encoding = Self.notUTF8Encoding }
        }
        return diffs
    }

    /// No start snapshot for the round asked about (or none at all). `missingRoundStart` names
    /// the round for the caller, which may know why (`RunSnapshotFailure`); it is not on the wire.
    nonisolated static func noSnapshotsTaken(taskID: Int, missingRoundStart: Int?) -> ExternalAutovisorError {
        var error = ExternalAutovisorError(
            TaskChangesRefusal.snapshotsUnavailable(taskID: taskID),
            code: .snapshotsUnavailable,
            details: ["reason": "none_taken"],
            next: ExternalNextCall.passLog.hint(taskID: taskID)
        )
        error.missingRoundStart = missingRoundStart
        return error
    }

    nonisolated static func roundDoesNotExist(round: Int, taskID: Int) -> ExternalAutovisorError {
        var error = ExternalAutovisorError(
            TaskChangesRefusal.roundDoesNotExist(round: round, taskID: taskID),
            code: .invalidArgs,
            next: ExternalNextCall.currentRound.hint(taskID: taskID)
        )
        error.missingRoundStart = round
        return error
    }
}
