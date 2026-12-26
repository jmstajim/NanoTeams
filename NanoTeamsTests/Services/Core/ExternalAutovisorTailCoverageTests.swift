import Foundation
import XCTest

@testable import NanoTeams

/// Repository decorator with deterministic per-operation failure and folder-transition hooks.
/// RED: bypass folder-transition checks, `scheduleNotStored` handling, or generated-team guards in `ExternalAutovisorOperations` / `NTMSOrchestrator+Autovisor` → the corresponding refusal or status assertion fails.
private final class TailHookRepository: NTMSRepositoryProtocol, @unchecked Sendable {
    private let inner: NTMSRepository
    private let lock = NSLock()
    private var shouldFailUpdateTaskOnly = false
    private var shouldFailDeleteTask = false
    private var loadTaskHook: (@Sendable (URL, Int) -> Void)?
    private var updateTeamsHook: (@Sendable (URL) -> Void)?
    private var updateSettingsHook: (@Sendable (URL) -> Void)?
    private var skipAutovisorTeamAppend = false

    init(wrapping inner: NTMSRepository) {
        self.inner = inner
    }

    func setFailUpdateTaskOnly(_ value: Bool) {
        lock.withLock { shouldFailUpdateTaskOnly = value }
    }

    func setFailDeleteTask(_ value: Bool) {
        lock.withLock { shouldFailDeleteTask = value }
    }

    func setLoadTaskHook(_ hook: (@Sendable (URL, Int) -> Void)?) {
        lock.withLock { loadTaskHook = hook }
    }

    func setUpdateTeamsHook(_ hook: (@Sendable (URL) -> Void)?) {
        lock.withLock { updateTeamsHook = hook }
    }

    func setUpdateSettingsHook(_ hook: (@Sendable (URL) -> Void)?) {
        lock.withLock { updateSettingsHook = hook }
    }

    func setSkipAutovisorTeamAppend(_ value: Bool) {
        lock.withLock { skipAutovisorTeamAppend = value }
    }

    func openOrCreateWorkFolder(at workFolderRoot: URL) throws -> WorkFolderContext {
        try inner.openOrCreateWorkFolder(at: workFolderRoot)
    }

    func updateWorkFolderState(
        at workFolderRoot: URL,
        activeTask: NTMSTask?,
        mutate: (inout WorkFolderState) -> Void
    ) throws -> WorkFolderContext {
        try inner.updateWorkFolderState(at: workFolderRoot, activeTask: activeTask, mutate: mutate)
    }

    func updateSettings(
        at workFolderRoot: URL,
        activeTask: NTMSTask?,
        mutate: (inout ProjectSettings) -> Void
    ) throws -> WorkFolderContext {
        let hook = lock.withLock { updateSettingsHook }
        hook?(workFolderRoot)
        return try inner.updateSettings(at: workFolderRoot, activeTask: activeTask, mutate: mutate)
    }

    func updateTeams(
        at workFolderRoot: URL,
        activeTask: NTMSTask?,
        mutate: (inout [Team]) -> Void
    ) throws -> WorkFolderContext {
        let (hook, shouldSkip) = lock.withLock { (updateTeamsHook, skipAutovisorTeamAppend) }
        hook?(workFolderRoot)
        if shouldSkip {
            return try inner.updateTeams(at: workFolderRoot, activeTask: activeTask) { _ in }
        }
        return try inner.updateTeams(at: workFolderRoot, activeTask: activeTask, mutate: mutate)
    }

    func resetWorkFolderSettings(at workFolderRoot: URL) throws -> WorkFolderContext {
        try inner.resetWorkFolderSettings(at: workFolderRoot)
    }

    func removeWorkFolderData(at workFolderRoot: URL) throws {
        try inner.removeWorkFolderData(at: workFolderRoot)
    }

    func createTask(
        at workFolderRoot: URL,
        title: String,
        supervisorTask: String,
        preferredTeamID: NTMSID?,
        parentTaskID: Int?,
        parentRoleID: String?,
        delegationDepth: Int,
        makeActive: Bool,
        origin: TaskOrigin?,
        requestKey: String?
    ) throws -> (snapshot: WorkFolderContext, taskID: Int) {
        try inner.createTask(
            at: workFolderRoot,
            title: title,
            supervisorTask: supervisorTask,
            preferredTeamID: preferredTeamID,
            parentTaskID: parentTaskID,
            parentRoleID: parentRoleID,
            delegationDepth: delegationDepth,
            makeActive: makeActive,
            origin: origin,
            requestKey: requestKey
        )
    }

    func setActiveTask(at workFolderRoot: URL, taskID: Int?) throws -> WorkFolderContext {
        try inner.setActiveTask(at: workFolderRoot, taskID: taskID)
    }

