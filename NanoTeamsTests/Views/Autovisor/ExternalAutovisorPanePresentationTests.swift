import XCTest

@testable import NanoTeams

@MainActor
final class ExternalAutovisorPanePresentationTests: XCTestCase {

    private let agentID = UUID(uuidString: "00000000-0000-0000-0000-000000000042")!
    private let baseDate = Date(timeIntervalSince1970: 1_700_000_000)

    private func makeRecord(
        id: UUID = UUID(),
        tool: String,
        taskID: Int? = 7,
        roleID: String? = nil,
        action: String? = nil,
        teamName: String? = nil,
        taskTitle: String? = nil,
        ok: Bool = true,
        errorCode: String? = nil,
        artifactNames: [String] = [],
        eventCount: Int? = nil,
        outcomeSummary: String = "",
        secondsAgo: TimeInterval = 0
    ) -> ExternalAutovisorActivityRecord {
        ExternalAutovisorActivityRecord(
            id: id,
            createdAt: baseDate.addingTimeInterval(-secondsAgo),
            agentID: agentID,
            agentLabel: "AgentAlpha",
            tool: tool,
            taskID: taskID,
            roleID: roleID,
            action: action,
            teamName: teamName,
            taskTitle: taskTitle,
            ok: ok,
            errorCode: errorCode,
            resultBytes: 64,
            artifactNames: artifactNames,
            eventCount: eventCount,
            outcomeSummary: outcomeSummary
        )
    }

    private func makeItem(
        tool: String,
        ok: Bool = true,
        errorCode: String? = nil,
        taskID: Int? = 7,
        roleID: String? = nil,
        action: String? = nil,
        teamName: String? = nil,
        taskTitle: String? = nil,
        artifactNames: [String] = [],
        eventCount: Int? = nil,
        outcomeSummary: String = "",
        secondsAgo: TimeInterval = 0
    ) -> ExternalAutovisorFeedItem {
        ExternalAutovisorFeedItem.from(
            record: makeRecord(
                tool: tool,
                taskID: taskID,
                roleID: roleID,
                action: action,
                teamName: teamName,
                taskTitle: taskTitle,
                ok: ok,
                errorCode: errorCode,
                artifactNames: artifactNames,
                eventCount: eventCount,
                outcomeSummary: outcomeSummary,
                secondsAgo: secondsAgo
            ),
            hasFullCall: true,
            now: baseDate
        )
    }

    // MARK: - narrate + formatTitleAndKind

    func testNarrate_failuresAndMutationsCoverAllBranches() {
        let failure = makeItem(tool: ExternalAutovisorToolNames.controlTask, ok: false, errorCode: "BAD_STATE")
        XCTAssertEqual(failure.kind, .error)
        XCTAssertEqual(failure.title, "AgentAlpha → control_task on #7 failed (BAD_STATE)")
        XCTAssertFalse(failure.titleNarratesArguments)

        let created = makeItem(
            tool: ExternalAutovisorToolNames.createManagedTask,
            taskID: 9,
            teamName: "Platform",
            taskTitle: "Fix lint"
        )
        XCTAssertEqual(created.kind, .createdTask)
        XCTAssertEqual(created.title, "AgentAlpha → created #9 on Platform: Fix lint")
        XCTAssertTrue(created.titleNarratesArguments)

        let accepted = makeItem(tool: ExternalAutovisorToolNames.manageRole, roleID: "engineer", action: "accept")
        XCTAssertEqual(accepted.title, "AgentAlpha → accepted engineer on #7")
        XCTAssertEqual(accepted.kind, .roleReview)

        let revision = makeItem(tool: ExternalAutovisorToolNames.manageRole, roleID: "reviewer", action: "request_changes")
        XCTAssertEqual(revision.title, "AgentAlpha → requested changes from reviewer on #7")

        let customRoleAction = makeItem(tool: ExternalAutovisorToolNames.manageRole, roleID: nil, action: nil)
        XCTAssertEqual(customRoleAction.title, "AgentAlpha → updated role on #7")

        XCTAssertEqual(
            makeItem(tool: ExternalAutovisorToolNames.controlTask, action: "close").title,
            "AgentAlpha → closed #7"
        )
        XCTAssertEqual(
            makeItem(tool: ExternalAutovisorToolNames.controlTask, action: "pause").title,
            "AgentAlpha → paused #7"
        )
        XCTAssertEqual(
            makeItem(tool: ExternalAutovisorToolNames.controlTask, action: "resume").title,
            "AgentAlpha → resumed #7"
        )
        XCTAssertEqual(
            makeItem(tool: ExternalAutovisorToolNames.controlTask, roleID: "qa", action: "restart_role").title,
            "AgentAlpha → restarted role qa on #7"
        )
        XCTAssertEqual(
            makeItem(tool: ExternalAutovisorToolNames.controlTask, action: nil).title,
            "AgentAlpha → controlled #7"
        )
    }

