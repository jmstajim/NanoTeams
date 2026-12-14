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
        if !cleanup.warnings.isEmpty { warnings.append(contentsOf: cleanup.warnings) }
        // Shadow `config` so all subsequent references operate on the cleaned form.
        let config = cleanup.config

        let supervisorTemplate = SystemTemplates.roles["supervisor"]!
        var supervisorRole = SystemTemplates.createRole(from: supervisorTemplate, teamSeed: teamSeed)
        // A5 remaining-gap fix: drop supervisor requirements that no role produces.
        // Observed on gemma sessions 9–10 (`vague-short`, `multilingual-russian`,
        // `adversarial-json-bait`) — model declares an artifact in `supervisor_requires`
        // but forgets to assign it to any role's `produces_artifacts`. Left as-is the
        // Supervisor role never becomes ready and the task deadlocks silently. The
        // filtered names surface in warnings so the Supervisor can see what was
        // requested but undeliverable.
        let rolesProducing = Set(config.roles.flatMap(\.producesArtifacts))
        var filteredSupervisorRequires: [String] = []
        var unproducedSupervisorRequires: [String] = []
        for name in config.supervisorRequires {
            if rolesProducing.contains(name) || name == SystemTemplates.supervisorTaskArtifactName {
                filteredSupervisorRequires.append(name)
            } else {
                unproducedSupervisorRequires.append(name)
            }
        }
        supervisorRole.dependencies.requiredArtifacts = filteredSupervisorRequires
        if !unproducedSupervisorRequires.isEmpty {
            warnings.append(
                "Dropped \(unproducedSupervisorRequires.count) supervisor requirement(s) that no role produces: \(unproducedSupervisorRequires.joined(separator: ", "))."
            )
        }

        // Drop any LLM-emitted "Supervisor" role — we add it ourselves.
        let llmSupervisors = config.roles.filter { isSupervisorName($0.name) }
        if !llmSupervisors.isEmpty {
            warnings.append(
                "Ignored \(llmSupervisors.count) LLM-emitted Supervisor role(s) — Supervisor is added automatically."
            )
        }

        var roles: [TeamRoleDefinition] = [supervisorRole]
        for roleConfig in config.roles where !isSupervisorName(roleConfig.name) {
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
            // A producing role with no tools is a hallucination generator by construction:
            // `create_artifact` is auto-injected because it produces artifacts, so it can
            // submit a deliverable asserting the work is done while being physically
            // unable to read or write a single file. That is M1's fabricated build claim
            // reproduced structurally rather than by accident.
            //
            // `validateToolNames([])` returns `([], [])`, so the `dropped` warning above
            // cannot fire for it — absence and an explicit empty list are indistinguishable
            // after `decodeIfPresent(...) ?? []`. A warning rather than a hard error:
            // an artifact-less observer role legitimately holds no tools, and the
            // `producesArtifacts` clause is what keeps this precise.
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
            if let bg = roleConfig.iconBackground { role.iconBackground = bg }
            roles.append(role)
        }

        // A chat-mode team where NO role has inputs or outputs is a team of observers:
        // `TeamEngine.findReadyRoles` skips every one of them and the run ends on "No roles
        // ready to execute" before anyone has spoken. Seen live 2026-09-07d (`vague-short`,
        // qwen3.8: one role, `requires_artifacts: []`). Every such role becomes a chat
        // participant — `Supervisor Task` as its input is exactly what the prompt asks for
        // and what the model omitted. A team with at least one executing role keeps its
        // observers (the Discussion Club shape), and a production team is never touched:
        // there the missing edge is a design decision.
        //
        // The test is `filteredSupervisorRequires`, NOT `config.supervisorRequires`: the A5
        // filter above drops requirements no role produces, so a config that asks for a
        // deliverable nobody makes IS a chat team by the time the engine sees it — and that
        // is precisely the shape the two defects arrive in together.
        let workerRoles = roles.filter { !$0.isSupervisor }
        if filteredSupervisorRequires.isEmpty, !workerRoles.isEmpty, workerRoles.allSatisfy(\.isObserver) {
            for index in roles.indices where !roles[index].isSupervisor {
                roles[index].dependencies.requiredArtifacts = [SystemTemplates.supervisorTaskArtifactName]
            }
            warnings.append(
                "Chat-mode team where no role could execute: every role had neither inputs nor outputs, "
                    + "so the engine would have skipped them all. Each now requires the Supervisor Task and "
                    + "takes part in the chat."
            )
        }
        var artifacts: [TeamArtifact] = []
        let supervisorTaskArtifactName = SystemTemplates.supervisorTaskArtifactName
        if let stTemplate = SystemTemplates.artifacts[supervisorTaskArtifactName] {
            artifacts.append(SystemTemplates.createArtifact(from: stTemplate, teamSeed: teamSeed))
        }
        for artifactConfig in config.artifacts {
            let artifact = TeamArtifact(
                id: TeamArtifact.slugify(artifactConfig.name),
                name: artifactConfig.name,
                icon: artifactConfig.icon ?? "doc.text",
                mimeType: "text/markdown",
                description: artifactConfig.description
            )
            artifacts.append(artifact)
        }

        // Flat hierarchy — every non-supervisor role reports to Supervisor,
        // EXCEPT roles configured for delegation (whitelist or generated). Those
        // are peer-level with Supervisor by the same rule `Team.roleIsTopLevelDelegator`
        // enforces. Generated teams typically have no delegation settings, so this
        // skip is rarely exercised here — but the predicate matches `buildSettings`
        // for symmetry.
        let nonSupervisorRoles = roles.filter { !$0.isSupervisor }
        var reportsTo: [String: String] = [:]
        for role in nonSupervisorRoles where !role.hasDelegationConfigured {
            reportsTo[role.id] = supervisorRole.id
        }
        let invitableRoles = Set(nonSupervisorRoles.map(\.id))

        // Every team names a coordinator (there is no "Auto" — see `TeamSettings`).
        // The generator is not asked to pick one: the same deterministic rule the
        // bootstrap heal uses — the first role that can start a meeting, else the first
        // role — chooses, and the user can change it in Team Settings.
        let settings = TeamSettings(
            hierarchy: TeamHierarchy(reportsTo: reportsTo),
            meetingCoordinatorRoleID: TeamSettings.defaultCoordinatorID(among: roles),
            invitableRoles: invitableRoles,
            limits: .default,
            defaultAcceptanceMode: config.acceptanceMode ?? .finalOnly,
            supervisorMode: config.supervisorMode ?? .manual
        )

        let team = Team(
            id: NTMSID.from(name: "\(teamSeed)_gen_\(uniqueSuffix)"),
            name: config.name,
            description: config.description,
            systemPromptTemplate: Self.generatedSystemPromptTemplate,
            roles: roles,
            artifacts: artifacts,
            settings: settings,
            graphLayout: TeamGraphLayout.autoLayout(for: roles)
        )

        return BuildResult(team: team, warnings: warnings)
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
    private static func stripFileShapedArtifactNames(from config: GeneratedTeamConfig) -> CleanupResult {
        var warnings: [String] = []

        struct RoleSplit {
            var kept: [String]
            var stripped: [String]
            var fallback: String?
        }
        var splits: [RoleSplit] = []
        var rewriteMap: [String: String] = [:]   // strippedName → target (fallback, OR the role's first kept artifact)

        for role in config.roles {
            var kept: [String] = []
            var stripped: [String] = []
            for name in role.producesArtifacts {
                if ArtifactConstants.isValidArtifactName(name) {
                    kept.append(name)
                } else {
                    stripped.append(name)
                }
            }
            let fallback: String? = (!stripped.isEmpty && kept.isEmpty)
                ? "\(role.name) Summary"
                : nil
            // Preserve dependency edges: when the role kept ≥1 valid artifact, redirect
            // every stripped name to its FIRST kept artifact instead of dropping the
            // downstream reference. Pre-fix, dropping the reference let downstream
            // roles become `.ready` immediately and advance out of dependency order
            // (the warning surfaced only as `lastInfoMessage`, easily missed).
            // The redirect target is the same producing role, so the edge still
            // forces the downstream wait — only the artifact NAME changes.
            //
            // `fallback ?? kept.first` is TOTAL for a role with any stripped name, and
            // that totality is the reason there is no drop path: `fallback` is non-nil
            // *exactly* when `kept` is empty (it is computed from that same condition,
            // and neither list is mutated in between), so `kept.first` covers the
            // complement. A stripped name therefore always has somewhere to redirect —
            // it can never lose its downstream edge.
            //
            // There used to be a third arm here, and a `droppedNames` set it fed. Both
            // were dead by the argument above, and the dead state was the costlier
            // half: permanently empty, yet READ in two places (`rewriteList`'s
            // drop-to-nil branch and the pass-through early-out below), where it
            // advertised a "reference gets dropped" outcome this function cannot
            // produce. The comment on the old arm already said "impossible reachable …
            // defensive only" — what it missed is that an impossible producer makes
            // every consumer dead too.
            if let redirect = fallback ?? kept.first {
                for s in stripped { rewriteMap[s] = redirect }
            }
            splits.append(RoleSplit(kept: kept, stripped: stripped, fallback: fallback))
            if !stripped.isEmpty, let redirect = fallback ?? kept.first {
                let action = fallback != nil
                    ? "replaced with '\(redirect)'"
                    : "downstream references redirected to '\(redirect)' (role's existing deliverable)"
                warnings.append(
                    "Role '\(role.name)': stripped \(stripped.count) file-shaped artifact name(s) [\(stripped.joined(separator: ", "))] — \(action). Use write_file for actual files; artifacts are conceptual deliverables."
                )
            }
        }

        // No file-shaped names → original config passes through unchanged.
        if rewriteMap.isEmpty {
            return CleanupResult(config: config, warnings: [])
        }

        // Rewrites a list of artifact names through `rewriteMap`,
        // de-duplicating the result. Self-loops (a role's own stripped output appearing
        // in its own requires_artifacts) are filtered out for the producing role —
        // the caller's `producingRole` parameter, when non-nil, suppresses any rewrite
        // target that points back at one of its own kept/fallback artifacts.
        func rewriteList(_ names: [String], excludingSelfFor selfArtifacts: Set<String> = []) -> [String] {
            var result: [String] = []
            var seen: Set<String> = []
            for name in names {
                // Total by the argument above: a stripped name is always in `rewriteMap`,
                // an unstripped one passes through as itself. Nothing is ever dropped
                // here — only de-duplicated, and self-edges filtered.
                let target = rewriteMap[name] ?? name
                if !seen.contains(target), !selfArtifacts.contains(target) {
                    result.append(target)
                    seen.insert(target)
                }
            }
            return result
        }

        let newRoles: [GeneratedTeamConfig.RoleConfig] = zip(config.roles, splits).map { role, split in
            var newProduces = split.kept
            if let fb = split.fallback { newProduces.append(fb) }
            // Self-loop guard: a role's own stripped output must NOT appear in its
            // own requires_artifacts after rewrite. Without this, a role whose
            // produces list and requires list both contain "calculator.html" would
            // be rewritten to require its own "Engineer Summary" — a self-edge that
            // makes the role never become `.ready`.
            let selfArtifacts = Set(newProduces)
            let originalRequiresCount = role.requiresArtifacts.count
            let newRequires = rewriteList(role.requiresArtifacts, excludingSelfFor: selfArtifacts)
            if originalRequiresCount > 0, newRequires.isEmpty {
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

        var newArtifacts: [GeneratedTeamConfig.ArtifactConfig] = []
        var seenArtifactNames: Set<String> = []
        for art in config.artifacts where ArtifactConstants.isValidArtifactName(art.name) {
            if !seenArtifactNames.contains(art.name) {
                newArtifacts.append(art)
                seenArtifactNames.insert(art.name)
            }
        }
        for split in splits {
            guard let fb = split.fallback, !seenArtifactNames.contains(fb) else { continue }
            let desc = "Summary of work completed by this role (originally requested: \(split.stripped.joined(separator: ", "))). Files were written to disk via write_file; this artifact captures the role's notes/output for the Supervisor."
            newArtifacts.append(GeneratedTeamConfig.ArtifactConfig(
                name: fb,
                description: desc,
                icon: nil
            ))
            seenArtifactNames.insert(fb)
        }

        let newConfig = GeneratedTeamConfig(
            name: config.name,
            description: config.description,
            supervisorMode: config.supervisorMode,
            acceptanceMode: config.acceptanceMode,
            roles: newRoles,
            artifacts: newArtifacts,
            supervisorRequires: rewriteList(config.supervisorRequires)
        )
        return CleanupResult(config: newConfig, warnings: warnings)
    }
}
