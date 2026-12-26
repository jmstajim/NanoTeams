import AppKit
import Foundation

/// No `fileName`, on purpose (wave 32): finalization consumes only the path + the
/// project-reference flag, and the display name lives on the panel-side
/// `StagedAttachment` — the copy here had zero readers.
struct TaskCreationStagedAttachment: Hashable {
    let projectRelativePath: String
    let isProjectReference: Bool
}

struct TaskCreationRequest: Hashable {
    let title: String
    let rawSupervisorTask: String
    let preferredTeamID: NTMSID?
    let clippedTexts: [String]
    let stagedAttachments: [TaskCreationStagedAttachment]
}

extension NTMSOrchestrator {

    /// Creates the task, finalizes its attachments and materializes its first run —
    /// then returns. The board is renderable at exactly that point, so the caller can
    /// open the chat immediately; the run's LAUNCH (agent-instruction and role-skill
    /// rescan, engine start) continues in a registered background task behind it.
    ///
    /// The boundary moved here because the previous one was wrong by construction:
    /// this method used to `await startRun`, so the chat stayed closed for the whole
    /// prompt warm-up — a recursive walk of the work folder for CLAUDE.md-class files
    /// plus a scan of every installed skill — none of which the first frame needs.
    /// Both scans run off the MainActor, which is why the UI never froze and the
    /// symptom was only ever "the chat opens late".
    ///
    /// Callers that need the run to have actually STARTED — tests, headless runs —
    /// join `runStartTask(for:)`. Concurrency is unchanged: the launch keeps holding
    /// the run-start claim, so a competing `startRun` is refused for its whole
    /// duration exactly as before.
    ///
    /// The create-and-start belongs to the folder described when it began (after the bootstrap,
    /// for a first launch): the create asks that lifecycle (`createTask(…, within:)`), and so do
    /// the steps after the attachments write, which suspends. A folder transition that began
    /// inside that write leaves the task created where the person asked for it and NOT started —
    /// no switch, no claim, no run — and the person is told: switching then would promote the
    /// next folder's task of the same id, and the start would run there.
    @discardableResult
    func createPreparedTaskAndStart(request: TaskCreationRequest) async -> Int? {
        if workFolderURL == nil {
            await bootstrapDefaultStorageIfNeeded()
        }
        let lifecycle = currentFolderLifecycle
        guard let workFolderRoot = workFolderURL else { return nil }
        let trimmedTask = request.rawSupervisorTask.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedTitle = Self.resolvedPreparedTaskTitle(request.title, fallbackBrief: trimmedTask)
        guard !trimmedTitle.isEmpty else { return nil }
        let normalizedClips = request.clippedTexts
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard let newTaskID = await createPreparedTaskRecord(
            title: trimmedTitle, supervisorTask: trimmedTask,
            preferredTeamID: request.preferredTeamID, within: lifecycle
        ) else { return nil }
        #if DEBUG
        SubmitLatencyProbe.mark("createTask")
        #endif
        guard await finalizePreparedTaskAttachments(
            taskID: newTaskID, workFolderRoot: workFolderRoot,
            stagedAttachments: request.stagedAttachments,
            normalizedClips: normalizedClips, within: lifecycle
        ) else { return nil }
        #if DEBUG
        SubmitLatencyProbe.mark("attachments")
        #endif
        guard isCurrentFolderLifecycle(lifecycle) else {
            lastErrorMessage = Self.createdNotStartedFolderChangedMessage
            return nil
        }
        await switchTask(to: newTaskID)
        guard isCurrentFolderLifecycle(lifecycle) else {
            lastErrorMessage = Self.createdNotStartedFolderChangedMessage
            return nil
        }
        if let claim = claimRunStart(taskID: newTaskID) {
            await materializeRun(taskID: newTaskID)
            spawnBackgroundRunLaunch(taskID: newTaskID, claim: claim)
        }
        return newTaskID
    }

    private nonisolated static func resolvedPreparedTaskTitle(
        _ rawTitle: String,
        fallbackBrief: String
    ) -> String {
        let trimmed = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        let firstLine = fallbackBrief.components(separatedBy: .newlines).first ?? fallbackBrief
        let truncated = firstLine.prefix(60)
        return truncated.count < firstLine.count ? String(truncated) + "…" : String(truncated)
    }

    private func createPreparedTaskRecord(
        title: String,
        supervisorTask: String,
        preferredTeamID: NTMSID?,
        within lifecycle: WorkFolderLifecycle
    ) async -> Int? {
        switch await createTask(
            title: title,
            supervisorTask: supervisorTask,
            preferredTeamID: preferredTeamID,
            within: lifecycle
        ) {
        case .created(let created):
            return created
        case .folderChanged:
            lastErrorMessage = Self.createTaskFolderChangedMessage
            return nil
        case .notCreated:
            return nil
        }
    }