    func testNarrate_communicationContextAndReadsCoverAllBranches() {
        let answered = makeItem(tool: ExternalAutovisorToolNames.answerTaskQuestion, roleID: "architect")
        XCTAssertEqual(answered.kind, .answeredQuestion)
        XCTAssertEqual(answered.title, "architect asked → AgentAlpha answered")

        let waited = makeItem(tool: ExternalAutovisorToolNames.waitForEvents, eventCount: 1)
        XCTAssertEqual(waited.kind, .waitForEvents)
        XCTAssertEqual(waited.title, "AgentAlpha → wait_for_events")
        XCTAssertFalse(waited.titleNarratesArguments)
        XCTAssertEqual(waited.resultText, "1 event")

        let messagedRole = makeItem(tool: ExternalAutovisorToolNames.messageTask, roleID: "coder")
        XCTAssertEqual(messagedRole.title, "AgentAlpha → messaged coder on #7")
        let messagedTask = makeItem(tool: ExternalAutovisorToolNames.messageTask, roleID: nil)
        XCTAssertEqual(messagedTask.title, "AgentAlpha → messaged #7")

        XCTAssertEqual(
            makeItem(tool: ExternalAutovisorToolNames.scheduleTask).title,
            "AgentAlpha → scheduled #7"
        )
        XCTAssertEqual(
            makeItem(tool: ExternalAutovisorToolNames.setWorkFolderContext).title,
            "AgentAlpha → replaced the Work Folder Context"
        )

        XCTAssertEqual(
            makeItem(tool: ExternalAutovisorToolNames.taskResult).title,
            "AgentAlpha → read result of #7"
        )
        XCTAssertEqual(
            makeItem(tool: ExternalAutovisorToolNames.readArtifact, artifactNames: ["plan.md"]).title,
            "AgentAlpha → read artifact plan.md on #7"
        )
        XCTAssertEqual(
            makeItem(tool: ExternalAutovisorToolNames.taskLog).title,
            "AgentAlpha → read log of #7"
        )
        XCTAssertEqual(
            makeItem(tool: ExternalAutovisorToolNames.taskStatus).title,
            "AgentAlpha → checked #7"
        )
        let unknown = makeItem(tool: "custom_probe")
        XCTAssertEqual(unknown.title, "AgentAlpha → custom_probe")
        XCTAssertFalse(unknown.titleNarratesArguments)
    }

    // MARK: - resultText