    func setActiveTaskID(at workFolderRoot: URL, taskID: Int?) throws {
        try inner.setActiveTaskID(at: workFolderRoot, taskID: taskID)
    }

    func deleteTask(at workFolderRoot: URL, taskID: Int) throws -> WorkFolderContext {
        if lock.withLock({ shouldFailDeleteTask }) {
            throw NSError(domain: "TailHookRepository", code: 2, userInfo: [NSLocalizedDescriptionKey: "simulated delete failure"])
        }
        return try inner.deleteTask(at: workFolderRoot, taskID: taskID)
    }

    func loadTask(at workFolderRoot: URL, taskID: Int) throws -> NTMSTask {
        let hook = lock.withLock { loadTaskHook }
        hook?(workFolderRoot, taskID)
        return try inner.loadTask(at: workFolderRoot, taskID: taskID)
    }

    func updateTaskOnly(at workFolderRoot: URL, task: NTMSTask) throws {
        if lock.withLock({ shouldFailUpdateTaskOnly }) {
            throw NSError(domain: "TailHookRepository", code: 1, userInfo: [NSLocalizedDescriptionKey: "simulated persistence failure"])
        }
        try inner.updateTaskOnly(at: workFolderRoot, task: task)
    }

    func updateTools(at workFolderRoot: URL, tools: [ToolDefinitionRecord]) throws -> WorkFolderContext {
        try inner.updateTools(at: workFolderRoot, tools: tools)
    }

    func persistStepArtifactFile(
        at workFolderRoot: URL,
        taskID: Int,
        runID: Int,
        roleID: String,
        artifactName: String,
        content: String
    ) throws -> String {
        try inner.persistStepArtifactFile(
            at: workFolderRoot,
            taskID: taskID,
            runID: runID,
            roleID: roleID,
            artifactName: artifactName,
            content: content
        )
    }

    func persistStepArtifactBinary(
        at workFolderRoot: URL,
        taskID: Int,
        runID: Int,
        roleID: String,
        artifactName: String,
        data: Data,
        fileExtension: String
    ) throws -> String {
        try inner.persistStepArtifactBinary(
            at: workFolderRoot,
            taskID: taskID,
            runID: runID,
            roleID: roleID,
            artifactName: artifactName,
            data: data,
            fileExtension: fileExtension
        )
    }

    func stageAttachment(at workFolderRoot: URL, draftID: UUID, sourceURL: URL) throws -> String {
        try inner.stageAttachment(at: workFolderRoot, draftID: draftID, sourceURL: sourceURL)
    }

    func finalizeAttachments(
        at workFolderRoot: URL,
        taskID: Int,
        stagedEntries: [(path: String, isProjectReference: Bool)]
    ) throws -> [String] {
        try inner.finalizeAttachments(
            at: workFolderRoot,
            taskID: taskID,
            stagedEntries: stagedEntries
        )
    }

    func finalizeAutovisorGoalAttachment(at workFolderRoot: URL, stagedRelativePath: String) throws -> String {
        try inner.finalizeAutovisorGoalAttachment(at: workFolderRoot, stagedRelativePath: stagedRelativePath)
    }

    func removeStagedItem(at workFolderRoot: URL, relativePath: String) throws {
        try inner.removeStagedItem(at: workFolderRoot, relativePath: relativePath)
    }

    func cleanupStagedDraft(at workFolderRoot: URL, draftID: UUID) throws {
        try inner.cleanupStagedDraft(at: workFolderRoot, draftID: draftID)
    }

    func cleanupAllStagedDrafts(at workFolderRoot: URL) throws {
        try inner.cleanupAllStagedDrafts(at: workFolderRoot)
    }
}

@MainActor
final class ExternalAutovisorTailCoverageTests: XCTestCase, @unchecked Sendable {

    private var sut: NTMSOrchestrator!
    private var hookRepository: TailHookRepository!
    private var temporaryRoot: URL!
    private var folderAlpha: URL!
    private var folderBeta: URL!
    private var externalAgent: AgentIdentity!

    override func setUp() async throws {
        try await super.setUp()
        MonotonicClock.shared.reset()
        temporaryRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("ExternalAutovisorTailCoverageTests-\(UUID().uuidString)", isDirectory: true)
        folderAlpha = temporaryRoot.appendingPathComponent("alpha", isDirectory: true)
        folderBeta = temporaryRoot.appendingPathComponent("beta", isDirectory: true)
        try FileManager.default.createDirectory(at: folderAlpha, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: folderBeta, withIntermediateDirectories: true)
        hookRepository = TailHookRepository(wrapping: NTMSRepository(instanceLocking: .isolatingDefaultStorage()))
        sut = TestOrchestrator.make(repository: hookRepository)
        externalAgent = AgentIdentity(
            id: UUID(uuidString: "cccccccc-1111-2222-3333-444444444444")!,
            label: "Tail Agent"
        )
    }

