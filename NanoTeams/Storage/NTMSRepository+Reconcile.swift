import Foundation

// MARK: - Bundled Content Reconcile
//
// Version-bump-triggered pass that brings a work folder's stored teams / roles /
// prompt templates / tools back in line with the bundled definitions (team settings
// only additively — see the invariants below)
// shipped in the current app binary. Called from `migrateIfNeeded` whenever
// `AppVersion.current > state.lastAppliedAppVersion`.
//
// Design invariants:
//  * Scalar fields of system roles (`prompt`, `meetingGuidance`, `toolIDs`, `dependencies`,
//    `icon`, `iconColor`, `iconBackground`, `usePlanningPhase`) are overwritten
//    unconditionally — EXCEPT user-granted MCP entries in `toolIDs` (`MCPToolNaming.isMCPName`:
//    whole-server `mcp__<slug>` and per-tool `mcp__<slug>__<tool>`), which are work-folder
//    grants bound to `servers.json` and are preserved in order after the bundled built-in tools.
//    User customizations to built-in system-role fields are a known
//    trade-off, documented in the plan — inline apply without preview.
//  * Team settings are the user's after first creation: a bump never rewrites a value
//    the Team Settings editor can change (limits, acceptance mode and checkpoints, Ask
//    Supervisor mode, the meetings switch, the coordinator, invitable roles, the
//    hierarchy). The bundle contributes STRUCTURE only — a re-added system role's
//    `reportsTo` edge and its `invitableRoles` membership when the stored set is
//    explicit (empty means "everyone" and is left alone) — and step 5 heals a
//    coordinator that names nobody. A changed bundled default (a new limit, another
//    acceptance mode) therefore reaches only a team created afresh from the template.
//    Until 2026-09-06 a bump reset every setting; until 2026-09-07 all but three, so a
//    user's limits and acceptance choices were lost on every update.
//  * Structural changes are **additive for the USER's entries**: missing system roles and
//    missing system artifacts are added, and nothing the user authored is ever removed.
//    The one exception is a system role the BUNDLE itself retired
//    (`SystemTemplates.retiredSystemRoleIDs`, step 4a): leaving it beside its replacement
//    is not conservatism but duplication — two planners both holding `ask_supervisor`, two
//    engineers both writing to one tree. The invariant protects user data; it was never a
//    promise that a template cannot forget anything.
//  * Tombstones (`team.deletedSystemRoleIDs` / `team.deletedSystemArtifactIDs`)
//    suppress additive resurrection of roles/artifacts the user explicitly
//    removed via the editor.
//  * Teams whose roles are actively executing (any `roleStatus` in
//    `.working`/`.needsAcceptance`/`.revisionRequested`) are deferred so
//    mid-run changes to `role.toolIDs` can't break tool-call authorization — and so
//    is a team whose retirement (step 4a) would orphan a role an UNCLOSED task still
//    holds, in any status (`retiredRoleIDsInUse`): the banner names the task to close.
//    The watermark (`state.lastAppliedAppVersion`) ALWAYS advances — the
//    outstanding work is carried in `state.pendingReconcileTeamIDs` instead,
//    which `bootstrapIfNeeded` retries independently of the version compare.
//    Holding the watermark back would force a full `.allTemplated` pass (and a
//    fresh clobber of every other team's stored prompts) on every launch for as
//    long as one team stayed busy. The advancing site is
//    `NTMSRepository+Bootstrap.swift`'s version gate; the contract is pinned by
//    `NTMSRepositoryReconcileDeferralTests` ("watermark must not flap").

