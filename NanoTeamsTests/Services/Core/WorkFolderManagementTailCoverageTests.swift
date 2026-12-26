import Foundation
import XCTest

@testable import NanoTeams

/// RED: swallow save errors during search-index teardown, allow duplicate skill IDs, or permit team switch while awaiting input/acceptance in `NTMSOrchestrator+WorkFolderManagement` → the error/rejection assertion fails.
@MainActor
final class WorkFolderManagementTailCoverageTests: XCTestCase, @unchecked Sendable {

    private var sut: NTMSOrchestrator!
    private var failingRepository: AOrchFailingRepository!
    private var temporaryDirectory: URL!
    private var skillsDirectory: URL!

    override func setUp() async throws {
        try await super.setUp()
        MonotonicClock.shared.reset()
        temporaryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("WorkFolderManagementTailCoverageTests-\(UUID().uuidString)", isDirectory: true)
        skillsDirectory = temporaryDirectory.appendingPathComponent("skills-cache", isDirectory: true)
        try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: skillsDirectory, withIntermediateDirectories: true)
        failingRepository = AOrchFailingRepository(
            wrapping: NTMSRepository(instanceLocking: .isolatingDefaultStorage())
        )
        sut = TestOrchestrator.make(
            repository: failingRepository,
            skillsCatalogueStore: AgentSkillsCatalogueStore(directory: skillsDirectory)
        )
    }

    override func tearDown() async throws {
        await sut?.drainRunStartLaunches()
        await sut?.teamEdits.settleAll()
        sut?.stopAllEngines()
        await sut?.tearDownSearchIndexCoordinator()
        sut = nil
        failingRepository = nil
        if let temporaryDirectory {
            try? FileManager.default.removeItem(at: temporaryDirectory)
        }
        temporaryDirectory = nil
        skillsDirectory = nil
        try await super.tearDown()
    }

    // MARK: - Stale status sweep convergence failure

    func testRecoverStaleStatuses_whenUnchangedTaskSummaryUpdateFails_aggregatesTaskFailure() async throws {
        let projectDirectory = temporaryDirectory.appendingPathComponent("project-stale", isDirectory: true)
        try FileManager.default.createDirectory(at: projectDirectory, withIntermediateDirectories: true)
        await sut.openWorkFolder(projectDirectory)

        let activeTaskID = await sut.createTask(title: "Active", supervisorTask: "Stay active.", makeActive: true)
        _ = try XCTUnwrap(activeTaskID)
        let createdBackgroundID = await sut.createTask(title: "Background", supervisorTask: "Check summary.", makeActive: false)
        let backgroundID = try XCTUnwrap(createdBackgroundID)
        await sut.ensureTaskLoaded(backgroundID)

        guard let indexPosition = sut.snapshot?.tasksIndex.tasks.firstIndex(where: { $0.id == backgroundID }),
              var backgroundTask = sut.snapshot?.loadedTasks[backgroundID]
        else {
            return XCTFail("Expected loaded background task and index entry")
        }

        // Simulate a stale `.running` summary in the index while the loaded task itself is already done.
        backgroundTask.closedAt = MonotonicClock.shared.now()
        sut.snapshot?.loadedTasks[backgroundID] = backgroundTask
        sut.snapshot?.tasksIndex.tasks[indexPosition].status = .running

        failingRepository.failUpdateTaskOnly = true
        await sut.recoverStaleStatusesAcrossIndex(
            folderURL: projectDirectory,
            lifecycle: sut.currentFolderLifecycle
        )

        XCTAssertEqual(sut.lastErrorMessage, "Could not recover status for 1 task(s): #\(backgroundID)")
    }

    // MARK: - Search index coordinator teardown save failure

    func testTearDownSearchIndexCoordinator_whenFlushFails_surfacesSaveFailureAsInfoMessage() async throws {
        let projectDirectory = temporaryDirectory.appendingPathComponent("project-index", isDirectory: true)
        try FileManager.default.createDirectory(at: projectDirectory, withIntermediateDirectories: true)
        try Data("indexed content".utf8).write(to: projectDirectory.appendingPathComponent("notes.txt"))
        let blockingFileURL = temporaryDirectory.appendingPathComponent("not-a-directory")
        try Data("blocker".utf8).write(to: blockingFileURL)

        let coordinator = SearchIndexCoordinator(
            workFolderRoot: projectDirectory,
            internalDir: blockingFileURL,
            embeddingClient: StubSearchEmbeddingClient(),
            makeWatcher: { paths, excludedPrefixes, debounce, handler in
                FakeFileSystemWatcher(
                    paths: paths,
                    excludedPrefixes: excludedPrefixes,
                    debounce: debounce,
                    onChange: handler
                )
            },
            watcherDebounce: 0.05
        )
        await coordinator.rebuild()
        sut.searchIndexCoordinator = coordinator

        await sut.tearDownSearchIndexCoordinator()

        XCTAssertNil(sut.searchIndexCoordinator)
        XCTAssertTrue(
            sut.lastInfoMessage?.contains("Failed to save search index:") == true,
            "Expected save failure info message; got: \(sut.lastInfoMessage ?? "nil")"
        )
    }

    // MARK: - Agent skills duplicate catalogue identifier handling

    func testRefreshAgentSkills_whenCatalogueContainsDuplicateIDs_keepsFirstItemBody() async throws {
        let projectDirectory = temporaryDirectory.appendingPathComponent("project-skills", isDirectory: true)
        try FileManager.default.createDirectory(at: projectDirectory, withIntermediateDirectories: true)
        await sut.openWorkFolder(projectDirectory)

        let firstSkillURL = temporaryDirectory.appendingPathComponent("first-skill.md")
        let secondSkillURL = temporaryDirectory.appendingPathComponent("second-skill.md")
        try Data("first body".utf8).write(to: firstSkillURL)
        try Data("second body".utf8).write(to: secondSkillURL)

        let duplicateID = "claude-skill|project|dup/SKILL.md"
        let firstItem = AgentSkillsSnapshot.Item(
            id: duplicateID,
            name: "dup-first",
            description: "First copy",
            agentID: "claude-skill",
            agentLabel: "Claude Code",
            kindLabel: "Skill",
            origin: .project,
            fileURL: firstSkillURL,
            displayPath: ".claude/skills/dup/SKILL.md"
        )
        let secondItem = AgentSkillsSnapshot.Item(
            id: duplicateID,
            name: "dup-second",
            description: "Second copy",
            agentID: "claude-skill",
            agentLabel: "Claude Code",
            kindLabel: "Skill",
            origin: .project,
            fileURL: secondSkillURL,
            displayPath: ".claude/skills/dup/SKILL.md"
        )
        let catalogue = AgentSkillsCatalogue(
            rootPath: AgentSkillsCatalogueStore.key(for: projectDirectory),
            scannedAt: Date(),
            items: [firstItem, secondItem]
        )
        let payload: [String: Any] = [
            "schemaVersion": 1,
            "catalogues": [try JSONSerialization.jsonObject(with: JSONCoderFactory.makePersistenceEncoder().encode(catalogue))],
        ]
        let catalogueData = try JSONSerialization.data(withJSONObject: payload)
        try catalogueData.write(to: skillsDirectory.appendingPathComponent("catalogue.json"))

        await sut.mutateWorkFolder { projection in
            guard let teamIndex = projection.teams.indices.first,
                  let roleIndex = projection.teams[teamIndex].roles.firstIndex(where: { !$0.isSupervisor })
            else { return }
            projection.teams[teamIndex].roles[roleIndex].attachedSkillIDs = [duplicateID]
        }

        await sut.refreshAgentSkills()

        XCTAssertEqual(sut.roleSkills?.bodies[duplicateID], "first body")
    }

    // MARK: - Switch team while engine awaits supervisor input

    func testSwitchTeam_whenEngineNeedsSupervisorInput_switchesTaskToTargetTeam() async throws {
        let projectDirectory = temporaryDirectory.appendingPathComponent("project-switch", isDirectory: true)
        try FileManager.default.createDirectory(at: projectDirectory, withIntermediateDirectories: true)
        await sut.openWorkFolder(projectDirectory)

        let createdTaskID = await sut.createTask(title: "Switchable", supervisorTask: "Switch team.", makeActive: true)
        let taskID = try XCTUnwrap(createdTaskID)
        let teams = sut.snapshot?.workFolder.teams ?? []
        let targetTeam = try XCTUnwrap(
            teams.first { !$0.isHiddenFromPickers && $0.id != sut.snapshot?.projection.activeTeamID }
        )
        sut.engineState[taskID] = .needsSupervisorInput

        await sut.switchTeam(to: targetTeam.id)

        XCTAssertEqual(sut.snapshot?.projection.activeTeamID, targetTeam.id)
        XCTAssertEqual(sut.loadedTask(taskID)?.preferredTeamID, targetTeam.id)
    }

    // MARK: - Reveal task attachments

    func testRevealTaskAttachments_withoutOpenFolderSetsError_andWithOpenFolderInvokesRevealClosure() async throws {
        let taskWithAttachment = NTMSTask(
            id: 77,
            title: "Attached",
            supervisorTask: "Inspect attachment.",
            attachmentPaths: ["notes.txt"]
        )
        sut.revealTaskAttachments(taskWithAttachment)
        XCTAssertEqual(sut.lastErrorMessage, "No project folder available.")

        let projectDirectory = temporaryDirectory.appendingPathComponent("project-reveal", isDirectory: true)
        try FileManager.default.createDirectory(at: projectDirectory, withIntermediateDirectories: true)
        await sut.openWorkFolder(projectDirectory)

        var revealedURLs: [URL] = []
        sut.revealInFileViewer = { urls in
            revealedURLs = urls
        }
        sut.revealTaskAttachments(taskWithAttachment)
        XCTAssertEqual(revealedURLs, [projectDirectory.appendingPathComponent("notes.txt", isDirectory: false)])
    }

    // MARK: - Snapshot-absent safe guards

    func testSnapshotAbsentGuards_staleSweepAndInstructionToggleNoOpSafely() async {
        XCTAssertNil(sut.snapshot)
        await sut.recoverStaleStatusesAcrossIndex(
            folderURL: temporaryDirectory,
            lifecycle: sut.currentFolderLifecycle
        )
        await sut.setAgentInstructionInjected(relativePath: "README.md", injected: true)
        XCTAssertEqual(sut.lastErrorMessage, "Cannot save work folder changes: no work folder is open.")
    }
}