    private func finalizePreparedTaskAttachments(
        taskID: Int,
        workFolderRoot: URL,
        stagedAttachments: [TaskCreationStagedAttachment],
        normalizedClips: [String],
        within lifecycle: WorkFolderLifecycle
    ) async -> Bool {
        do {
            let finalAttachmentPaths = try repository.finalizeAttachments(
                at: workFolderRoot,
                taskID: taskID,
                stagedEntries: stagedAttachments.map {
                    (path: $0.projectRelativePath, isProjectReference: $0.isProjectReference)
                }
            )
            await mutateTask(taskID: taskID) { task in
                task.clippedTexts = [Clip].minting(normalizedClips)
                task.attachmentPaths = finalAttachmentPaths
            }
            return true
        } catch {
            let removal = await removeTask(taskID, within: lifecycle, by: .person)
            lastErrorMessage = removal == .folderChanged
                ? Self.createdNotStartedFolderChangedMessage : error.localizedDescription
            return false
        }
    }

    /// What the person is told when the work folder changed while their new task's attachments
    /// were written: the task exists, in the folder they created it in, and was not started.
    static let createdNotStartedFolderChangedMessage =
        "The task was created in the previous work folder but not started: the work folder changed while it was being created."

    func makeInProjectStagedAttachment(url: URL, workFolderRoot: URL) -> Result<StagedAttachment, Error>? {
        let standardized = url.standardizedFileURL
        let paths = NTMSPaths(workFolderRoot: workFolderRoot)
        guard SandboxPathResolver.isWithin(candidate: standardized, container: workFolderRoot),
              !SandboxPathResolver.isWithin(candidate: standardized, container: paths.nanoteamsDir),
              fileManager.fileExists(atPath: standardized.path)
        else { return nil }
        let relativePath = paths.relativePathFromProjectRoot(for: standardized)
        return Result {
            try StagedAttachment(url: standardized, stagedRelativePath: relativePath, isProjectReference: true)
        }
    }

    func stageAttachment(url: URL, draftID: UUID) -> StagedAttachment? {
        guard let workFolderRoot = workFolderURL else {
            lastErrorMessage = "No project folder available for staging attachments."
            return nil
        }

        // In-project file (outside .nanoteams/)? Store reference directly — no copy needed.
        if let referenceResult = makeInProjectStagedAttachment(url: url, workFolderRoot: workFolderRoot) {
            switch referenceResult {
            case .success(let attachment):
                return attachment
            case .failure(let error):
                lastErrorMessage = error.localizedDescription
                return nil
            }
        }

        do {
            let relativePath = try repository.stageAttachment(
                at: workFolderRoot,
                draftID: draftID,
                sourceURL: url
            )
            let stagedURL = workFolderRoot
                .appendingPathComponent(relativePath, isDirectory: false)
                .standardizedFileURL
            return try StagedAttachment(url: stagedURL, stagedRelativePath: relativePath)
        } catch {
            lastErrorMessage = error.localizedDescription
            return nil
        }
    }

    func removeStagedAttachment(_ attachment: StagedAttachment) {
        guard !attachment.isProjectReference else { return }
        guard let workFolderRoot = workFolderURL else {
            lastErrorMessage = "No project folder available."
            return
        }
        do {
            try repository.removeStagedItem(
                at: workFolderRoot,
                relativePath: attachment.stagedRelativePath
            )
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    func discardStagedDraft(draftID: UUID) {
        guard let workFolderRoot = workFolderURL else {
            lastErrorMessage = "No project folder available."
            return
        }
        do {
            try repository.cleanupStagedDraft(at: workFolderRoot, draftID: draftID)
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    /// Convenience: builds a `TaskCreationRequest` from form fields, creates the task, starts it,
    /// and cleans up the draft. Returns the new task ID on success.
    @discardableResult
    func submitQuickCaptureForm(
        title: String,
        supervisorTask: String,
        teamID: NTMSID?,
        clippedTexts: [String],
        attachments: [StagedAttachment],
        draftID: UUID
    ) async -> Int? {
        let request = TaskCreationRequest(
            title: title,
            rawSupervisorTask: supervisorTask,
            preferredTeamID: teamID,
            clippedTexts: clippedTexts,
            stagedAttachments: attachments.map {
                TaskCreationStagedAttachment(
                    projectRelativePath: $0.stagedRelativePath,
                    isProjectReference: $0.isProjectReference
                )
            }
        )
        guard let taskID = await createPreparedTaskAndStart(request: request) else { return nil }
        discardStagedDraft(draftID: draftID)
        return taskID
    }

    func revealTaskAttachments(_ task: NTMSTask) {
        guard let workFolderRoot = workFolderURL else {
            lastErrorMessage = "No project folder available."
            return
        }
        let urls = task.attachmentPaths.map {
            workFolderRoot.appendingPathComponent($0, isDirectory: false)
        }
        guard !urls.isEmpty else { return }
        if let revealInFileViewer {
            revealInFileViewer(urls)
        } else {
            NSWorkspace.shared.activateFileViewerSelecting(urls)
        }
    }
}