    func testResultText_stripsRedundantStatusWrappersAndFormatsWaitCounts() {
        XCTAssertNil(makeItem(tool: ExternalAutovisorToolNames.taskStatus, ok: false, errorCode: "TIMEOUT", outcomeSummary: "TIMEOUT").resultText)
        XCTAssertEqual(
            makeItem(tool: ExternalAutovisorToolNames.taskStatus, ok: false, errorCode: "TIMEOUT", outcomeSummary: "TIMEOUT: timed out").resultText,
            "timed out"
        )
        XCTAssertNil(makeItem(tool: ExternalAutovisorToolNames.taskStatus, ok: false, errorCode: nil, outcomeSummary: "error").resultText)
        XCTAssertEqual(makeItem(tool: ExternalAutovisorToolNames.waitForEvents, eventCount: 0).resultText, "no events")
        XCTAssertEqual(makeItem(tool: ExternalAutovisorToolNames.waitForEvents, eventCount: 3).resultText, "3 events")
        XCTAssertNil(makeItem(tool: ExternalAutovisorToolNames.taskStatus, outcomeSummary: "ok").resultText)
        XCTAssertEqual(makeItem(tool: ExternalAutovisorToolNames.readArtifact, outcomeSummary: "ok (96 B)").resultText, "96 B")
        XCTAssertEqual(makeItem(tool: ExternalAutovisorToolNames.taskResult, outcomeSummary: "completed").resultText, "completed")
    }

    // MARK: - Poll collapsing & TranscriptEntry.id

    func testIsCollapsiblePollCheck_excludesErrorsAndAgentActions() {
        let waitPoll = makeItem(tool: ExternalAutovisorToolNames.waitForEvents)
        let statusPoll = makeItem(tool: ExternalAutovisorToolNames.taskStatus)
        let errorPoll = makeItem(tool: ExternalAutovisorToolNames.taskStatus, ok: false, errorCode: "ERR")
        let mutation = makeItem(tool: ExternalAutovisorToolNames.controlTask, action: "pause")
        let readLog = makeItem(tool: ExternalAutovisorToolNames.taskLog)

        XCTAssertTrue(ExternalAutovisorPanePresentation.isCollapsiblePollCheck(waitPoll))
        XCTAssertTrue(ExternalAutovisorPanePresentation.isCollapsiblePollCheck(statusPoll))
        XCTAssertFalse(ExternalAutovisorPanePresentation.isCollapsiblePollCheck(errorPoll))
        XCTAssertFalse(ExternalAutovisorPanePresentation.isCollapsiblePollCheck(mutation))
        XCTAssertFalse(ExternalAutovisorPanePresentation.isCollapsiblePollCheck(readLog))
    }

    func testGroupConsecutivePolls_collapsesRunsAndUsesOldestID() {
        let newestPoll = makeItem(tool: ExternalAutovisorToolNames.waitForEvents, secondsAgo: 10)
        let middlePoll = makeItem(tool: ExternalAutovisorToolNames.taskStatus, secondsAgo: 30)
        let oldestPoll = makeItem(tool: ExternalAutovisorToolNames.waitForEvents, secondsAgo: 60)
        let mutation = makeItem(tool: ExternalAutovisorToolNames.controlTask, action: "resume", secondsAgo: 90)
        let singletonPoll = makeItem(tool: ExternalAutovisorToolNames.listTasks, secondsAgo: 120)

        let entries = ExternalAutovisorPanePresentation.groupConsecutivePolls([
            newestPoll,
            middlePoll,
            oldestPoll,
            mutation,
            singletonPoll,
        ])

        XCTAssertEqual(entries.count, 3)
        guard case .pollGroup(let group) = entries[0] else {
            return XCTFail("Expected leading pollGroup")
        }
        XCTAssertEqual(entries[0].id, oldestPoll.id)
        XCTAssertEqual(group.id, oldestPoll.id)
        XCTAssertEqual(group.count, 3)
        XCTAssertEqual(group.toolSummary, "wait_for_events · task_status")
        XCTAssertEqual(group.newestTimestampText, newestPoll.timestampText)
        XCTAssertEqual(group.oldestTimestampText, oldestPoll.timestampText)

        XCTAssertEqual(entries[1].id, mutation.id)
        XCTAssertEqual(entries[2].id, singletonPoll.id)
    }
}