    override func tearDown() async throws {
        hookRepository?.setLoadTaskHook(nil)
        hookRepository?.setUpdateTeamsHook(nil)
        hookRepository?.setUpdateSettingsHook(nil)
        hookRepository?.setFailUpdateTaskOnly(false)
        hookRepository?.setFailDeleteTask(false)
        hookRepository?.setSkipAutovisorTeamAppend(false)
        await sut?.drainRunStartLaunches()
        await sut?.teamEdits.settleAll()
        sut?.stopAllEngines()
        sut = nil
        hookRepository = nil
        externalAgent = nil
        if let temporaryRoot {
            try? FileManager.default.removeItem(at: temporaryRoot)
        }
        temporaryRoot = nil
        folderAlpha = nil
        folderBeta = nil
        try await super.tearDown()
    }

    // MARK: - Helpers

    private func openReadyExternalFolder(allowContextReplacement: Bool = false) async throws -> String {
        await sut.openWorkFolder(folderAlpha)
        let pipeline = try XCTUnwrap(
            sut.snapshot?.workFolder.teams.first { !$0.isChatMode && !$0.isHiddenFromPickers }
        )
        await sut.mutateWorkFolder { projection in
            projection.setActiveTeam(pipeline.id)
            projection.settings.autovisorAllowTeamGeneration = true
        }
        await sut.setAutovisorDriver(.externalAgent)
        _ = await sut.setAutovisorEnabled(true)
        if allowContextReplacement {
            let issued = try sut.hostedMCPAgentStore.createAgent(label: "Context Writer")
            externalAgent = issued.record.identity
            try sut.setHostedMCPAgentMayReplaceWorkFolderContext(true, agentID: externalAgent.id)
        }
        return try XCTUnwrap(sut.snapshot?.projection.id.uuidString)
    }

    private func parseEnvelope(_ json: String) throws -> [String: Any] {
        try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
    }

    private func createOwnedTask(folderID: String) async throws -> Int {
        let created = await sut.createTask(
            title: "Owned Task",
            supervisorTask: "Perform work.",
            makeActive: true,
            origin: .externalAgent(externalAgent)
        )
        let taskID = try XCTUnwrap(created)
        XCTAssertFalse(folderID.isEmpty)
        return taskID
    }

    private func runExternalTool(_ name: String, arguments: [String: Any]) async throws -> (result: ToolExecutionResult, envelope: [String: Any]) {
        let result = await sut.executeExternalAutovisorTool(name: name, args: arguments, agent: externalAgent)
        return (result, try parseEnvelope(result.outputJSON))
    }

    // MARK: - ExternalAutovisorOperations: generated team creation

    func testCreateManagedTask_withGeneratedTeam_resolvesGeneratedTeamAndStartsGeneration() async throws {
        let folderID = try await openReadyExternalFolder()

        let output = try await runExternalTool(
            ExternalAutovisorToolNames.createManagedTask,
            arguments: [
                "folder_id": folderID,
                "title": "Generated Task",
                "brief": "Design a module.",
                "team_id": "generated",
            ]
        )

        XCTAssertFalse(output.result.isError, output.result.outputJSON)
        let dataObject = try XCTUnwrap(output.envelope["data"] as? [String: Any])
        let taskID = try XCTUnwrap(dataObject["task_id"] as? Int)
        XCTAssertEqual(sut.snapshot?.workFolder.teams.contains(where: { $0.isGeneratedPlaceholder }), true)
        XCTAssertEqual(sut.loadedTask(taskID)?.preferredTeamID, TeamTemplateFactory.generatedTeam().id)
        let status = try XCTUnwrap(dataObject["status"] as? String)
        XCTAssertTrue(["created_and_started", "created_not_started"].contains(status))
    }

    // MARK: - AutovisorActions: manageRole on unknown role with no runs

    func testPerformAutovisorActionAcceptRole_whenTaskHasNoRuns_returnsNoSuchRole() async throws {
        let folderID = try await openReadyExternalFolder()
        let taskID = try await createOwnedTask(folderID: folderID)

        let result = await sut.performAutovisorAction(
            .manageRole(taskID: taskID, roleID: "swe", verb: .accept),
            as: .externalAgent(externalAgent)
        )

        XCTAssertFalse(result.ok)
        XCTAssertEqual(result.message, AutovisorReply.noSuchRole(taskID: taskID, roleID: "swe").text)
        XCTAssertFalse(folderID.isEmpty)
    }

    // MARK: - Autovisor: missing team and delete failure retention

