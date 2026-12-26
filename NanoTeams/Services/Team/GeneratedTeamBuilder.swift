import Foundation

/// Builds a fully-configured `Team` from a `GeneratedTeamConfig` DTO produced by the LLM.
nonisolated enum GeneratedTeamBuilder {

    /// Outcome of a build: the team plus any non-fatal warnings (e.g. unknown tool
    /// names that were silently dropped — surfaced so the orchestrator can show them
    /// to the Supervisor).
    struct BuildResult {
        let team: Team
        let warnings: [String]
    }

    /// Builds a `Team` from the LLM-provided configuration. Filters out any LLM
    /// `Supervisor`-named role (added automatically) and unknown tool names; both
    /// are reported via `BuildResult.warnings`.
    /// The team ID gets a short random suffix so multiple generations with the same
    /// name don't collide.
    static func build(from config: GeneratedTeamConfig) -> BuildResult {
        let teamSeed = NTMSID.from(name: config.name)
        let uniqueSuffix = String(UUID().uuidString.prefix(8))
        var warnings: [String] = []

        // Drop file-shaped artifact names (see `stripFileShapedArtifactNames`).
        let cleanup = stripFileShapedArtifactNames(from: config)
        warnings.append(contentsOf: cleanup.warnings)
        let cleanedConfig = cleanup.config

        let supervisorRole = makeSupervisorRole(
            for: cleanedConfig, teamSeed: teamSeed, warnings: &warnings
        )
        var roles = [supervisorRole] + buildWorkerRoles(from: cleanedConfig, warnings: &warnings)
        promoteObserverChatRolesIfNeeded(
            roles: &roles,
            supervisorRequires: supervisorRole.dependencies.requiredArtifacts,
            warnings: &warnings
        )
        let artifacts = buildTeamArtifacts(from: cleanedConfig, teamSeed: teamSeed)
        let settings = buildTeamSettings(
            roles: roles, supervisorRoleID: supervisorRole.id, config: cleanedConfig
        )
        let team = Team(
            id: NTMSID.from(name: "\(teamSeed)_gen_\(uniqueSuffix)"),
            name: cleanedConfig.name,
            description: cleanedConfig.description,
            systemPromptTemplate: Self.generatedSystemPromptTemplate,
            roles: roles,
            artifacts: artifacts,
            settings: settings,
            graphLayout: TeamGraphLayout.autoLayout(for: roles)
        )
        return BuildResult(team: team, warnings: warnings)
    }

    private static func makeSupervisorRole(
        for config: GeneratedTeamConfig,
        teamSeed: String,
        warnings: inout [String]
    ) -> TeamRoleDefinition {
        let supervisorTemplate = SystemTemplates.roles["supervisor"]!
        var supervisorRole = SystemTemplates.createRole(from: supervisorTemplate, teamSeed: teamSeed)
        let rolesProducing = Set(config.roles.flatMap(\.producesArtifacts))
        var filteredRequires: [String] = []
        var unproducedRequires: [String] = []
        for name in config.supervisorRequires {
            if rolesProducing.contains(name) || name == SystemTemplates.supervisorTaskArtifactName {
                filteredRequires.append(name)
            } else {
                unproducedRequires.append(name)
            }
        }
        supervisorRole.dependencies.requiredArtifacts = filteredRequires
        if !unproducedRequires.isEmpty {
            warnings.append(
                "Dropped \(unproducedRequires.count) supervisor requirement(s) that no role produces: \(unproducedRequires.joined(separator: ", "))."
            )
        }
        return supervisorRole
    }

    private static func buildWorkerRoles(
        from config: GeneratedTeamConfig,
        warnings: inout [String]
    ) -> [TeamRoleDefinition] {
        let llmSupervisors = config.roles.filter { isSupervisorName($0.name) }
        if !llmSupervisors.isEmpty {
            warnings.append(
                "Ignored \(llmSupervisors.count) LLM-emitted Supervisor role(s) — Supervisor is added automatically."
            )
        }
        return config.roles
            .filter { !isSupervisorName($0.name) }
            .map { buildSingleWorkerRole(from: $0, warnings: &warnings) }
    }

    private static func buildSingleWorkerRole(
        from roleConfig: GeneratedTeamConfig.RoleConfig,
        warnings: inout [String]
    ) -> TeamRoleDefinition {
        var (validTools, dropped) = validateToolNames(roleConfig.tools)
        let validToolSet = Set(validTools)
        if validToolSet.contains(ToolNames.readFile), !validToolSet.contains(ToolNames.readLines) {
            validTools.append(ToolNames.readLines)
        }
        if !dropped.isEmpty {
            warnings.append(
                "Role '\(roleConfig.name)': dropped unknown tool(s) \(dropped.joined(separator: ", "))."
            )
        }
        if validTools.isEmpty, !roleConfig.producesArtifacts.isEmpty {
            warnings.append(
                "Role '\(roleConfig.name)' must produce "
                    + "\(roleConfig.producesArtifacts.joined(separator: ", "))"
                    + " but was given no tools — it can submit an artifact without being able "
                    + "to read or change anything. Add tools to it in the Team Editor."
            )
        }
        var role = TeamRoleDefinition(
            id: UUID().uuidString,
            name: roleConfig.name,
            prompt: roleConfig.prompt,
            toolIDs: validTools,
            usePlanningPhase: roleConfig.usePlanningPhase ?? false,
            dependencies: RoleDependencies(
                requiredArtifacts: roleConfig.requiresArtifacts,
                producesArtifacts: roleConfig.producesArtifacts
            )
        )
        if let icon = roleConfig.icon { role.icon = icon }
        if let background = roleConfig.iconBackground { role.iconBackground = background }
        return role
    }

    private static func promoteObserverChatRolesIfNeeded(
        roles: inout [TeamRoleDefinition],
        supervisorRequires: [String],
        warnings: inout [String]
    ) {
        let workerRoles = roles.filter { !$0.isSupervisor }
        guard supervisorRequires.isEmpty, !workerRoles.isEmpty, workerRoles.allSatisfy(\.isObserver) else {
            return
        }
        for index in roles.indices where !roles[index].isSupervisor {
            roles[index].dependencies.requiredArtifacts = [SystemTemplates.supervisorTaskArtifactName]
        }
        warnings.append(
            "Chat-mode team where no role could execute: every role had neither inputs nor outputs, "
                + "so the engine would have skipped them all. Each now requires the Supervisor Task and "
                + "takes part in the chat."
        )
    }

    private static func buildTeamArtifacts(
        from config: GeneratedTeamConfig,
        teamSeed: String
    ) -> [TeamArtifact] {
        var artifacts: [TeamArtifact] = []
        let supervisorTaskArtifactName = SystemTemplates.supervisorTaskArtifactName
        if let template = SystemTemplates.artifacts[supervisorTaskArtifactName] {
            artifacts.append(SystemTemplates.createArtifact(from: template, teamSeed: teamSeed))
        }
        for artifactConfig in config.artifacts {
            artifacts.append(TeamArtifact(
                id: TeamArtifact.slugify(artifactConfig.name),
                name: artifactConfig.name,
                icon: artifactConfig.icon ?? "doc.text",
                mimeType: "text/markdown",
                description: artifactConfig.description
            ))
        }
        return artifacts
    }

    private static func buildTeamSettings(
        roles: [TeamRoleDefinition],
        supervisorRoleID: String,
        config: GeneratedTeamConfig
    ) -> TeamSettings {
        let nonSupervisorRoles = roles.filter { !$0.isSupervisor }
        var reportsTo: [String: String] = [:]
        for role in nonSupervisorRoles where !role.hasDelegationConfigured {
            reportsTo[role.id] = supervisorRoleID
        }
        return TeamSettings(
            hierarchy: TeamHierarchy(reportsTo: reportsTo),
            meetingCoordinatorRoleID: TeamSettings.defaultCoordinatorID(among: roles),
            invitableRoles: Set(nonSupervisorRoles.map(\.id)),
            limits: .default,
            defaultAcceptanceMode: config.acceptanceMode ?? .finalOnly,
            supervisorMode: config.supervisorMode ?? .manual
        )
    }

    /// System-prompt template for generated teams. Extends `SystemTemplates.genericTemplate`
    /// with a mode-neutral `## Constraints` section so every generated role carries all five
    /// contract blocks (`R3.1.2`).
    static let generatedSystemPromptTemplate: String = """
    ## Role
    {roleName}.
    
    ## Team
    Members: {teamRoles}.
    
    Team purpose: {teamDescription}
    {positionContext}
    
    ## Conversation mechanics
    {conversationMechanics}
    
    ## Work folder
    {workFolderContext}
    
    ## Guidance
    {roleGuidance}
    
    ## Skills
    {roleSkills}
    
    ## Constraints
    - Describe only steps an LLM can execute with your available tools; skip meetings, staffing, budgets, schedules, external approvals, and placeholder links.
    - Focus only on your own responsibilities — teammates own theirs.
    - Stay within the scope defined by the Supervisor task and work folder context.
    - Only claim files, artifacts, or verification results you actually produced or observed via tools.
    
    ## Deliverables
    {expectedArtifacts}
    {artifactInstructions}
    
    ## Global guidance
    {globalContext}
    
    ## Tool Calling
    {toolCalling}
    
    ## Final reminder
    {stepEnding}
    """

    /// Convenience for callers that don't care about warnings (notably tests).
    static func buildTeam(from config: GeneratedTeamConfig) -> Team {
        build(from: config).team
    }

    /// Applies user-forced generation defaults on top of a built team. Any `nil`
    /// argument means "Auto" — leave whatever value the LLM chose (or the builder
    /// fallback) intact. Used by settings-driven overrides in `Generate Team`.
    static func applyForcedDefaults(
        to result: BuildResult,
        supervisorMode: SupervisorMode?,
        acceptanceMode: AcceptanceMode?
    ) -> BuildResult {
        guard supervisorMode != nil || acceptanceMode != nil else { return result }
        var team = result.team
        if let sm = supervisorMode { team.settings.supervisorMode = sm }
        if let am = acceptanceMode { team.settings.defaultAcceptanceMode = am }
        team.updatedAt = MonotonicClock.shared.now()
        return BuildResult(team: team, warnings: result.warnings)
    }

    /// Seeds role statuses for a newly generated team into an existing run.
    /// Preserves existing entries (e.g. the Supervisor's pre-set `.done` status from
    /// `runTeamGeneration`).
    static func seedRoleStatuses(
        for team: Team,
        existingRun: inout Run,
        producedArtifacts: Set<String>
    ) {
        for role in team.roles {
            if existingRun.roleStatuses[role.id] != nil { continue }

            if role.isSupervisor {
                existingRun.roleStatuses[role.id] = .done
            } else if role.dependencies.requiredArtifacts.allSatisfy({ producedArtifacts.contains($0) }) {
                existingRun.roleStatuses[role.id] = .ready
            } else {
                existingRun.roleStatuses[role.id] = .idle
            }
        }
        existingRun.updatedAt = MonotonicClock.shared.now()
    }

    // MARK: - Private

    /// Validates tool names against the set a TEAM ROLE may hold — not the whole registry.
    /// Returns `(validNames, droppedNames)`. Excluded: tools no role may hold
    /// (`create_team`), the delegation pack (auto-injected from settings, never stored) and
    /// the ten Autovisor management tools, which define the manager and whose signals only
    /// its step loop interprets. Until 2026-09-06 the whole registry was valid, so a
    /// generated role could be handed `control_task` or `set_work_folder_context` — the
    /// latter rewrites the context every role reads on a team whose prompt carries it.
    static let roleEligibleToolNames: Set<String> = Set(
        ToolHandlerRegistry.allTypes.filter { $0.availableToRoles }.map { $0.name })
        .subtracting(ToolHandlerRegistry.delegationToolsExcludedFromToolIDs)
        .subtracting(AutovisorConstants.managerMandatoryToolIDs)
        .subtracting(ToolHandlerRegistry.macOSIntegrationTools)

    private static func validateToolNames(_ names: [String]) -> (valid: [String], dropped: [String]) {
        var valid: [String] = []
        var dropped: [String] = []
        for name in names {
            if roleEligibleToolNames.contains(name) { valid.append(name) } else { dropped.append(name) }
        }
        return (valid, dropped)
    }

    private static func isSupervisorName(_ name: String) -> Bool {
        name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "supervisor"
    }

    // MARK: - File-shaped Artifact Cleanup

    private struct CleanupResult {
        let config: GeneratedTeamConfig
        let warnings: [String]
    }

    /// Filters file-shaped artifact names (e.g. `index.html`, `script.js`) out of
    /// every produces/requires/supervisor_requires list and the team-level
    /// `artifacts[]`. When a role's `produces_artifacts` is fully stripped, a
    /// synthetic `"\(roleName) Summary"` artifact is injected so the role still
    /// has a concrete deliverable to produce — otherwise it would silently fall
    /// through to advisory mode and loop forever in autonomous teams.
    ///
    /// Downstream `requires_artifacts` referencing stripped names are rewritten
    /// to point at the producing role's new Summary artifact (preserving the
    /// dependency edge). Names whose producer has NO Summary fallback (because
    /// the role kept other valid artifacts) are dropped from downstream lists.
    ///
    /// Per CORE_PRINCIPLES — covers the model's tendency to conflate "files to
    /// create" with "artifacts to produce" without trying to teach the model
    /// out of it (the prompt already warns against this anti-pattern; the model
    /// ignores it on briefs that mention specific filenames).
    private struct RoleArtifactSplit {
        var kept: [String]
        var stripped: [String]
        var fallback: String?
    }

    private static func stripFileShapedArtifactNames(from config: GeneratedTeamConfig) -> CleanupResult {
        var warnings: [String] = []
        var rewriteMap: [String: String] = [:]
        let splits = config.roles.map {
            splitRoleArtifacts(for: $0, rewriteMap: &rewriteMap, warnings: &warnings)
        }
        guard !rewriteMap.isEmpty else {
            return CleanupResult(config: config, warnings: [])
        }
        let newRoles = rewriteCleanedRoles(
            config.roles, splits: splits, rewriteMap: rewriteMap, warnings: &warnings
        )
        let newArtifacts = rebuildCleanedArtifacts(from: config.artifacts, splits: splits)
        let newConfig = GeneratedTeamConfig(
            name: config.name,
            description: config.description,
            supervisorMode: config.supervisorMode,
            acceptanceMode: config.acceptanceMode,
            roles: newRoles,
            artifacts: newArtifacts,
            supervisorRequires: rewriteArtifactList(config.supervisorRequires, using: rewriteMap)
        )
        return CleanupResult(config: newConfig, warnings: warnings)
    }

    private static func splitRoleArtifacts(
        for role: GeneratedTeamConfig.RoleConfig,
        rewriteMap: inout [String: String],
        warnings: inout [String]
    ) -> RoleArtifactSplit {
        var kept: [String] = []
        var stripped: [String] = []
        for name in role.producesArtifacts {
            if ArtifactConstants.isValidArtifactName(name) {
                kept.append(name)
            } else {
                stripped.append(name)
            }
        }
        let fallback: String? = (!stripped.isEmpty && kept.isEmpty) ? "\(role.name) Summary" : nil
        if !stripped.isEmpty, let redirect = fallback ?? kept.first {
            for strippedName in stripped { rewriteMap[strippedName] = redirect }
            let action = fallback != nil
                ? "replaced with '\(redirect)'"
                : "downstream references redirected to '\(redirect)' (role's existing deliverable)"
            warnings.append(
                "Role '\(role.name)': stripped \(stripped.count) file-shaped artifact name(s) [\(stripped.joined(separator: ", "))] — \(action). Use write_file for actual files; artifacts are conceptual deliverables."
            )
        }
        return RoleArtifactSplit(kept: kept, stripped: stripped, fallback: fallback)
    }

    private static func rewriteArtifactList(
        _ names: [String],
        using rewriteMap: [String: String],
        excludingSelfFor selfArtifacts: Set<String> = []
    ) -> [String] {
        var result: [String] = []
        var seen: Set<String> = []
        for name in names {
            let target = rewriteMap[name] ?? name
            if !seen.contains(target), !selfArtifacts.contains(target) {
                result.append(target)
                seen.insert(target)
            }
        }
        return result
    }

    private static func rewriteCleanedRoles(
        _ roles: [GeneratedTeamConfig.RoleConfig],
        splits: [RoleArtifactSplit],
        rewriteMap: [String: String],
        warnings: inout [String]
    ) -> [GeneratedTeamConfig.RoleConfig] {
        zip(roles, splits).map { role, split in
            var newProduces = split.kept
            if let fallbackName = split.fallback { newProduces.append(fallbackName) }
            let newRequires = rewriteArtifactList(
                role.requiresArtifacts, using: rewriteMap, excludingSelfFor: Set(newProduces)
            )
            if !role.requiresArtifacts.isEmpty, newRequires.isEmpty {
                warnings.append(
                    "Role '\(role.name)': all requires_artifacts entries were stripped or filtered. The role will run immediately on team start — verify this is intended (advisory roles, no upstream dependencies)."
                )
            }
            return GeneratedTeamConfig.RoleConfig(
                name: role.name,
                prompt: role.prompt,
                producesArtifacts: newProduces,
                requiresArtifacts: newRequires,
                tools: role.tools,
                usePlanningPhase: role.usePlanningPhase,
                icon: role.icon,
                iconBackground: role.iconBackground
            )
        }
    }

    private static func rebuildCleanedArtifacts(
        from original: [GeneratedTeamConfig.ArtifactConfig],
        splits: [RoleArtifactSplit]
    ) -> [GeneratedTeamConfig.ArtifactConfig] {
        var newArtifacts: [GeneratedTeamConfig.ArtifactConfig] = []
        var seenArtifactNames: Set<String> = []
        for artifact in original where ArtifactConstants.isValidArtifactName(artifact.name) {
            if seenArtifactNames.insert(artifact.name).inserted {
                newArtifacts.append(artifact)
            }
        }
        for split in splits {
            guard let fallbackName = split.fallback,
                  seenArtifactNames.insert(fallbackName).inserted else { continue }
            let description = "Summary of work completed by this role (originally requested: \(split.stripped.joined(separator: ", "))). Files were written to disk via write_file; this artifact captures the role's notes/output for the Supervisor."
            newArtifacts.append(GeneratedTeamConfig.ArtifactConfig(
                name: fallbackName,
                description: description,
                icon: nil
            ))
        }
        return newArtifacts
    }
}
