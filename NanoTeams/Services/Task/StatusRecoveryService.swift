import Foundation

/// Reconciles task state after an app restart.
///
/// When the app closes while a task is running, its steps and role statuses persist in
/// their "active" states with no engine backing them. This service brings them back to
/// honest values — which means BOTH parking genuinely-interrupted work AND settling work
/// that actually finished but whose role status never caught up.
///
/// The second half matters because role and step status are written by two different
/// subsystems in two separate `mutateTask` calls (`finalizeStepCompletion` writes the
/// step; the engine writes the role later, via `waitForStepCompletion`'s 250 ms poll).
/// Any interruption in between — a quit inside the poll gap, a `pauseRun` (which cancels
/// the engine's `roleTasks` and never touches role statuses), a `stopAllEngines()` on
/// work-folder switch — persists a TORN pair. Blindly demoting the role to `.idle` there
/// used to make the tear permanent: every engine reconciler gates on the role's own
/// status, `derivedStatusFromActiveRun` then took its "roles still working" arm forever,
/// and every Supervisor review affordance disappeared.
///
/// The role pass now routes through `RoleStepReconciler`, the single source of truth
/// shared with the engine, so a completed run survives a restart into a reviewable state
/// and any `task.json` already carrying a torn pair heals on the next launch.
nonisolated enum StatusRecoveryService {

    /// Transitions stale in-flight statuses to safe states and settles torn role↔step pairs.
    ///
    /// Call after loading a task from disk when no engine is running.
    /// - Steps in `.running` or `.needsSupervisorInput` → `.paused`
    /// - Roles whose step is terminal → the status `RoleStepReconciler` derives
    /// - Roles in `.working` whose step is genuinely mid-flight (or absent) → `.idle`
    ///
    /// - Parameter team: the task's effective team, resolved via `TeamResolution.team(for:in:)`.
    ///   Supplies BOTH the per-role acceptance gate (its `settings`) and the roster used to
    ///   strip orphan role statuses. Deliberately has NO default value: a `= nil` default is
    ///   exactly the "resolves outward silently" trap of CLAUDE.md gotcha #49 — every call site
    ///   must state where its team came from. `nil` means the team could NOT be resolved (pinned
    ///   team deleted, or none), which is a third state, not an empty roster: see
    ///   `RoleRosterGuard.orphanRoleIDs` and `AcceptanceService.Gate`.
    ///
    ///   Replaced a `teamSettings:` parameter rather than joining it, so one resolution feeds
    ///   both uses — a second resolve could disagree with the first if the snapshot moved across
    ///   an `await`, which `recoverStaleStatusesAcrossIndex`'s own comment already worried about.
    ///
    /// **Precondition, and the licence for the unconditional delegation clear below: no engine
    /// is running for this task.** All three callers guarantee it — `openWorkFolder` runs after
    /// `stopAllEngines()`, the index sweep is gated on `taskEngines[taskID] == nil`, and
    /// `ensureTaskLoaded` returns early when the task is already in memory.
    /// - Returns: `true` if any changes were made.
    @discardableResult
    static func recoverStaleStatuses(
        in task: inout NTMSTask,
        team: Team?
    ) -> Bool {
        let gate = AcceptanceService.Gate(task: task, teamSettings: team?.settings)
        let hasGeneratedTeam = task.generatedTeam != nil
        var changed = false
        var parked = false
        let activeRunIndex = task.runs.indices.last

        for runIndex in task.runs.indices {
            let outcome = recoverSingleRun(
                &task.runs[runIndex],
                team: team,
                gate: gate,
                hasGeneratedTeam: hasGeneratedTeam,
                isActiveRun: runIndex == activeRunIndex
            )
            if outcome.changed {
                task.runs[runIndex].updatedAt = MonotonicClock.shared.now()
                changed = true
            }
            if outcome.parked {
                parked = true
            }
        }

        if changed {
            task.updatedAt = MonotonicClock.shared.now()
        }
        if parked {
            task.status = .paused
        }
        return changed
    }

    private static func recoverSingleRun(
        _ run: inout Run,
        team: Team?,
        gate: AcceptanceService.Gate,
        hasGeneratedTeam: Bool,
        isActiveRun: Bool
    ) -> (changed: Bool, parked: Bool) {
        var runChanged = stripPhantomAndOrphanRoleStatuses(in: &run, team: team)
        let stepOutcome = recoverStaleSteps(in: &run, hasGeneratedTeam: hasGeneratedTeam)
        runChanged = stepOutcome.changed || runChanged
        var parked = stepOutcome.parked
        runChanged = closePendingChangeRequests(in: &run) || runChanged
        runChanged = closeInterruptedDelegations(in: &run) || runChanged
        let roleOutcome = reconcileRecoveredRoles(in: &run, gate: gate, isActiveRun: isActiveRun)
        runChanged = roleOutcome.changed || runChanged
        parked = roleOutcome.parked || parked
        return (runChanged, parked)
    }

    private static func stripPhantomAndOrphanRoleStatuses(
        in run: inout Run,
        team: Team?
    ) -> Bool {
        var changed = false
        let phantomRoleIDs = run.roleStatuses.keys.filter {
            $0.hasPrefix(StepExecution.teamGenerationIDPrefix)
        }
        for roleID in phantomRoleIDs {
            run.roleStatuses.removeValue(forKey: roleID)
            changed = true
        }
        let stepIDsInRun = Set(run.steps.map(\.effectiveRoleID))
        for roleID in RoleRosterGuard.orphanRoleIDs(roleStatuses: run.roleStatuses, team: team)
            where !stepIDsInRun.contains(roleID)
        {
            run.roleStatuses.removeValue(forKey: roleID)
            changed = true
        }
        return changed
    }

    private static func recoverStaleSteps(
        in run: inout Run,
        hasGeneratedTeam: Bool
    ) -> (changed: Bool, parked: Bool) {
        var changed = false
        var parked = false
        for stepIndex in run.steps.indices {
            let status = run.steps[stepIndex].status
            if status == .running || status == .needsSupervisorInput {
                run.steps[stepIndex].status = .paused
                run.steps[stepIndex].updatedAt = MonotonicClock.shared.now()
                run.pauseCause = .recovered
                changed = true
                parked = true
            } else if status == .pending, run.steps[stepIndex].isTeamGenerationStep {
                run.steps[stepIndex].status = hasGeneratedTeam ? .done : .paused
                run.steps[stepIndex].completedAt = MonotonicClock.shared.now()
                run.steps[stepIndex].updatedAt = MonotonicClock.shared.now()
                changed = true
            }
            if closeOrphanGeneratingToolCalls(in: &run.steps[stepIndex]) {
                changed = true
            }
        }
        return (changed, parked)
    }

    private static func closeOrphanGeneratingToolCalls(in step: inout StepExecution) -> Bool {
        var changed = false
        for callIndex in step.toolCalls.indices where step.toolCalls[callIndex].isGeneratingTeam {
            step.toolCalls[callIndex].recordResult(
                TeamGenerationEnvelopes.makeErrorEnvelope(
                    message: "Team generation was interrupted before it completed."
                ),
                isError: true,
                at: MonotonicClock.shared.now()
            )
            step.updatedAt = MonotonicClock.shared.now()
            changed = true
        }
        return changed
    }

    private static func closePendingChangeRequests(in run: inout Run) -> Bool {
        var changed = false
        for changeRequestIndex in run.changeRequests.indices
            where run.changeRequests[changeRequestIndex].status == .pending
        {
            run.changeRequests[changeRequestIndex].status = .failed
            run.changeRequests[changeRequestIndex].resolvedAt = MonotonicClock.shared.now()
            changed = true
        }
        return changed
    }

    private static func closeInterruptedDelegations(in run: inout Run) -> Bool {
        var changed = false
        for stepIndex in run.steps.indices {
            guard let childID = run.steps[stepIndex].activeDelegationChildID else { continue }
            closeSingleInterruptedDelegation(in: &run.steps[stepIndex], childID: childID)
            changed = true
        }
        return changed
    }

    private static func closeSingleInterruptedDelegation(
        in step: inout StepExecution,
        childID: Int
    ) {
        let toolMessage = DelegationInterruptionEnvelope.toolMessage(childTaskID: childID)
        step.llmConversation.append(LLMMessage(role: .tool, content: toolMessage))
        if !step.wireTranscript.isEmpty {
            step.wireTranscript.append(ChatMessage(role: .tool, content: toolMessage))
        }
        let delegationTools: Set<String> = [
            ToolNames.delegateToTeam, ToolNames.resumeDelegation, ToolNames.forwardToTeam,
        ]
        if let callIndex = step.toolCalls.lastIndex(where: {
            delegationTools.contains($0.name)
                && ($0.resultJSON?.contains("\"status\"") ?? true)
        }) {
            step.toolCalls[callIndex].recordResult(
                DelegationInterruptionEnvelope.envelope(childTaskID: childID),
                isError: true,
                at: MonotonicClock.shared.now()
            )
        }
        step.clearActiveDelegation()
        step.updatedAt = MonotonicClock.shared.now()
    }

    private static func reconcileRecoveredRoles(
        in run: inout Run,
        gate: AcceptanceService.Gate,
        isActiveRun: Bool
    ) -> (changed: Bool, parked: Bool) {
        var changed = false
        var parked = false
        let stepMap = run.stepsByRoleBaseID()
        for (roleID, roleStatus) in run.roleStatuses {
            switch RoleStepReconciler.outcome(
                roleStatus: roleStatus,
                stepStatus: stepMap[roleID]?.status,
                gate: gate,
                roleID: roleID
            ) {
            case .settle(let settled):
                let target: RoleExecutionStatus = isActiveRun || settled != .needsAcceptance
                    ? settled
                    : .done
                guard target != roleStatus else { break }
                run.roleStatuses[roleID] = target
                changed = true
            case .inFlight:
                guard roleStatus == .working else { break }
                run.roleStatuses[roleID] = .idle
                changed = true
                parked = true
            case .noAction:
                break
            }
        }
        return (changed, parked)
    }
}
