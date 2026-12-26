import Foundation

// MARK: - Run Loop

extension TeamEngine {

    private enum RunLoopStepAction {
        case continueLoop
        case stopLoop
    }

    private struct RoleAdmissionBatch {
        let admittedReady: [String]
        let admittedRevision: [String]
        let occupied: Set<String>
        let allBlockedBySlots: Bool
    }

    func runLoop() async {
        guard let store else {
            transition(to: .failed)
            return
        }
        while !Task.isCancelled {
            let action = await runSinglePass(store: store)
            if action == .stopLoop { return }
        }
    }

    private func runSinglePass(store: TeamEngineStore) async -> RunLoopStepAction {
        guard store.activeTask?.runs.last != nil else {
            transition(to: .failed)
            return .stopLoop
        }
        if pauseForIterationLimitIfNeeded(store: store) { return .stopLoop }
        await reconcileRoleStatuses()
        guard let currentRun = store.activeTask?.runs.last, let team = store.activeTeam else {
            transition(to: .failed)
            return .stopLoop
        }
        let roleStatuses = currentRun.roleStatuses
        if await handleTerminalOrBlockingState(
            run: currentRun, team: team, roleStatuses: roleStatuses
        ) {
            return .stopLoop
        }
        return await dispatchReadyOrWait(run: currentRun, team: team, roleStatuses: roleStatuses, store: store)
    }

    private func dispatchReadyOrWait(
        run currentRun: Run,
        team: Team,
        roleStatuses: [String: RoleExecutionStatus],
        store: TeamEngineStore
    ) async -> RunLoopStepAction {
        let readyRoleIDs = findReadyRoles(
            roles: team.roles,
            producedArtifacts: store.producedArtifactNames(),
            roleStatuses: roleStatuses
        )
        let admission = await admitPassRoles(
            run: currentRun, teamRoles: team.roles,
            roleStatuses: roleStatuses, readyRoleIDs: readyRoleIDs, store: store
        )
        if admission.allBlockedBySlots {
            await waitForSlotAvailability(occupied: admission.occupied)
            return .continueLoop
        }
        lastSlotWaitOccupancy = nil
        if readyRoleIDs.isEmpty {
            return await handleNoReadyRoles(
                run: currentRun, teamRoles: team.roles, roleStatuses: roleStatuses,
                admission: admission, isChatMode: team.isChatMode, store: store
            )
        }
        // Start the admitted ready roles (in parallel — see CLAUDE.md #45).
        await startRoles(roleIDs: admission.admittedReady)
        try? await Task.sleep(for: .milliseconds(100))
        return .continueLoop
    }

    private func pauseForIterationLimitIfNeeded(store: TeamEngineStore) -> Bool {
        iterationCount += 1
        guard autoIterationLimit > 0, iterationCount >= autoIterationLimit else { return false }
        let limit = autoIterationLimit
        pausedIterationLimit = limit
        transition(to: .paused)
        onIterationLimitPaused?(limit)
        store.setLastErrorMessageForUI(
            "Run paused: iteration limit (\(limit)) reached. " +
                "Press Resume to continue, or increase 'Auto iterations limit' in Team Settings."
        )
        return true
    }

    private func handleTerminalOrBlockingState(
        run: Run,
        team: Team,
        roleStatuses: [String: RoleExecutionStatus]
    ) async -> Bool {
        if roleStatuses.values.contains(.failed) {
            transition(to: .failed)
            return true
        }
        if !team.isChatMode,
           !AcceptanceService.getPendingAcceptances(roleStatuses: roleStatuses).isEmpty {
            transition(to: .needsAcceptance)
            return true
        }
        if run.steps.contains(where: { $0.status == .needsSupervisorInput }) {
            transition(to: .needsSupervisorInput)
            return true
        }
        if allRolesComplete(roleStatuses: roleStatuses, roles: team.roles, isChatMode: team.isChatMode) {
            await markObserversComplete()
            transition(to: .done)
            return true
        }
        return false
    }

