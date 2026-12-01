import XCTest

@testable import NanoTeams

/// Tests for `finishAdvisoryRole()` — immediate advisory role completion.
/// Advisory roles have no output artifacts but have input artifacts (`isAdvisory`).
/// Finish sets step→.done + role→.done directly, no intermediate states.
@MainActor
final class FinishAdvisoryRoleTests: NTMSOrchestratorTestBase, @unchecked Sendable {

    // MARK: - Helpers

    /// Creates a task with a run containing the given step and role status.
    private func createTaskWithRun(
        step: StepExecution? = nil,
        roleID: String,
        roleStatus: RoleExecutionStatus
    ) async -> Int {
        await sut.openWorkFolder(tempDir)
        let taskID = await sut.createTask(title: "Test", supervisorTask: "Goal")!

        await sut.mutateTask(taskID: taskID) { task in
            var run = Run(
                id: 0,
                steps: step.map { [$0] } ?? [],
                roleStatuses: [roleID: roleStatus]
            )
            run.updatedAt = MonotonicClock.shared.now()
            task.runs = [run]
        }

        return taskID
    }

    // MARK: - Running Step

    func testFinishAdvisoryRole_withRunningStep_setsStepDone() async {
        let roleID = "reviewer-123"
        let step = StepExecution(
            id: roleID,
            role: .codeReviewer,
            title: "Review",
            status: .running
        )
        let taskID = await createTaskWithRun(
            step: step, roleID: roleID, roleStatus: .working
        )

        // Deliberately the FIRE-AND-FORGET wrapper, and the only site that still uses it: it
        // is the UI's entry point (button actions) and one line of in-scope production code,
        // so converting every site to the awaitable core would leave it uncovered. Waits on
        // the outcome rather than on a duration.
        sut.finishAdvisoryRole(taskID: taskID, roleID: roleID)
        await waitUntil("the fire-and-forget finish to mark the role done") {
            self.sut.activeTask?.runs.last?.roleStatuses[roleID] == .done
        }

        let run = sut.activeTask?.runs.last
        XCTAssertEqual(run?.roleStatuses[roleID], .done)

        let updatedStep = run?.steps.first
        XCTAssertEqual(updatedStep?.status, .done)
        XCTAssertNotNil(updatedStep?.completedAt)
    }

    // MARK: - NeedsSupervisorInput Step

    func testFinishAdvisoryRole_withSupervisorInputStep_setsStepDone() async {
        let roleID = "reviewer-456"
        let step = StepExecution(
            id: roleID,
            role: .codeReviewer,
            title: "Review",
            status: .needsSupervisorInput,
            needsSupervisorInput: true,
            supervisorQuestion: "Should I continue?"
        )
        let taskID = await createTaskWithRun(
            step: step, roleID: roleID, roleStatus: .working
        )

        _ = await sut.finishAdvisoryRoleAwaiting(taskID: taskID, roleID: roleID)

        let run = sut.activeTask?.runs.last
        XCTAssertEqual(run?.roleStatuses[roleID], .done)
        XCTAssertEqual(run?.steps.first?.status, .done)
        XCTAssertNotNil(run?.steps.first?.completedAt)
    }

