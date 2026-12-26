import AppKit
import XCTest
@testable import NanoTeams

/// Smoke and shape tests covering `#if DEBUG` and preview-support helpers
/// across `PreviewFixtures`, `SidebarView`, and `TeamBoardView+Previews`.
@MainActor
final class PreviewFixturesTests: XCTestCase {

    private var window: NSWindow!
    private var appearanceView: PreviewAppearanceAnchor.AppearancePinView!

    override func setUp() async throws {
        try await super.setUp()
        window = NSWindow(
            contentRect: NSRect(x: 100, y: 100, width: 320, height: 240),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        appearanceView = PreviewAppearanceAnchor.AppearancePinView()
    }

    override func tearDown() async throws {
        appearanceView?.removeFromSuperview()
        window?.orderOut(nil)
        window?.close()
        appearanceView = nil
        window = nil
        try await super.tearDown()
    }

    // MARK: - PreviewFixtures.makeStore & roleStatuses

    func testMakeStore_allClearScenario_populatesTasksAndRunningStates() async {
        let store = PreviewFixtures.makeStore(for: .watchtowerAllClear)

        XCTAssertEqual(store.workFolderURL, PreviewFixtures.workFolderURL)
        XCTAssertEqual(store.snapshot?.tasksIndex.tasks.count, 4)
        XCTAssertEqual(store.snapshot?.loadedTasks.count, 3)
        XCTAssertEqual(store.activeTask?.id, 1)
        XCTAssertEqual(store.engineState[PreviewFixtures.autovisorTaskID], .running)
        XCTAssertEqual(store.engineState[1], .running)
    }

    func testMakeStore_needsYouScenario_marksActiveInputAndFailedNightlyTask() async {
        let store = PreviewFixtures.makeStore(for: .watchtowerNeedsYou)

        XCTAssertEqual(store.snapshot?.tasksIndex.tasks.count, 4)
        XCTAssertEqual(store.activeTask?.status, .needsSupervisorInput)
        XCTAssertEqual(store.engineState[1], .needsSupervisorInput)
        XCTAssertEqual(store.engineState[4], .failed)
    }

    func testMakeStore_teamBoardSplitScenario_populatesRichActiveTask() async {
        let store = PreviewFixtures.makeStore(for: .teamBoardSplit)

        XCTAssertEqual(store.snapshot?.tasksIndex.tasks.count, 4)
        XCTAssertEqual(store.activeTask?.runs.first?.steps.count, 3)
        XCTAssertEqual(store.engineState[1], .running)
        let engineerRoleID = TeamTemplateFactory.faang().roles
            .first { $0.systemRoleID == "softwareEngineer" }?.id
        let statuses = store.activeTask?.runs.first?.roleStatuses
        XCTAssertEqual(engineerRoleID.flatMap { statuses?[$0] }, .working)
    }

    // MARK: - PreviewAppearanceAnchor.AppearancePinView

    func testAppearancePinView_applyIfNeeded_handlesDetachedAndSwitchesAquaAndDarkAqua() async {
        appearanceView.applyIfNeeded()
        XCTAssertNil(appearanceView.window)

        window.contentView?.addSubview(appearanceView)
        appearanceView.isDark = true
        appearanceView.applyIfNeeded()
        XCTAssertEqual(window.appearance?.name, .darkAqua)

        appearanceView.applyIfNeeded()
        XCTAssertEqual(window.appearance?.name, .darkAqua)

        appearanceView.isDark = false
        appearanceView.applyIfNeeded()
        XCTAssertEqual(window.appearance?.name, .aqua)
    }

    // MARK: - SidebarView.makePreviewStore

    func testMakePreviewStore_defaultEmptyArguments_leavesSnapshotNilAndEngineIdle() async {
        let store = makePreviewStore()

        XCTAssertNil(store.workFolderURL)
        XCTAssertNil(store.snapshot)
        XCTAssertNil(store.engineState[0])
    }

    func testMakePreviewStore_withTasksAndRunningFlag_populatesSnapshotAndTaskFacts() async {
        let summaries = [
            TaskSummary(id: 1, title: "First preview task", status: .running),
            TaskSummary(id: 2, title: "Second preview task", status: .paused),
        ]
        let store = makePreviewStore(
            folder: nil,
            engineRunning: true,
            tasks: summaries,
            activeTaskID: 1
        )

        XCTAssertEqual(store.snapshot?.projection.state.name, "Preview")
        XCTAssertEqual(store.snapshot?.tasksIndex.tasks.count, 2)
        XCTAssertEqual(store.snapshot?.activeTaskID, 1)
        XCTAssertNotNil(store.taskFacts.updatedAtByTaskID[1])
        XCTAssertEqual(store.engineState[0], .running)
    }

    // MARK: - TeamBoardPreviewData

    #if DEBUG
    func testTeamBoardPreviewData_statuses_setsBaseAndAppliesOverrides() async {
        let statuses = TeamBoardPreviewData.statuses(
            .done,
            overrides: ["softwareEngineer": .working]
        )

        let supervisorID = TeamBoardPreviewData.roleID("supervisor")
        let engineerID = TeamBoardPreviewData.roleID("softwareEngineer")
        XCTAssertEqual(statuses.count, TeamBoardPreviewData.team.roles.count)
        XCTAssertEqual(statuses[supervisorID], .done)
        XCTAssertEqual(statuses[engineerID], .working)
    }

    func testTeamBoardPreviewData_step_handlesQuestionAndAnswerFlags() async {
        let plainStep = TeamBoardPreviewData.step("productManager", status: .done)
        XCTAssertFalse(plainStep.needsSupervisorInput)
        XCTAssertNil(plainStep.supervisorQuestion)

        let waitingStep = TeamBoardPreviewData.step(
            "techLead",
            status: .needsSupervisorInput,
            supervisorQuestion: "Ship dark mode first?"
        )
        XCTAssertTrue(waitingStep.needsSupervisorInput)
        XCTAssertEqual(waitingStep.supervisorQuestion, "Ship dark mode first?")

        let answeredStep = TeamBoardPreviewData.step(
            "softwareEngineer",
            status: .running,
            supervisorQuestion: "Use fixed tick?",
            supervisorAnswer: "Yes."
        )
        XCTAssertFalse(answeredStep.needsSupervisorInput)
        XCTAssertEqual(answeredStep.supervisorAnswer, "Yes.")
    }
    #endif
}