    private func admitPassRoles(
        run: Run,
        teamRoles: [TeamRoleDefinition],
        roleStatuses: [String: RoleExecutionStatus],
        readyRoleIDs: [String],
        store: TeamEngineStore
    ) async -> RoleAdmissionBatch {
        let concurrencyLimit = store.maxConcurrentRoles
        var occupied = occupiedRoleIDs(run: run, roles: teamRoles)
        let parked = parkedRoleIDs(run: run, roles: teamRoles)
        let admittedParked = RoleAdmissionControl.admit(
            candidates: parked, occupied: occupied, limit: concurrencyLimit)
        if !admittedParked.isEmpty {
            await restartParkedRoles(admittedParked, in: run)
            occupied.formUnion(admittedParked)
        }
        let admittedReady = RoleAdmissionControl.admit(
            candidates: readyRoleIDs, occupied: occupied, limit: concurrencyLimit)
        let startableRevisionIDs = roleStatuses.values.contains(.revisionRequested)
            ? Self.startableRevisionRoleIDs(roleStatuses: roleStatuses, roles: teamRoles)
            : []
        let admittedRevision = RoleAdmissionControl.admit(
            candidates: startableRevisionIDs,
            occupied: occupied.union(admittedReady),
            limit: concurrencyLimit)
        publishQueuedRoles(
            Set(readyRoleIDs).subtracting(admittedReady)
                .union(Set(parked).subtracting(admittedParked))
                .union(Set(startableRevisionIDs).subtracting(admittedRevision)))
        let hadCandidates =
            !readyRoleIDs.isEmpty || !parked.isEmpty || !startableRevisionIDs.isEmpty
        let allBlockedBySlots = hadCandidates
            && admittedReady.isEmpty && admittedParked.isEmpty && admittedRevision.isEmpty
        return RoleAdmissionBatch(
            admittedReady: admittedReady,
            admittedRevision: admittedRevision,
            occupied: occupied,
            allBlockedBySlots: allBlockedBySlots
        )
    }

    private func waitForSlotAvailability(occupied: Set<String>) async {
        if lastSlotWaitOccupancy != occupied {
            lastSlotWaitOccupancy = occupied
            iterationCount = 0
        }
        try? await Task.sleep(for: .milliseconds(250))
    }

    private func handleNoReadyRoles(
        run: Run,
        teamRoles: [TeamRoleDefinition],
        roleStatuses: [String: RoleExecutionStatus],
        admission: RoleAdmissionBatch,
        isChatMode: Bool,
        store: TeamEngineStore
    ) async -> RunLoopStepAction {
        if roleStatuses.values.contains(.revisionRequested) {
            let revisionAction = await handleRevisionOnlyPass(
                roleStatuses: roleStatuses, admission: admission, store: store
            )
            if let revisionAction { return revisionAction }
        }
        if roleStatuses.values.contains(.working) || !admission.occupied.isEmpty {
            await waitForWorkingRoles(in: run)
            return .continueLoop
        }
        if isChatMode && Run.activeWorkRoleIDs(roleStatuses: roleStatuses, definitions: teamRoles).isEmpty {
            await markObserversComplete()
            transition(to: .done)
            return .stopLoop
        }
        let stuckRoles = roleStatuses.filter { !$0.value.isComplete && $0.value != .working }
        let names = stuckRoles.keys.sorted().joined(separator: ", ")
        transition(to: .failed)
        store.setLastErrorMessageForUI(
            "Execution stalled: roles [\(names)] blocked. Check artifact dependencies in Team Editor."
        )
        return .stopLoop
    }

    private func handleRevisionOnlyPass(
        roleStatuses: [String: RoleExecutionStatus],
        admission: RoleAdmissionBatch,
        store: TeamEngineStore
    ) async -> RunLoopStepAction? {
        let started = await startRevisionRoles(roleIDs: admission.admittedRevision)
        if !started.isEmpty {
            try? await Task.sleep(for: .milliseconds(100))
            return .continueLoop
        }
        if !roleStatuses.values.contains(.working), admission.occupied.isEmpty {
            let blocked = roleStatuses
                .filter { $0.value == .revisionRequested }
                .keys.sorted().joined(separator: ", ")
            transition(to: .failed)
            store.setLastErrorMessageForUI(
                "Revision stalled: roles [\(blocked)] form a dependency cycle. Check artifact dependencies in Team Editor."
            )
            return .stopLoop
        }
        return nil
    }

    private func waitForWorkingRoles(in run: Run) async {
        var progress: Date?
        for step in run.steps where step.status == .running {
            if progress.map({ step.updatedAt > $0 }) ?? true { progress = step.updatedAt }
        }
        if let progress, progress != lastWorkingWaitProgress {
            lastWorkingWaitProgress = progress
            iterationCount = 0
        }
        try? await Task.sleep(for: .milliseconds(250))
    }

    // MARK: - Helpers

    func allRolesComplete(
        roleStatuses: [String: RoleExecutionStatus],
        roles: [TeamRoleDefinition],
        isChatMode: Bool = false
    ) -> Bool {
        // Chat-mode teams never auto-complete — advisory roles run indefinitely
        if isChatMode { return false }
        // Delegate the "every non-supervisor non-observer role is terminal" check to
        // the shared domain helper so the engine's `.done` condition and the Autovisor's
        // chat-task close condition can't drift apart.
        return Run.activeWorkRoleIDs(roleStatuses: roleStatuses, definitions: roles).isEmpty
    }

    /// Marks all observer roles as .done when the run completes.
    /// Observer roles don't execute steps but should show as complete when task is done.
    func markObserversComplete() async {
        let roles = store?.activeTeam?.roles ?? []
        for role in roles where role.isObserver {
            await store?.updateRoleStatus(roleID: role.id, status: .done)
        }
    }
}