nonisolated extension NTMSRepository {

    struct BundledReconcileResult {
        /// True if any team was mutated (roles/templates/settings/structure).
        /// Caller writes `teams.json` iff this is `true`.
        var touched: Bool
        /// True if the bundled tool merge produced a change.
        /// Caller writes `tools.json` iff this is `true`.
        var toolsTouched: Bool
        /// What could not be applied, and why — for the user-facing banner and
        /// the pending-retry set. See `BundledUpdateReport`.
        var report: BundledUpdateReport

        /// Team IDs owed a scoped retry on the next open.
        var deferredTeamIDs: [NTMSID] { report.deferred.map(\.teamID) }
    }

    /// Apply all bundled-content updates to teams and tools.
    ///
    /// - Parameters:
    ///   - teams: inout — scalar fields, prompt templates and additive structure
    ///     (roles, artifacts, a re-added role's settings entries) are updated in
    ///     place; stored team settings are never rewritten.
    ///   - tools: inout — merged with `ToolDefinitionRecord.defaultDefinitions()`.
    ///   - paths: used for the running-role scan (`internalTasksDir`).
    /// Which teams a pass is allowed to touch.
    enum ReconcileScope {
        /// A version bump: every templated team is re-applied.
        case allTemplated
        /// A retry of teams deferred by an earlier pass. Everything else already
        /// reconciled at this app version and must not be rewritten again.
        case only(Set<NTMSID>)

        func includes(_ team: Team) -> Bool {
            switch self {
            case .allTemplated: return true
            case .only(let ids): return ids.contains(team.id)
            }
        }

        var isFullPass: Bool {
            if case .allTemplated = self { return true }
            return false
        }
    }

    /// Merges a system role's bundled built-in `toolIDs` with any user-granted MCP entries
    /// (`MCPToolNaming.isMCPName`) already stored on the role. Bundled tools come first in
    /// template order, followed by stored MCP grants (`mcp__<slug>` and `mcp__<slug>__<tool>`)
    /// in stored order without duplicates.
    static func reconcileSystemRoleToolIDs(bundled: [String], stored: [String]) -> [String] {
        var seen = Set(bundled)
        var result = bundled
        for id in stored where MCPToolNaming.isMCPName(id) && seen.insert(id).inserted {
            result.append(id)
        }
        return result
    }

    func applyBundledContentUpdates(
        teams: inout [Team],
        tools: inout [ToolDefinitionRecord],
        tasksIndex: TasksIndex,
        activeTeamID: NTMSID?,
        scope: ReconcileScope = .allTemplated,
        paths: NTMSPaths
    ) -> BundledReconcileResult {
        let toolsTouched = Self.mergeToolDefinitionsIfFullPass(tools: &tools, scope: scope)
        let bundledByTemplateID = Self.bundledTeamsByTemplateID()
        let (evidenceByTeam, scanFailure) = resolveScanEvidence(
            teams: teams,
            tasksIndex: tasksIndex,
            activeTeamID: activeTeamID,
            paths: paths,
            bundledByTemplateID: bundledByTemplateID
        )

        var touched = false
        var deferred: [BundledUpdateReport.DeferredTeam] = []
        for index in teams.indices {
            guard !teams[index].isGeneratedPlaceholder,
                  let templateID = teams[index].templateID,
                  scope.includes(teams[index])
            else { continue }

            if let evidence = evidenceByTeam[teams[index].id],
               templateID != AutovisorConstants.teamTemplateID {
                if Self.isReconcilable(teams[index], bundledByTemplateID: bundledByTemplateID) {
                    deferred.append(Self.makeDeferredTeam(team: teams[index], evidence: evidence))
                }
                continue
            }

            if Self.reconcileTeam(
                &teams[index], templateID: templateID, bundledByTemplateID: bundledByTemplateID
            ) {
                touched = true
            }
        }

        return BundledReconcileResult(
            touched: touched,
            toolsTouched: toolsTouched,
            report: BundledUpdateReport(scanFailure: scanFailure, deferred: deferred)
        )
    }

    private static func mergeToolDefinitionsIfFullPass(
        tools: inout [ToolDefinitionRecord],
        scope: ReconcileScope
    ) -> Bool {
        guard scope.isFullPass else { return false }
        let merged = ToolDefinitionRecord.mergeWithDefaults(existing: tools)
        guard merged != tools else { return false }
        tools = merged
        return true
    }

    private static func bundledTeamsByTemplateID() -> [String: Team] {
        var bundledByTemplateID: [String: Team] = [:]
        for team in Team.defaultTeams {
            if let templateID = team.templateID { bundledByTemplateID[templateID] = team }
        }
        // Hidden Autovisor team is indexed explicitly so its manager prompt reconciles on bumps.
        bundledByTemplateID[AutovisorConstants.teamTemplateID] = TeamTemplateFactory.autovisor()
        return bundledByTemplateID
    }

    private static func isReconcilable(
        _ team: Team,
        bundledByTemplateID: [String: Team]
    ) -> Bool {
        guard !team.isGeneratedPlaceholder, let templateID = team.templateID else { return false }
        return bundledByTemplateID[templateID] != nil || SystemTemplates.templateConfigs[templateID] != nil
    }

    private func resolveScanEvidence(
        teams: [Team],
        tasksIndex: TasksIndex,
        activeTeamID: NTMSID?,
        paths: NTMSPaths,
        bundledByTemplateID: [String: Team]
    ) -> ([NTMSID: [RunningRoleEvidence]], BundledUpdateReport.ScanFailure?) {
        switch scanRunningTeamRoles(
            tasksIndex: tasksIndex, teams: teams, activeTeamID: activeTeamID, paths: paths
        ) {
        case .clean(let map):
            return (map, nil)
        case .inconclusive(let taskID, let relativePath, let reason):
            let evidence: [NTMSID: [RunningRoleEvidence]] = Dictionary(
                teams.filter { Self.isReconcilable($0, bundledByTemplateID: bundledByTemplateID) }
                    .map { ($0.id, [RunningRoleEvidence]()) },
                uniquingKeysWith: { first, _ in first }
            )
            return (evidence, .taskFileUnreadable(taskID: taskID, relativePath: relativePath, reason: reason))
        }
    }

    /// Resolves role IDs to display names and folds multiple blocking tasks into one entry.
    private static func makeDeferredTeam(
        team: Team,
        evidence: [RunningRoleEvidence]
    ) -> BundledUpdateReport.DeferredTeam {
        let nameByRoleID = Dictionary(
            team.roles.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first }
        )
        var seen = Set<String>()
        let roleNames = evidence
            .flatMap(\.roleIDs)
            .compactMap { nameByRoleID[$0] }
            .filter { seen.insert($0).inserted }
        let blocking = summarizeBlockingTasks(evidence)
        return BundledUpdateReport.DeferredTeam(
            teamID: team.id,
            teamName: team.name,
            roleNames: roleNames,
            taskID: blocking.first?.taskID ?? -1,
            taskTitle: blocking.first?.taskTitle ?? "",
            otherBlockingTaskCount: max(0, blocking.count - 1),
            reason: blocking.reason
        )
    }

    private static func summarizeBlockingTasks(
        _ evidence: [RunningRoleEvidence]
    ) -> (first: RunningRoleEvidence?, count: Int, reason: BundledUpdateReport.DeferralReason) {
        var firstAny: RunningRoleEvidence?
        var firstRetirement: RunningRoleEvidence?
        var anyTasks = Set<Int>()
        var retirementTasks = Set<Int>()
        for item in evidence {
            firstAny = firstAny ?? item
            anyTasks.insert(item.taskID)
            if item.reason == .retiredRoleInUnclosedTask {
                firstRetirement = firstRetirement ?? item
                retirementTasks.insert(item.taskID)
            }
        }
        guard let retirement = firstRetirement else {
            return (firstAny, anyTasks.count, .busy)
        }
        return (retirement, retirementTasks.count, .retiredRoleInUnclosedTask)
    }

    private static func reconcileTeam(
        _ team: inout Team,
        templateID: String,
        bundledByTemplateID: [String: Team]
    ) -> Bool {
        var changed = reconcileSystemRoles(
            in: &team,
            templateID: templateID,
            bundledTeam: bundledByTemplateID[templateID]
        )
        if reconcilePromptTemplates(in: &team, templateID: templateID) { changed = true }
        if let bundledTeam = bundledByTemplateID[templateID],
           reconcileTeamStructure(in: &team, bundledTeam: bundledTeam) {
            changed = true
        }
        if team.healMeetingCoordinator() { changed = true }
        if changed { team.updatedAt = MonotonicClock.shared.now() }
        return changed
    }

    private static func reconcileSystemRoles(
        in team: inout Team,
        templateID: String,
        bundledTeam: Team?
    ) -> Bool {
        guard let bundledTeam else { return false }
        let bundledRolesBySystemID = Dictionary(
            uniqueKeysWithValues: bundledTeam.roles.compactMap { role in
                role.systemRoleID.map { ($0, role) }
            }
        )
        var changed = false
        for roleIndex in team.roles.indices where team.roles[roleIndex].isSystemRole {
            guard let systemID = team.roles[roleIndex].systemRoleID,
                  let bundled = bundledRolesBySystemID[systemID]
            else { continue }
            if reconcileSingleSystemRole(
                &team.roles[roleIndex],
                bundled: bundled,
                isAutovisor: templateID == AutovisorConstants.teamTemplateID
            ) {
                changed = true
            }
        }
        return changed
    }

    private static func reconcileSingleSystemRole(
        _ role: inout TeamRoleDefinition,
        bundled: TeamRoleDefinition,
        isAutovisor: Bool
    ) -> Bool {
        let nextToolIDs = isAutovisor
            ? reconcileAutovisorToolIDs(stored: role.toolIDs, bundled: bundled.toolIDs)
            : reconcileSystemRoleToolIDs(bundled: bundled.toolIDs, stored: role.toolIDs)
        guard systemRoleDiffers(role, from: bundled, nextToolIDs: nextToolIDs) else { return false }
        role.prompt = bundled.prompt
        role.meetingGuidance = bundled.meetingGuidance
        role.toolIDs = nextToolIDs
        role.dependencies = bundled.dependencies
        role.icon = bundled.icon
        role.iconColor = bundled.iconColor
        role.iconBackground = bundled.iconBackground
        role.usePlanningPhase = bundled.usePlanningPhase
        role.updatedAt = MonotonicClock.shared.now()
        return true
    }

    private static func reconcileAutovisorToolIDs(stored: [String], bundled: [String]) -> [String] {
        let storedSet = Set(stored)
        let bundledSet = Set(bundled)
        var toolIDs = stored
        for group in AutovisorConstants.managerOptionalToolGroups
            where storedSet.isDisjoint(with: group) {
            toolIDs.append(contentsOf: group.filter { bundledSet.contains($0) })
        }
        return toolIDs
    }

    private static func systemRoleDiffers(
        _ role: TeamRoleDefinition,
        from bundled: TeamRoleDefinition,
        nextToolIDs: [String]
    ) -> Bool {
        role.prompt != bundled.prompt
            || role.meetingGuidance != bundled.meetingGuidance
            || role.toolIDs != nextToolIDs
            || role.dependencies != bundled.dependencies
            || role.icon != bundled.icon
            || role.iconColor != bundled.iconColor
            || role.iconBackground != bundled.iconBackground
            || role.usePlanningPhase != bundled.usePlanningPhase
    }

    private static func reconcilePromptTemplates(in team: inout Team, templateID: String) -> Bool {
        guard let config = SystemTemplates.templateConfigs[templateID] else { return false }
        var changed = false
        if team.systemPromptTemplate != config.system {
            team.systemPromptTemplate = config.system
            changed = true
        }
        if team.consultationPromptTemplate != config.consultation {
            team.consultationPromptTemplate = config.consultation
            changed = true
        }
        if team.meetingPromptTemplate != config.meeting {
            team.meetingPromptTemplate = config.meeting
            changed = true
        }
        return changed
    }

    private static func reconcileTeamStructure(in team: inout Team, bundledTeam: Team) -> Bool {
        let chairWasRetired = isChairRetired(in: team)
        var changed = retireDroppedSystemRoles(in: &team)
        if addMissingSystemRoles(in: &team, from: bundledTeam) { changed = true }
        if syncSystemArtifacts(in: &team, from: bundledTeam) { changed = true }
        if restoreRetiredChairIfNeeded(in: &team, from: bundledTeam, chairWasRetired: chairWasRetired) {
            changed = true
        }
        if pruneOrphanSystemArtifacts(in: &team, bundled: bundledTeam) { changed = true }
        let nextLayout = TeamGraphLayoutCalculator.mergeLayout(existing: team.graphLayout, roles: team.roles)
        if nextLayout != team.graphLayout {
            team.graphLayout = nextLayout
            changed = true
        }
        return changed
    }

    private static func isChairRetired(in team: Team) -> Bool {
        team.settings.meetingCoordinatorRoleID
            .flatMap { id in team.roles.first { $0.id == id } }
            .flatMap(\.systemRoleID)
            .map(SystemTemplates.retiredSystemRoleIDs.contains) == true
    }

    private static func retireDroppedSystemRoles(in team: inout Team) -> Bool {
        let retiredIDs = team.roles
            .filter { $0.systemRoleID.map(SystemTemplates.retiredSystemRoleIDs.contains) == true }
            .map(\.id)
        guard !retiredIDs.isEmpty else { return false }
        for roleID in retiredIDs { team.retireSystemRole(roleID) }
        return true
    }

    private static func addMissingSystemRoles(in team: inout Team, from bundledTeam: Team) -> Bool {
        let storedSystemRoleIDs = Set(team.roles.compactMap(\.systemRoleID))
        let tombstonedRoles = Set(team.deletedSystemRoleIDs)
        var changed = false
        for bundledRole in bundledTeam.roles where bundledRole.isSystemRole {
            guard let systemID = bundledRole.systemRoleID,
                  !storedSystemRoleIDs.contains(systemID),
                  !tombstonedRoles.contains(systemID)
            else { continue }
            team.roles.append(bundledRole)
            if let supervisorID = bundledTeam.settings.hierarchy.reportsTo[bundledRole.id] {
                team.settings.hierarchy.reportsTo[bundledRole.id] = supervisorID
            }
            if !bundledRole.isSupervisor, !team.settings.invitableRoles.isEmpty {
                team.settings.invitableRoles.insert(bundledRole.id)
            }
            changed = true
        }
        return changed
    }

    private static func syncSystemArtifacts(in team: inout Team, from bundledTeam: Team) -> Bool {
        let tombstonedArtifacts = Set(team.deletedSystemArtifactIDs)
        var changed = false
        for bundledArtifact in bundledTeam.artifacts where bundledArtifact.isSystemArtifact {
            if tombstonedArtifacts.contains(bundledArtifact.id) { continue }
            guard let artifactIndex = team.artifacts.firstIndex(where: { $0.id == bundledArtifact.id }) else {
                team.artifacts.append(bundledArtifact)
                changed = true
                continue
            }
            if systemArtifactDiffers(team.artifacts[artifactIndex], from: bundledArtifact) {
                team.artifacts[artifactIndex] = bundledArtifact
                changed = true
            }
        }
        return changed
    }

    private static func systemArtifactDiffers(_ stored: TeamArtifact, from bundled: TeamArtifact) -> Bool {
        stored.name != bundled.name
            || stored.icon != bundled.icon
            || stored.mimeType != bundled.mimeType
            || stored.description != bundled.description
            || stored.isSystemArtifact != bundled.isSystemArtifact
    }

    private static func restoreRetiredChairIfNeeded(
        in team: inout Team,
        from bundledTeam: Team,
        chairWasRetired: Bool
    ) -> Bool {
        guard chairWasRetired,
              let bundledChairSystemID = bundledTeam.settings.meetingCoordinatorRoleID
                  .flatMap({ id in bundledTeam.roles.first { $0.id == id } })
                  .flatMap(\.systemRoleID),
              let stored = team.roles.first(where: { $0.systemRoleID == bundledChairSystemID }),
              team.settings.meetingCoordinatorRoleID != stored.id
        else { return false }
        team.settings.meetingCoordinatorRoleID = stored.id
        return true
    }

    // MARK: - Orphan system artifact prune

    /// Removes system artifacts (`isSystemArtifact == true`) whose name is no
    /// longer in the bundled team AND that no role / setting references.
    /// Custom (`isSystemArtifact == false`) artifacts and any artifact still
    /// referenced by a role's dependencies or by `supervisorRequiredArtifacts`
    /// are preserved. Returns `true` iff at least one artifact was removed.
    ///
    /// Safety: this runs AFTER the role-dependency reconcile (step 1) inside
    /// `applyBundledContentUpdates`, so the reference scan reflects
    /// post-reconcile dependencies — orphans here are truly dead. Custom roles
    /// the user added that still depend on the legacy name are protected via
    /// the reference scan.
    static func pruneOrphanSystemArtifacts(in team: inout Team, bundled: Team) -> Bool {
        let bundledArtifactNames = Set(bundled.artifacts.map(\.name))
        // `supervisorRequiredArtifacts` is a computed property on `Team`
        // (derived from the Supervisor role's `requiredArtifacts`). The role
        // loop below already covers it via `dependencies.requiredArtifacts`,
        // but reading it explicitly here documents the intent.
        var referencedNames = Set(team.supervisorRequiredArtifacts)
        for r in team.roles {
            referencedNames.formUnion(r.dependencies.requiredArtifacts)
            referencedNames.formUnion(r.dependencies.producesArtifacts)
        }
        let prePruneCount = team.artifacts.count
        team.artifacts.removeAll { art in
            art.isSystemArtifact
                && !bundledArtifactNames.contains(art.name)
                && !referencedNames.contains(art.name)
        }
        return team.artifacts.count != prePruneCount
    }

    // MARK: - Running-role scan

    /// One task that pins a team as busy, with enough detail for the user-facing
    /// message. `roleIDs` (not names) because the scan has no roster — the
    /// reconcile loop, which does, resolves them (GRASP Information Expert).
    struct RunningRoleEvidence: Hashable {
        let taskID: Int
        let taskTitle: String
        let roleIDs: [String]
        var reason: BundledUpdateReport.DeferralReason = .busy
    }

    /// The retired roles (`SystemTemplates.retiredSystemRoleIDs`) an UNCLOSED task's last
    /// run still references — by a step or by a role status, in any status at all.
    ///
    /// A second reason to defer a team, beside `busyRoleIDs`, and deliberately not a
    /// widening of it: that predicate is "a live tool loop", pinned narrow so a paused or
    /// finished task can never freeze its team's prompts. This one is "step 4a would delete
    /// a role this task still holds", and the harm is different in kind. Retiring the
    /// definition under a task leaves its steps orphaned: a `.paused` step of a role no
    /// longer on the roster pins the derived status at Paused with nothing to resume
    /// (`parkedRoleIDs` restarts `.working` roles only, and status recovery demotes the
    /// parked one to `.idle`), and a `.done` step's ARTIFACTS stay in the run's produced
    /// pool — `computeProducedArtifactNames` reads every `.done` step regardless of
    /// roster — so the retired engineer's "Implementation Notes" makes the new Diff
    /// Reviewer ready in wave 1, on notes the new engineer never wrote, and
    /// `hasBlockingUpstream` cannot see it because the roster's producer of that artifact
    /// is a role with no status. The only sanctioned cleanup for a roster change under a
    /// task destroys the run (`switchTeam`); deferring until the task is closed destroys
    /// nothing and names the task.
    nonisolated static func retiredRoleIDsInUse(
        _ task: NTMSTask, retiredRoleIDs: Set<String>
    ) -> [String] {
        guard !retiredRoleIDs.isEmpty, task.closedAt == nil, let run = task.runs.last else {
            return []
        }
        var referenced = Set(run.steps.map(\.effectiveRoleID))
        referenced.formUnion(run.roleStatuses.keys)
        return referenced.intersection(retiredRoleIDs).sorted()
    }

    enum RunningTeamsScanResult {
        /// Scan completed cleanly. Empty map means "no active roles anywhere".
        case clean([NTMSID: [RunningRoleEvidence]])
        /// Scan could not complete because a task file could not be READ. Caller
        /// must fail-closed and defer — reconcile must not overwrite
        /// `role.toolIDs` while we cannot prove the role is idle.
        ///
        /// Carries the offending task and the reason so the caller can tell the
        /// user which file to repair; a bare case left this as a `print` nobody
        /// ever sees, and the resulting block is permanent.
        case inconclusive(taskID: Int, relativePath: String, reason: String)
    }

    /// Does this task hold a role that could be running a LIVE tool loop right now?
    ///
    /// True only for a `.working` role whose step is `.running` or
    /// `.needsSupervisorInput`.
    ///
    /// ## Why exactly this set — the self-heal contract
    ///
    /// Deferral is only ever meant to be temporary; the banner promises "will
    /// retry on next open". That promise holds only if something HEALS the
    /// status, and the healers are `openWorkFolder` (active task only) and
    /// `recoverStaleStatusesAcrossIndex`, which filters on the *derived summary*
    /// status being `.running` / `.needsSupervisorInput`.
    ///
    /// This set is exactly what `StatusRecoveryService` parks — step → `.paused`,
    /// role → `.idle` — which is exactly the set whose derived summary status is
    /// sweepable. Widening it breaks the promise and turns a deferral into a
    /// PERMANENT freeze:
    ///
    ///  * `.working` + `.paused` step derives `.paused`, which the sweep skips —
    ///    and `pauseRun` leaves precisely that pair behind, since it moves steps
    ///    to `.paused` and never touches `roleStatuses`.
    ///  * `.needsAcceptance` / `.revisionRequested` are `.noAction` in
    ///    `RoleStepReconciler` (live Supervisor gates), so recovery will never
    ///    heal them at all. Neither holds a tool loop: the first has a terminal
    ///    step, the second is re-run only after the folder is open.
    ///  * A `.pending` or absent step has not started, so it builds a fresh
    ///    schema from whatever `toolIDs` says when it does. Counting it busy is
    ///    also unsafe: paired with a `.paused` sibling the task derives `.paused`
    ///    and drops out of the sweep.
    ///
    /// `ReconcileDeferralEquivalenceTests` pins the subset relation directly, so
    /// a future widening fails loudly instead of silently freezing a folder.
    ///
    /// Only `runs.last` is examined. Earlier runs legitimately retain
    /// `.needsAcceptance` / `.revisionRequested` forever (`StatusRecoveryService`
    /// collapses historical `.needsAcceptance` to `.done` but never revisits the
    /// rest), so scanning them would MANUFACTURE permanent deferrals.
    nonisolated static func pinsTeamAsBusy(_ task: NTMSTask) -> Bool {
        !busyRoleIDs(task).isEmpty
    }

    /// The roles making `pinsTeamAsBusy` true, sorted for a stable message.
    /// Empty ⟺ the task does not pin its team.
    nonisolated static func busyRoleIDs(_ task: NTMSTask) -> [String] {
        // A closed task cannot be executing: `closeTask` is the only writer of
        // `closedAt`, `resumeRun` refuses to revive a closed task, and
        // `createNewRun` / `restartRole` clear it before anything goes live.
        // This also covers legacy files closed by a build whose close pass only
        // finalized `.needsAcceptance`, which strand a `.working` role behind
        // `closedAt` where nothing ever sweeps it.
        guard task.closedAt == nil else { return [] }
        guard let run = task.runs.last else { return [] }

        let stepByRole = run.stepsByRoleBaseID()
        return run.roleStatuses.compactMap { roleID, status -> String? in
            guard status == .working else { return nil }
            switch stepByRole[roleID]?.status {
            case .running, .needsSupervisorInput: return roleID
            default: return nil
            }
        }
        // `roleStatuses` is a Dictionary, so iteration order varies per process.
        // Sorting keeps the banner text stable across launches.
        .sorted()
    }

    /// Identifies team IDs that have at least one role holding a live tool loop
    /// (see `pinsTeamAsBusy` for the predicate and why it is this narrow).
    ///
    /// The index is passed IN rather than read here: `openOrCreateWorkFolder`
    /// loads it through `loadOrRecoverFile`, which backs up and resets a corrupt
    /// `tasks_index.json`. Reading it independently (as this used to) meant a
    /// corrupt index poisoned the whole pass for one open even though the very
    /// same open was about to recover it three lines later.
    func scanRunningTeamRoles(
        tasksIndex: TasksIndex,
        teams: [Team],
        activeTeamID: NTMSID?,
        paths: NTMSPaths
    ) -> RunningTeamsScanResult {
        let teamsByID = Dictionary(teams.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        // Mirror `WorkFolderProjection.activeTeam`: a stored id that no longer
        // resolves falls back to the first team, so resolving against the raw
        // stored id would disagree with what the app actually runs.
        let effectiveActiveTeam = activeTeamID.flatMap { teamsByID[$0] } ?? teams.first

        var running: [NTMSID: [RunningRoleEvidence]] = [:]
        // One hop map for the whole sweep — per-entry `ancestorIDs(of:)` would
        // rebuild it per row, making this loop O(tasks²).
        let links = tasksIndex.parentLinks()
        for entry in tasksIndex.tasks {
            let ancestors = tasksIndex.ancestorIDs(of: entry.id, links: links)
            let taskURL = paths.taskJSON(taskID: entry.id, ancestors: ancestors)
            guard fileManager.fileExists(atPath: taskURL.path) else { continue }
            let task: NTMSTask
            do {
                task = try store.read(NTMSTask.self, from: taskURL)
            } catch let error as DecodingError {
                // Fail OPEN for this one task. A task.json that won't DECODE
                // cannot be executing: `loadTask` uses this same `store.read`,
                // `ensureTaskLoaded` surfaces the error and returns false, and
                // both `createNewRun` and `resumeRun` bail on
                // `guard let task = loadedTask(taskID)`. So no role inside it can
                // hold a live tool loop — it cannot be what deferral protects.
                //
                // Nothing ever auto-recovers an individual task.json (unlike the
                // index), so poisoning the whole pass for it froze bundled
                // updates for EVERY team in the folder, permanently.
                print("[NTMSRepository] WARNING: task \(entry.id) task.json is undecodable — "
                    + "skipping it in the reconcile scan (it cannot be running): \(error)")
                continue
            } catch {
                // An I/O error (permissions, unmounted volume, transient read)
                // says NOTHING about the file's contents — the task may be fine
                // and running. Stay fail-closed.
                print("[NTMSRepository] WARNING: task.json for task \(entry.id) "
                    + "unreadable during reconcile scan — deferring team updates (\(error))")
                return .inconclusive(
                    taskID: entry.id,
                    relativePath: paths.relativePathFromProjectRoot(for: taskURL),
                    reason: error.localizedDescription
                )
            }
            // Same order the engine, the LLM services and the deletion guard use.
            guard let teamID = TeamResolution.resolveTeamID(
                task: task,
                teamProvider: { teamsByID[$0] },
                activeTeam: effectiveActiveTeam
            ) else { continue }

            let busyRoleIDs = Self.busyRoleIDs(task)
            if !busyRoleIDs.isEmpty {
                running[teamID, default: []].append(
                    RunningRoleEvidence(
                        taskID: task.id, taskTitle: task.title, roleIDs: busyRoleIDs
                    )
                )
            }
            // The second reason, evaluated against the team as STORED — the retired
            // definitions are still on its roster at scan time, which is what makes them
            // resolvable to ids here.
            let retiredIDs = Set(
                (teamsByID[teamID]?.roles ?? [])
                    .filter { $0.systemRoleID.map(SystemTemplates.retiredSystemRoleIDs.contains) == true }
                    .map(\.id))
            let retiredInUse = Self.retiredRoleIDsInUse(task, retiredRoleIDs: retiredIDs)
            if !retiredInUse.isEmpty {
                running[teamID, default: []].append(
                    RunningRoleEvidence(
                        taskID: task.id, taskTitle: task.title, roleIDs: retiredInUse,
                        reason: .retiredRoleInUnclosedTask
                    )
                )
            }
        }

        return .clean(running)
    }

    // MARK: - Generated-placeholder chat mode

    /// Self-healing migration for the Generated Team placeholder's vacuous chat mode.
    ///
    /// Until `Team.seedChatModeForNewTask` existed, `createTask` seeded
    /// `NTMSTask.storedIsChatMode` from `team.isChatMode`, which is trivially `true` for
    /// the roleless placeholder. `storedIsChatMode` has no failure-path writer, so any
    /// generated task whose generation failed, was cancelled, or never ran carries that
    /// lie forever — reporting `chat_mode: true` to the Autovisor (whose role prompt
    /// answers that with `control_task close`), masking `.needsSupervisorAcceptance`
    /// behind `.running`, and routing `manage_role accept` to `.finishChatRole` on a real
    /// build role.
    ///
    /// Heals BOTH surfaces in one pass — `task.json` (what every later load reads) and the
    /// `tasks_index.json` entry (what `list_tasks` reads for tasks nobody opens). The
    /// stale-status sweep is NOT a usable seam for this: it only visits `.running` /
    /// `.needsSupervisorInput` entries, and a failed generation derives `.failed` while a
    /// cancelled one derives `.paused`. Writing only the index would be worse than nothing
    /// — `updateTaskOnly` recomputes the row from `toSummary()`, so the first later
    /// `mutateTask` would restore the lie.
    ///
    /// NARROW by construction: it only ever turns `true` into `false`, and only when the
    /// task's effective team IS the placeholder. It deliberately does NOT re-sync
    /// `storedIsChatMode` against the team in general — chat mode is snapshotted at
    /// creation and re-synced only by `adoptGeneratedTeam` and `switchTeam`, and
    /// broadening it here would flip acceptance semantics under a task whose team was
    /// merely edited.
    ///
    /// Team identity comes from `TeamResolution.resolveTeamID` — the same order the
    /// engine, the LLM services and the deletion guard use. Its first rung short-circuits
    /// on `generatedTeam`, so an adopted task can never be touched.
    ///
    /// Fail-open per task, matching `scanRunningTeamRoles`: an undecodable or unwritable
    /// `task.json` is skipped WITHOUT marking its index entry healed, so the two never
    /// diverge and the next open retries.
    ///
    /// Idempotent — after one healing open, the candidate filter matches nothing.
    ///
    /// - Returns: `true` iff `tasksIndex` was mutated, so the caller knows to write it.
    func normalizeGeneratedPlaceholderChatMode(
        tasksIndex: inout TasksIndex,
        teams: [Team],
        activeTeamID: NTMSID?,
        paths: NTMSPaths
    ) -> Bool {
        let placeholderIDs = Set(teams.filter(\.isGeneratedPlaceholder).map(\.id))
        let teamsByID = Dictionary(teams.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        // Mirror `WorkFolderProjection.activeTeam` exactly as `scanRunningTeamRoles` does:
        // a stored id that no longer resolves falls back to the first team, so resolving
        // against the raw stored id would disagree with what the app actually runs.
        let effectiveActiveTeam = activeTeamID.flatMap { teamsByID[$0] } ?? teams.first

        // Index-decisive candidacy (tri-state, CLAUDE.md #91): `.decidedClear`
        // rows cost no I/O at all; `.unknown` rows (written before the mirrored
        // fields existed) pay ONE read and are converged below, so they decide
        // from the index on every later open.
        let resolvableTeamIDs = Set(teamsByID.keys)
        let activeTeamIsPlaceholder = effectiveActiveTeam.map { placeholderIDs.contains($0.id) } ?? false
        // Snapshot the indices first so the loop never mutates the array it iterates.
        let candidates = tasksIndex.tasks.indices.filter {
            tasksIndex.tasks[$0].placeholderChatCandidacy(
                placeholderTeamIDs: placeholderIDs,
                resolvableTeamIDs: resolvableTeamIDs,
                activeTeamIsPlaceholder: activeTeamIsPlaceholder
            ) != .decidedClear
        }
        guard !candidates.isEmpty else { return false }

        var changed = false
        // Same per-sweep hop map as `scanRunningTeamRoles` — see the comment there.
        let links = tasksIndex.parentLinks()
        for i in candidates {
            let entry = tasksIndex.tasks[i]
            let ancestors = tasksIndex.ancestorIDs(of: entry.id, links: links)
            let taskURL = paths.taskJSON(taskID: entry.id, ancestors: ancestors)
            if healPlaceholderChatEntry(
                at: i, taskURL: taskURL, tasksIndex: &tasksIndex,
                teamsByID: teamsByID, placeholderIDs: placeholderIDs,
                effectiveActiveTeam: effectiveActiveTeam)
            {
                changed = true
            }
        }
        return changed
    }

    private func healPlaceholderChatEntry(
        at index: Int,
        taskURL: URL,
        tasksIndex: inout TasksIndex,
        teamsByID: [NTMSID: Team],
        placeholderIDs: Set<NTMSID>,
        effectiveActiveTeam: Team?
    ) -> Bool {
        let entry = tasksIndex.tasks[index]
        guard fileManager.fileExists(atPath: taskURL.path) else { return false }

        let task: NTMSTask
        do {
            task = try store.read(NTMSTask.self, from: taskURL)
        } catch {
            // Fail OPEN, for BOTH decode and I/O failures — unlike the reconcile scan
            // there is nothing to protect by failing closed. Skipping leaves the entry
            // untouched, so the next open retries it.
            print("[NTMSRepository] WARNING: task \(entry.id) task.json unreadable — "
                + "skipping the generated-placeholder chat-mode heal: \(error)")
            return false
        }

        guard task.isChatMode,
              let resolved = TeamResolution.resolveTeamID(
                  task: task,
                  teamProvider: { teamsByID[$0] },
                  activeTeam: effectiveActiveTeam
              ),
              placeholderIDs.contains(resolved)
        else {
            // The read was PAID and the verdict is "not a candidate" — converge
            // the row so this task decides from the index on every later open
            // instead of re-paying the read forever (an `.unknown` legacy row
            // gains the mirrored fields here; a stale `.decidedCandidate` row
            // gains the facts that cleared it). Same expression `updateTaskOnly`
            // uses, so the surfaces can't drift.
            let refreshed = Self.refreshedSummary(for: task, preservingFrom: tasksIndex.tasks[index])
            guard tasksIndex.tasks[index] != refreshed else { return false }
            tasksIndex.tasks[index] = refreshed
            return true
        }

        var healed = task
        healed.setStoredChatMode(false)
        do {
            try store.write(healed, to: taskURL)
        } catch {
            // Do NOT touch the index when the blob write failed — the two must never
            // disagree about which surface has been healed.
            print("[NTMSRepository] WARNING: could not rewrite task \(entry.id) task.json "
                + "for the generated-placeholder chat-mode heal: \(error)")
            return false
        }
        // The same expression `updateTaskOnly` uses, so the two can't drift —
        // except the supervisor field on a raw-read split task (see the
        // convergence branch above for why `false` must not be recomputed).
        tasksIndex.tasks[index] = Self.refreshedSummary(for: healed, preservingFrom: tasksIndex.tasks[index])
        return true
    }

    private static func refreshedSummary(
        for task: NTMSTask, preservingFrom existing: TaskSummary
    ) -> TaskSummary {
        var refreshed = task.toSummary()
        if !task.streamsHydrated {
            // Raw read of a split task: its stream arrays are empty on
            // disk, so the recomputed supervisor-wait facts would be a
            // false NEGATIVE — and writing `false`/`0` over a true row
            // wipes persisted seen-state (#91). Keep the row's answers.
            //
            // Which fields those are lives on `preserveSupervisorWaitFacts`, not
            // spelled out at each of the two seams: the flag and the count are one
            // fact in two shapes, and a seam that patched one would leave a row
            // claiming "waiting" beside a count of zero.
            //
            // The list is per FIELD, not per row: `hasRolesAwaitingAcceptance`
            // is deliberately absent because it reads `run.roleStatuses` and
            // `step.effectiveRoleID`, which the split does not strip (it takes
            // only the four per-step stream arrays), so it recomputes faithfully
            // here. That is a property of what `splittingStreams` strips and can
            // change, so it is pinned rather than trusted.
            refreshed.preserveSupervisorWaitFacts(from: existing)
        }
        return refreshed
    }
}