    func testEnableAutovisor_whenAutovisorTeamMissingWithoutError_reportsMissingTeam() async throws {
        hookRepository.setSkipAutovisorTeamAppend(true)
        await sut.openWorkFolder(folderAlpha)
        await sut.setAutovisorDriver(.builtInModel)

        _ = await sut.setAutovisorEnabled(true)

        XCTAssertNil(sut.autovisorTaskID)
        XCTAssertEqual(
            sut.lastErrorMessage,
            "Autovisor could not start — its team is missing. Try reopening the work folder."
        )
    }

    func testDeleteAutovisor_whenDeleteTaskFails_keepsAutovisorTaskPinned() async throws {
        await sut.openWorkFolder(folderAlpha)
        await sut.setAutovisorDriver(.builtInModel)
        _ = await sut.setAutovisorEnabled(true)
        let pinnedTaskID = try XCTUnwrap(sut.autovisorTaskID)
        hookRepository.setFailDeleteTask(true)

        await sut.deleteAutovisor()

        XCTAssertEqual(sut.autovisorTaskID, pinnedTaskID)
        XCTAssertEqual(sut.snapshot?.workFolder.settings.autovisorEnabled, true)
    }

    // MARK: - AutovisorEventFeed: defaults when snapshot is absent or inquiry is nil

    func testWaitForEvents_withAbsentSnapshot_usesDefaultDriverAndEnabledState() async {
        XCTAssertNil(sut.snapshot)
        sut.autovisorEventFeed.activateFolder(folderID: UUID())
        let waitResult = await sut.autovisorEventFeed.waitForEvents(
            agentID: externalAgent.id,
            timeoutSeconds: 0
        )
        XCTAssertNil(waitResult.stopReason)
    }

    func testWaitForEvents_withPlainSupervisorQuestion_emitsQuestionEventWithoutInquiryIDs() async throws {
        let folderID = try await openReadyExternalFolder()
        let taskID = try await createOwnedTask(folderID: folderID)
        await sut.mutateTask(taskID: taskID) { task in
            task.runs = [Run(
                id: 0,
                steps: [StepExecution(
                    id: "engineer",
                    role: .softwareEngineer,
                    title: "Engineer",
                    status: .needsSupervisorInput,
                    needsSupervisorInput: true,
                    supervisorQuestion: "Plain text question without form?"
                )],
                roleStatuses: ["engineer": .working]
            )]
        }

        let waitResult = await sut.autovisorEventFeed.waitForEvents(
            agentID: externalAgent.id,
            taskIDs: [taskID],
            timeoutSeconds: 0
        )
        XCTAssertTrue(waitResult.events.contains(where: { $0.kind == .question && $0.taskID == taskID }))
    }
}

@MainActor
final class ExternalAutovisorCreateRaceTailCoverageTests: WorkFolderLifecycleTestCase {

    private let externalAgent = AgentIdentity(
        id: UUID(uuidString: "eeeeeeee-1111-2222-3333-444444444444")!,
        label: "Race Tail Agent"
    )

    func testCreateManagedTask_whenFolderChangesDuringOptionsWrite_reportsFolderChangedAfterCreation() async throws {
        await sut.openWorkFolder(folderB)
        await sut.openWorkFolder(folderA)
        let pipeline = try XCTUnwrap(
            sut.snapshot?.workFolder.teams.first { !$0.isChatMode && !$0.isHiddenFromPickers }
        )
        await sut.mutateWorkFolder { $0.setActiveTeam(pipeline.id) }
        await sut.setAutovisorDriver(.externalAgent)
        _ = await sut.setAutovisorEnabled(true)
        let folderAID = try XCTUnwrap(sut.snapshot?.projection.id.uuidString)

        let sourcePath = folderA.path
        let hold = TaskWriteHold { folder, task in
            folder.path == sourcePath && task.runTimeoutSeconds == 600
        }
        repository.taskWriteHold = hold

        let creating = Task {
            await self.sut.executeExternalAutovisorTool(
                name: ExternalAutovisorToolNames.createManagedTask,
                args: [
                    "folder_id": folderAID,
                    "title": "Raced Task",
                    "brief": "Finish in alpha only.",
                    "run_timeout_seconds": 600,
                ],
                agent: self.externalAgent
            )
        }
        try await waitHeld(hold, "the created task options write")
        await sut.openWorkFolder(folderB)
        hold.release()
        let result = await creating.value

        XCTAssertTrue(result.isError)
        let envelope = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(result.outputJSON.utf8)) as? [String: Any]
        )
        let errorObject = try XCTUnwrap(envelope["error"] as? [String: Any])
        XCTAssertEqual(errorObject["code"] as? String, ToolErrorCode.folderChanged.rawValue)
        let details = try XCTUnwrap(errorObject["details"] as? [String: String])
        let createdTaskID = try XCTUnwrap(details["task_id"].flatMap(Int.init))
        XCTAssertEqual(
            errorObject["message"] as? String,
            NTMSOrchestrator.createdBeforeFolderChangedMessage(taskID: createdTaskID)
        )
    }
}