    /// Review R4 (2026-11-30): Finish Role on a step parked on its own ask. The finish writes
    /// `.done` and nothing else, so the flag and the trailing ask stay — and until the
    /// predicate learned that a step which is over owes nothing, the finished step still sat in
    /// the inbox, the task's waiting fact and `conversation_log.md`'s "Pending supervisor input"
    /// section (all three read `SupervisorQuestionInbox.pending` / `hasActiveSupervisorInput`).
    ///
    /// RED before the gate: the step was `.done` and `pending` held its question.
    func testFinishAdvisoryRole_onAStepParkedOnItsAsk_leavesNoQuestionPending() async {
        let roleID = "reviewer-ask"
        let ask = StepToolCall(
            name: ToolNames.askSupervisor, argumentsJSON: #"{"question":"Should I continue?"}"#,
            resultJSON: #"{"data":{"status":"pending"},"ok":true}"#, isError: false)
        let step = StepExecution(
            id: roleID, role: .codeReviewer, title: "Review", status: .needsSupervisorInput,
            toolCalls: [ask], needsSupervisorInput: true, supervisorQuestion: "Should I continue?")
        let taskID = await createTaskWithRun(step: step, roleID: roleID, roleStatus: .working)
        XCTAssertEqual(sut.activeTask.map(SupervisorQuestionInbox.pending(in:))?.count, 1,
                       "premise: the parked question is pending before the finish")

        _ = await sut.finishAdvisoryRoleAwaiting(taskID: taskID, roleID: roleID)

        let task = sut.activeTask
        let finished = task?.runs.last?.steps.first
        XCTAssertEqual(finished?.status, .done)
        XCTAssertEqual(finished?.hasActiveSupervisorInput, false)
        XCTAssertEqual(task.map(SupervisorQuestionInbox.pending(in:)), [])
        XCTAssertEqual(task?.hasPendingSupervisorInput, false)
        XCTAssertEqual(task?.runs.last?.activeSupervisorInputCount, 0)
    }

    // MARK: - No Step (Ready Role)

    func testFinishAdvisoryRole_withoutStep_marksRoleDone() async {
        let roleID = "reviewer-789"
        let taskID = await createTaskWithRun(
            step: nil, roleID: roleID, roleStatus: .ready
        )

        _ = await sut.finishAdvisoryRoleAwaiting(taskID: taskID, roleID: roleID)

        let run = sut.activeTask?.runs.last
        XCTAssertEqual(run?.roleStatuses[roleID], .done)
        // The FINISHED role still gets no step — that is what "withoutStep" is about.
        //
        // This used to assert `run.steps.isEmpty`, which held only because the wake was a silent
        // no-op with no engine object: `finishAdvisoryRoleAwaiting` called
        // `taskEngines[taskID]?.notifyExternalEvent()` and this task has never had an engine.
        // Now that the wake is total, the engine starts and does what its own comment promises —
        // "check completion / start dependents" — so a step for the ROSTER's ready role
        // legitimately appears (measured: `coding_assistant_coding_assistant`, `.running`).
        // Asserting the whole array empty would re-pin the bug.
        XCTAssertNil(run?.steps.first(where: { $0.effectiveRoleID == roleID }),
                     "finishing a role that never had a step must not fabricate one for it")
    }

    // MARK: - Pending Step

    func testFinishAdvisoryRole_withPendingStep_setsStepDone() async {
        let roleID = "reviewer-pending"
        let step = StepExecution(
            id: roleID,
            role: .codeReviewer,
            title: "Review",
            status: .pending
        )
        let taskID = await createTaskWithRun(
            step: step, roleID: roleID, roleStatus: .ready
        )

        _ = await sut.finishAdvisoryRoleAwaiting(taskID: taskID, roleID: roleID)

        let run = sut.activeTask?.runs.last
        XCTAssertEqual(run?.roleStatuses[roleID], .done)
        XCTAssertEqual(run?.steps.first?.status, .done)
    }

    // MARK: - Edge Cases

    func testFinishAdvisoryRole_nonExistentTask_doesNotCrash() async {
        await sut.openWorkFolder(tempDir)

        _ = await sut.finishAdvisoryRoleAwaiting(taskID: Int(), roleID: "fake")

        // Should not crash — method returns early
    }

    func testFinishAdvisoryRole_noRuns_doesNotCrash() async {
        await sut.openWorkFolder(tempDir)
        let taskID = await sut.createTask(title: "Test", supervisorTask: "Goal")!

        // Remove all runs
        await sut.mutateTask(taskID: taskID) { task in
            task.runs = []
        }

        _ = await sut.finishAdvisoryRoleAwaiting(taskID: taskID, roleID: "whatever")

        // Should not crash
    }

    // MARK: - Does Not Affect Other Roles

    func testFinishAdvisoryRole_doesNotAffectOtherRoles() async {
        let advisoryRoleID = "reviewer-a"
        let otherRoleID = "engineer-b"
        let advisoryStep = StepExecution(
            id: advisoryRoleID,
            role: .codeReviewer,
            title: "Review",
            status: .running
        )
        let otherStep = StepExecution(
            id: otherRoleID,
            role: .softwareEngineer,
            title: "Implement",
            status: .running
        )

        await sut.openWorkFolder(tempDir)
        let taskID = await sut.createTask(title: "Test", supervisorTask: "Goal")!

        await sut.mutateTask(taskID: taskID) { task in
            let run = Run(
                id: 0,
                steps: [advisoryStep, otherStep],
                roleStatuses: [
                    advisoryRoleID: .working,
                    otherRoleID: .working,
                ]
            )
            task.runs = [run]
        }

        _ = await sut.finishAdvisoryRoleAwaiting(taskID: taskID, roleID: advisoryRoleID)

        let run = sut.activeTask?.runs.last
        // Advisory role finished
        XCTAssertEqual(run?.roleStatuses[advisoryRoleID], .done)
        XCTAssertEqual(run?.steps.first(where: { $0.effectiveRoleID == advisoryRoleID })?.status, .done)

        // Other role untouched
        XCTAssertEqual(run?.roleStatuses[otherRoleID], .working)
        XCTAssertEqual(run?.steps.first(where: { $0.effectiveRoleID == otherRoleID })?.status, .running)
    }

    // MARK: - CompletedAt Timestamp

    func testFinishAdvisoryRole_setsCompletedAtTimestamp() async {
        let roleID = "reviewer-ts"
        let step = StepExecution(
            id: roleID,
            role: .codeReviewer,
            title: "Review",
            status: .running
        )
        let taskID = await createTaskWithRun(
            step: step, roleID: roleID, roleStatus: .working
        )

        let beforeFinish = MonotonicClock.shared.now()

        _ = await sut.finishAdvisoryRoleAwaiting(taskID: taskID, roleID: roleID)

        let completedAt = sut.activeTask?.runs.last?.steps.first?.completedAt
        XCTAssertNotNil(completedAt)
        XCTAssertGreaterThan(completedAt!, beforeFinish)
    }
}
