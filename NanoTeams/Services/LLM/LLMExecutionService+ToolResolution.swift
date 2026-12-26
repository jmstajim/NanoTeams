import Foundation

/// Tool schema resolution, effective config building, and pre-flight checks.
extension LLMExecutionService {

    // MARK: - Tool-calling mode

    /// The mode a request on `config` runs under — the user's preference resolved against the
    /// provider's capability report, through `ToolCallingModeResolver`.
    ///
    /// The ONE resolution point for every tool-bearing caller (the step, a meeting turn, team
    /// generation, delegation, the delegated-Supervisor exchange — the last three reach it
    /// through `NTMSOrchestrator.resolveToolCallingMode(for:)`). Async because the answer is a
    /// network probe; `buildEffectiveConfig` stays synchronous and pure and copies the field
    /// through, so a caller resolves the config first and the mode second, and never the
    /// other way round — a mode resolved for the override's model must not be overwritten by
    /// the global model's, and `preflightCheck` can swap one for the other.
    ///
    /// Memo per `(server, model)` for a definitive answer only; an undeterminable one is
    /// retried at most once per step entry when `stepKey` is given (the same split the
    /// context-window and vision probes use), and every time for a step-less caller, which is
    /// a bounded number of one-shot calls.
    func resolveToolCallingMode(
        config: LLMConfig, stepKey: TaskStepKey? = nil
    ) async -> ToolCallingMode {
        let preference = delegate?.toolCallingPreference ?? .auto
        // An explicit preference asks the server nothing.
        guard preference == .auto else {
            return ToolCallingModeResolver.resolve(preference: preference, providerSupport: nil)
        }
        let cacheKey = "\(config.baseURLString.normalizedBaseURL)|\(config.modelName)"
        let support: Bool?
        if let cached = probedToolCallingSupport[cacheKey] {
            support = cached
        } else if let stepKey, executionStates[stepKey]?.probedToolCallingKeys.contains(cacheKey) == true {
            support = nil
        } else {
            if let stepKey { executionStates[stepKey]?.probedToolCallingKeys.insert(cacheKey) }
            support = await clientFactory().toolCallingSupport(config: config)
            if let support { probedToolCallingSupport[cacheKey] = support }
        }
        return ToolCallingModeResolver.resolve(preference: preference, providerSupport: support)
    }

    /// `config` with its served model (when server-chosen) and tool-calling mode resolved — the
    /// shape every caller that holds a config wants. When another server answers on a server-chosen
    /// provider's address, returns `config` untouched without probing tool calling so the request
    /// path surfaces the foreign-server error.
    func withResolvedToolCallingMode(
        _ config: LLMConfig, stepKey: TaskStepKey? = nil
    ) async -> LLMConfig {
        guard case .resolved(var resolved) = await resolveServedModel(config: config) else {
            return config
        }
        resolved.toolCallingMode = await resolveToolCallingMode(config: resolved, stepKey: stepKey)
        return resolved
    }

    // MARK: - Effective Config Resolution

    /// A resolved config and the settings slot it was configured in — the slot a person's remedy
    /// names when the server refuses it (`ModelNotServed.remedy(slot:)`). Carried from the two
    /// seams that decide which config won — the override resolution and the pre-flight — so the
    /// step never re-derives it from the config's contents.
    nonisolated struct SlottedLLMConfig: Equatable {
        var config: LLMConfig
        var slot: ModelNotServed.Slot
    }

    /// Builds the effective LLM config for a role, applying per-role overrides to the global config.
    ///
    /// Synchronous and PURE — it copies `toolCallingMode` through and never decides it: the
    /// mode is a network probe's answer (`resolveToolCallingMode`), resolved by the caller AFTER
    /// this and after `preflightCheck`, on whichever config those two settled on.
    nonisolated static func buildEffectiveConfig(
        globalConfig: LLMConfig,
        roleOverride: LLMOverride?
    ) -> LLMConfig {
        resolveEffectiveConfig(globalConfig: globalConfig, roleOverride: roleOverride).config
    }

    /// `buildEffectiveConfig`, with the slot the result came from: `.roleOverride` whenever the
    /// override was applied — even one that only moved the URL and inherits the global model name,
    /// because the override's own LLM tab is then where that role's model is fixed — `.global`
    /// otherwise.
    nonisolated static func resolveEffectiveConfig(
        globalConfig: LLMConfig,
        roleOverride: LLMOverride?
    ) -> SlottedLLMConfig {
        guard let override = roleOverride, !override.overridesNothing else {
            return SlottedLLMConfig(config: globalConfig, slot: .global)
        }

        let resolvedProvider = override.provider ?? globalConfig.provider
        let resolvedBaseURL = override.baseURLString ?? globalConfig.baseURLString
        let effectiveURLForComparison = override.baseURLString
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .flatMap { $0.isEmpty ? nil : $0 }
            ?? globalConfig.baseURLString
        let overrideModelIsBlank = override.modelName?
            .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true
        let pointsAtDifferentServer = resolvedProvider != globalConfig.provider
            || effectiveURLForComparison.normalizedBaseURL != globalConfig.baseURLString.normalizedBaseURL
        let resolvedModelName: String
        if overrideModelIsBlank, resolvedProvider.modelChosenByServer, pointsAtDifferentServer {
            resolvedModelName = ""
        } else {
            resolvedModelName = override.modelName ?? globalConfig.modelName
        }

        let config = LLMConfig(
            // Override provider wins when set (the override URL may point at a
            // different provider's server); otherwise the global provider
            // flows through — hardcoding `.lmStudio` here would silently talk
            // the wrong wire format after a global provider switch.
            provider: resolvedProvider,
            baseURLString: resolvedBaseURL,
            modelName: resolvedModelName,
            // The override carries no sampling params (LM Studio owns those),
            // but the global value must survive — dropping it here would let a
            // URL-only override silently reset an explicitly-set temperature.
            temperature: globalConfig.temperature,
            requestTimeoutSeconds: globalConfig.requestTimeoutSeconds,
            // Same reason as the timeout above: a URL-only override must not silently
            // drop the residency hint and let the model evict mid-step.
            keepAliveSeconds: globalConfig.keepAliveSeconds,
            // Copied, not resolved — the override may name a different model, and the caller
            // re-resolves the mode for it once the config is final.
            toolCallingMode: globalConfig.toolCallingMode,
            allowsServedModelFallback: globalConfig.allowsServedModelFallback
        )
        return SlottedLLMConfig(config: config, slot: .roleOverride)
    }

    // MARK: - LLM Override Pre-flight

    /// How long the pre-flight waits for the override's server — the probe Test Connection uses,
    /// at the timeout this seam always had.
    nonisolated static let preflightProbeTimeout: TimeInterval = 5

    /// Pre-flight check — verifies the override server's reachability, on its provider's own
    /// probe path and by its provider's own reading of the answer, before use.
    /// On auth failure (401/403) the override is **kept** rather than silently
    /// falling back to the global config — that would mask "user enabled auth
    /// on this server but didn't add a token", which is the exact situation
    /// the user needs to know about. Transport / non-auth HTTP errors and another
    /// server's answer still fall back to the global config so the run isn't wedged
    /// by a momentarily unreachable override server.
    static func preflightCheck(
        effectiveConfig: LLMConfig,
        globalConfig: LLMConfig,
        stepID: String,
        taskID: Int,
        service: LLMExecutionService,
        session: any NetworkSession = URLSession.shared,
        resolver: any LLMTokenResolver = DefaultLLMTokenResolver()
    ) async -> SlottedLLMConfig {
        await preflightDecision(
            effectiveConfig: effectiveConfig,
            globalConfig: globalConfig,
            session: session,
            resolver: resolver,
            appendNote: { note in
                await service.appendLLMMessage(
                    stepID: stepID, taskID: taskID, role: .system, content: note.text,
                    sourceContext: note.sourceContext)
            }
        )
    }

    /// What the pre-flight writes into the step's record, and for whom.
    nonisolated enum PreflightNote: Equatable, Sendable {
        /// For the PERSON: the override's server was skipped, or its address is not a URL. Names
        /// the address, so it is tagged `.personNotice` — the feed draws it, and no reader hands
        /// it to a model (`MessageSourceContext.isForThePersonOnly`).
        case forThePerson(String)
        /// For the MODEL, read on the degraded replay: a credential refusal, in the
        /// model-facing renderer's words (`LLMAuthErrorClassifier.modelFacingMessage`).
        case forTheModel(String)

        var text: String {
            switch self {
            case .forThePerson(let text), .forTheModel(let text): text
            }
        }

        var sourceContext: MessageSourceContext? {
            switch self {
            case .forThePerson: .personNotice
            case .forTheModel: nil
            }
        }
    }

    /// Pure decision-with-callback variant — tests inject a `NetworkSession`
    /// returning the desired status and capture the system messages via the
    /// closure. Not constructing a real `LLMExecutionService` keeps preflight
    /// tests independent of the orchestrator + repository scaffolding.
    ///
    /// `effectiveConfig` is the role override's; the result says which config won and so which
    /// slot it was configured in. The probe and its reading are `LLMConnectionChecker`'s — the
    /// one implementation Test Connection and the status monitor run too — so this seam decides
    /// only what each outcome means for a STEP: a credential refusal or a malformed address keeps
    /// the override (falling back would hide the misconfiguration), every other failure — another
    /// server answering, a non-credential refusal, no answer — runs the step on the global config.
    static func preflightDecision(
        effectiveConfig: LLMConfig,
        globalConfig: LLMConfig,
        session: any NetworkSession,
        resolver: any LLMTokenResolver,
        appendNote: (PreflightNote) async -> Void
    ) async -> SlottedLLMConfig {
        let kept = SlottedLLMConfig(config: effectiveConfig, slot: .roleOverride)
        let outcome = await LLMConnectionChecker.probeOutcome(
            baseURL: effectiveConfig.baseURLString,
            provider: effectiveConfig.provider,
            timeout: preflightProbeTimeout,
            session: session,
            resolver: resolver)
        switch outcome {
        case .http:
            return kept
        case .invalidURL:
            // Not a transient transport failure — the override URL itself is malformed.
            // Falling back to the global would mask the misconfig (every subsequent
            // role-override request would also fail). Keep the override and surface the
            // validation error so the user fixes the URL instead of wondering why their
            // override silently runs on the global.
            //
            // The note is the PERSON's: it names the address, so it is tagged `.personNotice` —
            // the activity feed draws it, and neither reader that hands a model the display
            // record keeps it (DEBTS D-B42, closed 2026-11-30).
            await appendNote(.forThePerson(preflightInvalidURLNote(baseURL: effectiveConfig.baseURLString)))
            return kept
        case .refused(_, let failure):
            // A credential failure, read by the provider's own rules (on Splash a 403 is a
            // refused Host, not a credential — `LLMProvider.probeFailure`): keep the override and
            // let the LLM call surface it. Falling back to global would hide the misconfig.
            // Model-facing renderer: the degraded replay reads this turn (it is untagged), so it
            // must not name a pane the model cannot open.
            if let status = failure.authFailureStatus {
                await appendNote(.forTheModel(LLMAuthErrorClassifier.modelFacingMessage(forStatus: status)))
                return kept
            }
        case .foreignServer, .dnsLookupFailed, .connectionRefused, .timedOut, .offline, .otherTransport:
            // A 2xx from another server on the override's address (Splash's probe path is one
            // LM Studio and Ollama answer too) is not the server the override names: the role
            // would run against it under the wrong provider's wire. Unreachable, like a dead one
            // — and like the non-credential refusal above, it falls back below.
            break
        }
        await appendNote(.forThePerson(preflightFallbackNote(baseURL: effectiveConfig.baseURLString)))
        return SlottedLLMConfig(config: globalConfig, slot: .global)
    }

    /// The pre-flight's note to the person when the override's address is not a URL. Written for
    /// the person alone (`.personNotice`), so it may name the address and the place it is fixed;
    /// until 2026-11-30 a model read it on the degraded replay, which is why it addressed the
    /// reader in the third person ("only the supervisor can correct it").
    nonisolated static func preflightInvalidURLNote(baseURL: String) -> String {
        PreflightNoteWords.invalidURLLead + "\(baseURL). "
            + "This role runs against a misconfigured endpoint until it is corrected in the role's LLM tab."
    }

    /// The pre-flight's note to the person when the override's server did not answer as itself
    /// and the step runs on the global config (`.personNotice`).
    nonisolated static func preflightFallbackNote(baseURL: String) -> String {
        PreflightNoteWords.fallbackLead + baseURL + PreflightNoteWords.fallbackTail
    }

    /// The fixed words of the two pre-flight notes — the builders above write them, and
    /// `isPreflightNoteText` recognises a note by them.
    ///
    /// Recognition exists for the notes EARLIER builds wrote: untagged `.system` turns (the tag
    /// arrived 2026-11-30, DEBTS D-B42), in exactly the steps the degraded replay reads — those
    /// persisted before the wire transcript (2026-07-25). Both notes have carried these words
    /// since bearer auth arrived (`0efe954a`); only the invalid-address note's second sentence
    /// changed, which is why that one is recognised by its lead alone.
    nonisolated enum PreflightNoteWords {
        static let fallbackLead = "LLM server ("
        static let fallbackTail = ") unavailable, using default."
        static let invalidURLLead = "LLM override URL is invalid: "
    }

    /// Whether `text` is one of the pre-flight's notes, whichever build wrote it.
    nonisolated static func isPreflightNoteText(_ text: String) -> Bool {
        text.hasPrefix(PreflightNoteWords.invalidURLLead)
            || (text.hasPrefix(PreflightNoteWords.fallbackLead) && text.hasSuffix(PreflightNoteWords.fallbackTail))
    }

    // MARK: - Tool Definitions

    /// `humanPresent` is the caller's answer to `ApprovalPresence` for the TASK it holds —
    /// `approvalHumanPresent(task:supervisorMode:)` — and is what decides whether `bash` and
    /// the computer-use family ship at all (`ApprovalGatedAvailability`). No default: a
    /// caller that has not decided has not resolved a schema.
    ///
    /// `workSuperseded` says the role's own output is already scheduled to be thrown away:
    /// an approved change request put it in `.revisionRequested` while its current step was
    /// still playing out. It costs the two build runners for the remainder of that step —
    /// see `supersededRunnerStrip` for why. The resolver cannot derive it (it sees the role
    /// and the team, never the RUN's statuses), so the caller computes it, the same way it
    /// computes `humanPresent`.
    /// Whether image analysis (`analyze_image`) can run for `config`: either the separate
    /// `Settings → Vision` override is configured, or `config`'s own model supports vision.
    func isVisionAvailable(
        for config: LLMConfig,
        client: (any LLMClient)? = nil,
        stepKey: TaskStepKey?
    ) async -> Bool {
        if delegate?.visionLLMConfig != nil { return true }
        return await mainModelSeesImages(
            config: config, client: client ?? clientFactory(), stepKey: stepKey)
    }

    func toolSchemas(
        for role: Role, team: Team? = nil, humanPresent: Bool, workSuperseded: Bool = false,
        mcpTools: MCPResolvedTools? = nil, mainModelSupportsVision: Bool? = nil
    ) -> [ToolSchema] {
        let roleOverride = team?.findRole(byIdentifier: role.baseID)?.llmOverride
        guard let env = toolResolutionEnvironment(
            humanPresent: humanPresent,
            mcpTools: mcpTools,
            roleOverride: roleOverride,
            mainModelSupportsVision: mainModelSupportsVision)
        else { return [] }
        // Schema-build is the earliest and most universal detection point for
        // an orphan-coordinator (`reportOrphanCoordinatorIfNeeded` throttles
        // per team so this is safe to call on every iteration). The meeting
        // entry-point in `+TeamMeeting.swift` calls it too — defense in depth.
        reportOrphanCoordinatorIfNeeded(team: team)
        return Self.supersededRunnerStrip(
            Self.resolveToolSchemas(
                for: role,
                team: team,
                allTeams: env.allTeams,
                selectedScheme: env.selectedScheme,
                isVisionConfigured: env.isVisionConfigured,
                approval: env.approval,
                autovisorTeamPolicy: env.autovisorTeamPolicy,
                mcpTools: env.mcpTools,
                macOSPolicy: env.macOSPolicy,
                exploratorySearchEnabled: env.exploratorySearchEnabled
            ),
            workSuperseded: workSuperseded)
    }

    /// Definition-taking sibling. Prefer it wherever the caller already resolved
    /// the role — it skips the lossy `Role → findRole` hop that can bind a
    /// duplicated system role to its twin's toolset. See the static
    /// `resolveToolSchemas(forDefinition:…)` for the full rationale.
    func toolSchemas(
        forDefinition roleDefinition: TeamRoleDefinition, team: Team? = nil, humanPresent: Bool,
        workSuperseded: Bool = false, mcpTools: MCPResolvedTools? = nil,
        mainModelSupportsVision: Bool? = nil
    ) -> [ToolSchema] {
        guard let env = toolResolutionEnvironment(
            humanPresent: humanPresent,
            mcpTools: mcpTools,
            roleOverride: roleDefinition.llmOverride,
            mainModelSupportsVision: mainModelSupportsVision)
        else { return [] }
        reportOrphanCoordinatorIfNeeded(team: team)
        return Self.supersededRunnerStrip(
            Self.resolveToolSchemas(
                forDefinition: roleDefinition,
                team: team,
                allTeams: env.allTeams,
                selectedScheme: env.selectedScheme,
                isVisionConfigured: env.isVisionConfigured,
                approval: env.approval,
                autovisorTeamPolicy: env.autovisorTeamPolicy,
                mcpTools: env.mcpTools,
                macOSPolicy: env.macOSPolicy,
                exploratorySearchEnabled: env.exploratorySearchEnabled
            ),
            workSuperseded: workSuperseded)
    }

    /// Withholds `run_xcodebuild` / `run_xcodetests` from a role whose current step is
    /// already superseded.
    ///
    /// `holdDownstreamForRevision` deliberately does NOT cancel the requester of an approved
    /// change request: it marks it `.revisionRequested` and lets its step finish. Meanwhile
    /// the TARGET restarts immediately — for the engineer, every upstream is `.done` — and
    /// starts rewriting the tree. A verifier that then calls `run_xcodetests` to round off
    /// the report it is about to have replaced builds a half-rewritten tree: the result is
    /// red for a reason that is nobody's defect, "does not compile" goes into a report that
    /// the re-run discards anyway, and the engineer's own build waits behind it in the
    /// build gate. "A build does not write to the tree" is true and beside the point — it
    /// READS the tree, and the tree has one writer who is writing.
    ///
    /// Only the runners: the role must still be able to finish its step and submit its
    /// artifact, which is what releases the cascade.
    ///
    /// Two enforcement points read ONE predicate (`isWorkSuperseded`), the way the approval
    /// family does: this strip at step ENTRY (a re-entry of an already-superseded step
    /// ships no runners), and the executor's per-iteration withhold
    /// (`ToolUnavailabilityReason.workSuperseded`) for the case this was written for —
    /// the status flips from INSIDE the requester's own loop, after entry resolved the
    /// schema, and until 2026-09-11 nothing re-read it, so the runners
    /// stayed for the whole of the step the approval reply promised they were gone from.
    nonisolated static func supersededRunnerStrip(
        _ schemas: [ToolSchema], workSuperseded: Bool
    ) -> [ToolSchema] {
        guard workSuperseded else { return schemas }
        return schemas.filter { !supersededRunners.contains($0.name) }
    }

    /// The tools a superseded role loses — the two build runners, nothing else.
    nonisolated static let supersededRunners: Set<String> = [
        ToolNames.runXcodebuild, ToolNames.runXcodetests,
    ]

    /// Whether `roleID`'s current output is already scheduled to be thrown away: an
    /// approved change request marked it `.revisionRequested` while its step still runs
    /// (`holdDownstreamForRevision` does not cancel the requester). Read from the RUN, not
    /// from any cached flag, so the entry-time resolver and every later iteration answer
    /// from the same fact.
    nonisolated static func isWorkSuperseded(run: Run, roleID: String) -> Bool {
        run.roleStatuses[roleID] == .revisionRequested
    }

    /// The gates' and the resolver's one answer to "is a human there to approve": the
    /// team's Supervisor mode and Autovisor supervision of this task, through
    /// `ApprovalPresence`. Both gates spelled this inline until 2026-09-07; the resolver
    /// did not read it at all, which is how `bash` shipped to runs where every call was
    /// refused (KNOWN_ISSUES B3).
    func approvalHumanPresent(
        task: NTMSTask,
        step: StepExecution? = nil,
        supervisorMode: SupervisorMode
    ) -> Bool {
        let isAutovisorTask = resolveTeam(task: task)?.templateID == AutovisorConstants.teamTemplateID
        let isAutovisorInteractivePass: Bool
        if isAutovisorTask {
            let candidateStep = step
                ?? task.runs.last?.steps.first(where: { $0.status == .running })
                ?? task.runs.last?.steps.first
            isAutovisorInteractivePass = ApprovalPresence.isAutovisorInteractiveStep(
                step: candidateStep,
                hasQueuedSupervisorMessage: delegate?.hasQueuedHumanMessage(forTaskID: task.id) ?? false
            )
        } else {
            isAutovisorInteractivePass = false
        }
        return ApprovalPresence.humanPresent(
            supervisorMode: supervisorMode,
            underAutovisor: underAutovisorForApproval(task: task),
            isAutovisorInteractivePass: isAutovisorInteractivePass
        )
    }

    /// The external catalogue this run ships, read off the delegate and split on whether a
    /// human is there to approve.
    ///
    /// A METHOD rather than an expression at each use, because a step needs the same answer
    /// twice — once for the schema the model is shown, once for the handlers the runtime
    /// registers — and the manager can rebuild the snapshot between two reads. Two reads
    /// would then ship a tool the registry has no handler for, or register one the prompt
    /// never named. `resolveStepRuntime` calls this once and passes the value to both.
    func resolvedMCPTools(humanPresent: Bool) -> MCPResolvedTools {
        (delegate?.mcpTools ?? .empty).resolved(humanPresent: humanPresent)
    }

    /// Delegate-sourced inputs shared by both `toolSchemas` shims — kept in one
    /// place so the two entry points can't drift on which environment they read.
    ///
    /// `mcpTools` is the caller's already-resolved catalogue when it has one; `nil` means
    /// "read it here", which is what every surface that resolves a schema and nothing else
    /// wants.
    private func toolResolutionEnvironment(
        humanPresent: Bool,
        mcpTools: MCPResolvedTools? = nil,
        roleOverride: LLMOverride? = nil,
        mainModelSupportsVision: Bool? = nil
    ) -> (
        allTeams: [Team],
        selectedScheme: String?,
        isVisionConfigured: Bool,
        approval: ToolApprovalAvailability,
        autovisorTeamPolicy: AutovisorTeamPolicy,
        mcpTools: MCPResolvedTools,
        macOSPolicy: MacOSIntegrationPolicy,
        exploratorySearchEnabled: Bool
    )? {
        guard let delegate else { return nil }
        let visionAvailable: Bool
        if delegate.visionLLMConfig != nil {
            visionAvailable = true
        } else if let mainModelSupportsVision {
            visionAvailable = mainModelSupportsVision
        } else {
            let effective = Self.buildEffectiveConfig(
                globalConfig: delegate.globalLLMConfig, roleOverride: roleOverride)
            visionAvailable = cachedMainModelSeesImages(config: effective) == true
        }
        return (
            allTeams: delegate.snapshot?.workFolder.teams ?? [],
            selectedScheme: delegate.snapshot?.workFolder.settings.selectedScheme,
            isVisionConfigured: visionAvailable,
            // The same two policies the gates evaluate against — one source, no drift.
            approval: ToolApprovalAvailability(
                bashMode: delegate.bashPolicy.mode,
                computerUseMode: delegate.computerUsePolicy.mode,
                humanPresent: humanPresent),
            autovisorTeamPolicy: delegate.snapshot.map { AutovisorTeamPolicy(settings: $0.workFolder.settings) } ?? .unrestricted,
            // Frozen for the step's whole life: the catalogue can change under a running
            // step, and the wire is append-only, so re-reading it per iteration would
            // rewrite a prompt the server has already cached. Drift is reported on the one
            // call that hits it instead (`ToolUnavailabilityReason.mcpToolChanged`).
            mcpTools: mcpTools ?? resolvedMCPTools(humanPresent: humanPresent),
            macOSPolicy: delegate.macOSIntegrationsPolicy,
            exploratorySearchEnabled: delegate.exploratorySearchEnabled
        )
    }

    /// Pure subset of `toolSchemas` — orchestrator-free. Inputs are explicit
    /// instead of pulled from `delegate.snapshot`, so non-runtime callers
    /// (FirstPromptRenderer, future preview/audit tools) can reuse the same
    /// resolution logic without standing up an `LLMExecutionService` instance.
    /// The instance method above is a thin shim that fills the explicit
    /// parameters from the delegate's snapshot.
    ///
    /// `nonisolated` because the body touches no `@MainActor` state — all
    /// inputs are passed in explicitly, all callees (`Team`, `Role`,
    /// `ToolDefinitionRegistry.shared.allToolSchemas`, the per-role schema
    /// builders) are themselves `nonisolated`. Lets the renderer call it
    /// from a non-main-actor context.
    ///
    /// - Parameter mcpTools: the external tools this run ships, already split on whether a
    ///   human is there to approve a call. `.empty` by default, and the default is a true
    ///   statement rather than a convenience — a caller with no MCP manager has no servers,
    ///   which is exactly what `.empty` says. (`approval` has no default for the opposite
    ///   reason: an implicit "feature off" there would be a claim, and a wrong one.)
    nonisolated static func resolveToolSchemas(
        for role: Role,
        team: Team?,
        allTeams: [Team] = [],
        selectedScheme: String? = nil,
        isVisionConfigured: Bool = false,
        approval: ToolApprovalAvailability,
        autovisorTeamPolicy: AutovisorTeamPolicy = .unrestricted,
        mcpTools: MCPResolvedTools = .empty,
        macOSPolicy: MacOSIntegrationPolicy = .default,
        exploratorySearchEnabled: Bool = true
    ) -> [ToolSchema] {
        // 1. Find role definition — findRole handles id, systemRoleID, and name (custom roles
        // created via Role.fromDefinition carry the role's name, not its id, in `.custom(id:)`).
        //
        // This lookup is LOSSY and callers holding a definition must NOT round-trip
        // through it — see the `forDefinition:` overload below.
        if let roleDefinition = team?.findRole(byIdentifier: role.baseID) {
            return resolveToolSchemas(
                forDefinition: roleDefinition,
                team: team,
                allTeams: allTeams,
                selectedScheme: selectedScheme,
                isVisionConfigured: isVisionConfigured,
                approval: approval,
                autovisorTeamPolicy: autovisorTeamPolicy,
                mcpTools: mcpTools,
                macOSPolicy: macOSPolicy,
                exploratorySearchEnabled: exploratorySearchEnabled
            )
        }

        if let team {
            // Always-on so stale `systemRoleID` / id collisions surface in release logs,
            // not just DEBUG builds — otherwise the role silently runs with the wrong tools.
            print("[LLMExecutionService] WARNING: role \(role.baseID) not found in team "
                + "'\(team.name)' — using fallback tool IDs")
        }
        // Fall back to defaults for built-in roles (only when no team role found)
        return resolveToolSchemasCore(
            allowedIDs: SystemTemplates.fallbackToolIDs[role.baseID] ?? SystemTemplates.fallbackCustomRoleToolIDs,
            roleDefinition: nil,
            isAutovisorManagerRole: role.baseID == AutovisorConstants.managerRoleSystemID,
            team: team,
            allTeams: allTeams,
            selectedScheme: selectedScheme,
            isVisionConfigured: isVisionConfigured,
            approval: approval,
            autovisorTeamPolicy: autovisorTeamPolicy,
            mcpTools: mcpTools,
            macOSPolicy: macOSPolicy,
            exploratorySearchEnabled: exploratorySearchEnabled
        )
    }

    /// Same resolution, entered with the role DEFINITION already in hand.
    ///
    /// Prefer this over the `Role`-taking overload whenever you have a
    /// `TeamRoleDefinition`. `Role.fromDefinition` collapses every role sharing a
    /// `systemRoleID` onto one enum case, and `Team.findRole` then returns the
    /// FIRST such role — so a `definition → Role → findRole` round-trip can hand
    /// back a *different* role's toolset, silently (the lookup succeeds, so the
    /// warning above never fires). One "Duplicate" click on a system role in the
    /// team editor reaches that state: `handleDuplicateRole` copies `systemRoleID`
    /// verbatim. Entering with the definition skips the lossy hop entirely.
    nonisolated static func resolveToolSchemas(
        forDefinition roleDefinition: TeamRoleDefinition,
        team: Team?,
        allTeams: [Team] = [],
        selectedScheme: String? = nil,
        isVisionConfigured: Bool = false,
        approval: ToolApprovalAvailability,
        autovisorTeamPolicy: AutovisorTeamPolicy = .unrestricted,
        mcpTools: MCPResolvedTools = .empty,
        macOSPolicy: MacOSIntegrationPolicy = .default,
        exploratorySearchEnabled: Bool = true
    ) -> [ToolSchema] {
        resolveToolSchemasCore(
            allowedIDs: Set(roleDefinition.toolIDs),
            roleDefinition: roleDefinition,
            // `fromDefinition` is the FORWARD direction (definition → enum) and is
            // deterministic; only the reverse lookup is lossy. Computing the step-8
            // arm this way keeps it byte-identical to what the `Role`-taking entry
            // point produced before this split.
            isAutovisorManagerRole: Role.fromDefinition(roleDefinition).baseID
                == AutovisorConstants.managerRoleSystemID,
            team: team,
            allTeams: allTeams,
            selectedScheme: selectedScheme,
            isVisionConfigured: isVisionConfigured,
            approval: approval,
            autovisorTeamPolicy: autovisorTeamPolicy,
            mcpTools: mcpTools,
            macOSPolicy: macOSPolicy,
            exploratorySearchEnabled: exploratorySearchEnabled
        )
    }

    /// Shared core of both entry points: everything from candidate-set assembly
    /// (step 3) through the Autovisor hard gate (step 8). `roleDefinition` is nil
    /// only on the fallback-IDs path, where no definition exists by construction.
    private nonisolated static func resolveToolSchemasCore(
        allowedIDs: Set<String>,
        roleDefinition: TeamRoleDefinition?,
        isAutovisorManagerRole: Bool,
        team: Team?,
        allTeams: [Team],
        selectedScheme: String?,
        isVisionConfigured: Bool,
        approval: ToolApprovalAvailability,
        autovisorTeamPolicy: AutovisorTeamPolicy,
        mcpTools: MCPResolvedTools,
        macOSPolicy: MacOSIntegrationPolicy,
        exploratorySearchEnabled: Bool
    ) -> [ToolSchema] {

        var candidates = buildToolCandidateSet(allowedIDs: allowedIDs)
        let isAutovisor = team?.templateID == AutovisorConstants.teamTemplateID || isAutovisorManagerRole
        let askSupervisorAllowed = team?.settings.supervisorMode != .off

        stripScopeGatedTools(
            &candidates.allowedTools,
            isAutovisorManagerRole: isAutovisorManagerRole,
            team: team
        )
        stripEnvironmentGatedTools(
            &candidates.allowedTools,
            selectedScheme: selectedScheme,
            isVisionConfigured: isVisionConfigured,
            approval: approval
        )
        customizeDynamicToolSchemas(
            &candidates.allowedTools,
            allTeams: allTeams,
            autovisorTeamPolicy: autovisorTeamPolicy,
            exploratorySearchEnabled: exploratorySearchEnabled
        )
        autoInjectAskSupervisor(
            &candidates.allowedTools,
            allTools: candidates.allTools,
            roleDefinition: roleDefinition,
            team: team,
            askSupervisorAllowed: askSupervisorAllowed
        )
        pairAskSupervisorTools(
            &candidates.allowedTools,
            allTools: candidates.allTools,
            askSupervisorAllowed: askSupervisorAllowed
        )
        injectCreateArtifactSchema(&candidates.allowedTools, roleDefinition: roleDefinition)
        injectDelegationPack(
            &candidates.allowedTools,
            allTools: candidates.allTools,
            roleDefinition: roleDefinition,
            team: team,
            allTeams: allTeams
        )
        applyAutovisorAndModeGates(
            &candidates.allowedTools,
            allTools: candidates.allTools,
            isAutovisor: isAutovisor,
            askSupervisorAllowed: askSupervisorAllowed,
            humanPresent: approval.humanPresent,
            macOSPolicy: macOSPolicy
        )
        // 9. External MCP tools, appended after every built-in one to keep segment-0 prefix stable.
        return candidates.allowedTools + mcpToolSchemas(allowedIDs: allowedIDs, mcpTools: mcpTools)
    }

    private struct ToolCandidateSet {
        let allTools: [ToolSchema]
        var allowedTools: [ToolSchema]
    }

    private nonisolated static func buildToolCandidateSet(allowedIDs: Set<String>) -> ToolCandidateSet {
        // 3. Build the candidate set from the LIVE handler registry overlaid with persisted overrides.
        let persistedByName = Dictionary(
            ToolDefinitionRegistry.shared.allToolSchemas().map { ($0.name, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let allTools = ToolHandlerRegistry.allSchemas.map { persistedByName[$0.name] ?? $0 }
        let unavailable = ToolHandlerRegistry.unavailableToRoles
        let allowedTools = allTools.filter { toolDef in
            allowedIDs.contains(toolDef.name) && !unavailable.contains(toolDef.name)
        }
        return ToolCandidateSet(allTools: allTools, allowedTools: allowedTools)
    }

    private nonisolated static func stripScopeGatedTools(
        _ allowedTools: inout [ToolSchema],
        isAutovisorManagerRole: Bool,
        team: Team?
    ) {
        // 3.0 Delegation tools and 3.0d macOS integration tools always come from auto-injection.
        allowedTools.removeAll { ToolHandlerRegistry.delegationToolsExcludedFromToolIDs.contains($0.name) }
        allowedTools.removeAll { ToolNames.macOSIntegrationTools.contains($0.name) }

        // 3.0b Management tools belong exclusively to the Autovisor manager role/team.
        if !isAutovisorManagerRole, team?.templateID != AutovisorConstants.teamTemplateID {
            let managerOnly = Set(AutovisorConstants.managerMandatoryToolIDs)
            allowedTools.removeAll { managerOnly.contains($0.name) }
        }
        stripCollaborationToolsWithoutPartners(&allowedTools, team: team)
    }

    private nonisolated static func stripCollaborationToolsWithoutPartners(
        _ allowedTools: inout [ToolSchema],
        team: Team?
    ) {
        guard let team else { return }
        // 3.0c Withhold meeting/change-request tools when meetings are off or lack a partner.
        if !team.canHoldMeetings {
            allowedTools.removeAll {
                $0.name == ToolNames.requestTeamMeeting || $0.name == ToolNames.requestChanges
            }
        }
        if !team.hasTeammatePartner {
            allowedTools.removeAll { $0.name == ToolNames.askTeammate }
        }
    }

    private nonisolated static func stripEnvironmentGatedTools(
        _ allowedTools: inout [ToolSchema],
        selectedScheme: String?,
        isVisionConfigured: Bool,
        approval: ToolApprovalAvailability
    ) {
        // 3.1 Xcode build/test tools require a configured scheme.
        if selectedScheme == nil {
            allowedTools.removeAll {
                $0.name == ToolNames.runXcodebuild || $0.name == ToolNames.runXcodetests
            }
        }
        // 3.2 Vision tool requires a configured vision model.
        if !isVisionConfigured {
            allowedTools.removeAll { $0.name == ToolNames.analyzeImage }
        }
        // 3.2-bis Withhold computer-use tools that cannot run under the current approval state.
        switch approval.computerUse {
        case .withheld:
            let computerUse: Set<String> = ToolHandlerRegistry.computerUseTools
            allowedTools.removeAll { computerUse.contains($0.name) }
        case .readOnlyUnattended:
            let mutating: Set<String> = ToolHandlerRegistry.computerUseMutatingTools
            allowedTools.removeAll { mutating.contains($0.name) }
        case .available:
            break
        }
        // 3.2-ter Withhold `bash` + `bash_output` when no command could run.
        if approval.bash.isWithheld {
            let shell: Set<String> = ToolHandlerRegistry.shellTools
            allowedTools.removeAll { shell.contains($0.name) }
        }
    }

    private nonisolated static func customizeDynamicToolSchemas(
        _ allowedTools: inout [ToolSchema],
        allTeams: [Team],
        autovisorTeamPolicy: AutovisorTeamPolicy,
        exploratorySearchEnabled: Bool
    ) {
        // 3.3 Embed team catalog inline in `create_managed_task`.
        if let index = allowedTools.firstIndex(where: { $0.name == ToolNames.createManagedTask }) {
            allowedTools[index] = CreateManagedTaskTool.buildSchema(
                allTeams: allTeams, policy: autovisorTeamPolicy)
        }
        // 3.3b Omit `exploratory` from `search` when exploratory search is disabled.
        if !exploratorySearchEnabled,
           let index = allowedTools.firstIndex(where: { $0.name == ToolNames.search }) {
            allowedTools[index] = SearchTool.buildSchema(exploratoryEnabled: false)
        }
    }

    private nonisolated static func autoInjectAskSupervisor(
        _ allowedTools: inout [ToolSchema],
        allTools: [ToolSchema],
        roleDefinition: TeamRoleDefinition?,
        team: Team?,
        askSupervisorAllowed: Bool
    ) {
        // 4. Auto-inject plain `ask_supervisor` for non-producing, non-observer roles except Autovisor.
        guard let roleDefinition,
              roleDefinition.shouldAutoInjectAskSupervisor,
              askSupervisorAllowed,
              team?.templateID != AutovisorConstants.teamTemplateID,
              !allowedTools.contains(where: { $0.name == ToolNames.askSupervisor }),
              let supervisorTool = allTools.first(where: { $0.name == ToolNames.askSupervisor }) else {
            return
        }
        allowedTools.append(supervisorTool)
    }

    private nonisolated static func pairAskSupervisorTools(
        _ allowedTools: inout [ToolSchema],
        allTools: [ToolSchema],
        askSupervisorAllowed: Bool
    ) {
        // 4-bis. Keep `ask_supervisor` and `ask_supervisor_form` paired in deterministic order.
        guard askSupervisorAllowed else { return }
        let hasPlainAsk = allowedTools.contains { $0.name == ToolNames.askSupervisor }
        let hasForm = allowedTools.contains { $0.name == ToolNames.askSupervisorForm }
        if hasForm, !hasPlainAsk,
           let plainAsk = allTools.first(where: { $0.name == ToolNames.askSupervisor }) {
            allowedTools.append(plainAsk)
        }
        if hasPlainAsk, !hasForm,
           let form = allTools.first(where: { $0.name == ToolNames.askSupervisorForm }) {
            allowedTools.append(form)
        }
    }

    private nonisolated static func injectCreateArtifactSchema(
        _ allowedTools: inout [ToolSchema],
        roleDefinition: TeamRoleDefinition?
    ) {
        // 5. Build `create_artifact` per role so deliverable names are constrained as an enum.
        guard let roleDefinition,
              !roleDefinition.dependencies.producesArtifacts.isEmpty,
              !roleDefinition.isSupervisor else {
            return
        }
        let built = CreateArtifactTool.buildSchema(role: roleDefinition)
        if let index = allowedTools.firstIndex(where: { $0.name == ToolNames.createArtifact }) {
            allowedTools[index] = built
        } else {
            allowedTools.append(built)
        }
    }

    private nonisolated static func injectDelegationPack(
        _ allowedTools: inout [ToolSchema],
        allTools: [ToolSchema],
        roleDefinition: TeamRoleDefinition?,
        team: Team?,
        allTeams: [Team]
    ) {
        // 7. Auto-inject the 4-tool delegation pack when enabled and at least one target is usable.
        guard let roleDefinition,
              let team,
              team.delegationEnabled(for: roleDefinition),
              hasUsableDelegationTarget(for: roleDefinition, allTeams: allTeams) else {
            return
        }
        if !allowedTools.contains(where: { $0.name == ToolNames.delegateToTeam }) {
            allowedTools.append(DelegateToTeamTool.buildSchema(role: roleDefinition, allTeams: allTeams))
        }
        let companionPack = [
            ToolNames.cancelDelegation,
            ToolNames.resumeDelegation,
            ToolNames.forwardToTeam,
        ]
        for toolName in companionPack {
            guard !allowedTools.contains(where: { $0.name == toolName }),
                  let schema = allTools.first(where: { $0.name == toolName }) else { continue }
            allowedTools.append(schema)
        }
    }

    private nonisolated static func hasUsableDelegationTarget(
        for roleDefinition: TeamRoleDefinition,
        allTeams: [Team]
    ) -> Bool {
        if roleDefinition.allowDelegationToGeneratedTeams { return true }
        let allowedSet = Set(roleDefinition.allowedDelegationTeamIDs)
        return allTeams.contains { allowedSet.contains($0.id) && !$0.isChatMode }
    }

    private nonisolated static func applyAutovisorAndModeGates(
        _ allowedTools: inout [ToolSchema],
        allTools: [ToolSchema],
        isAutovisor: Bool,
        askSupervisorAllowed: Bool,
        humanPresent: Bool,
        macOSPolicy: MacOSIntegrationPolicy
    ) {
        // 8. Autovisor hard gate: strip supervisor-ask tools; on interactive passes offer only the form.
        if isAutovisor {
            allowedTools.removeAll { ToolNames.supervisorAskTools.contains($0.name) }
            if humanPresent,
               let formTool = allTools.first(where: { $0.name == ToolNames.askSupervisorForm }) {
                allowedTools.append(formTool)
            }
        }
        // 8b. Ask Supervisor mode Off strips both parking tools regardless of explicit `toolIDs`.
        if !askSupervisorAllowed {
            allowedTools.removeAll { ToolNames.supervisorAskTools.contains($0.name) }
        }
        // 8c. Native macOS integrations (Autovisor only), appended deterministically before MCP tools.
        if isAutovisor {
            let macOSSchemas = [
                MacOSCalendarTool.buildSchema(policy: macOSPolicy, humanPresent: humanPresent),
                MacOSRemindersTool.buildSchema(policy: macOSPolicy, humanPresent: humanPresent),
                MacOSContactsTool.buildSchema(policy: macOSPolicy, humanPresent: humanPresent),
            ].compactMap { $0 }
            allowedTools.append(contentsOf: macOSSchemas)
        }
    }

    /// The MCP tools a role's grants reach, as schemas, in the snapshot's own (slug, name)
    /// order.
    ///
    /// **Appended after the built-ins, and that position is load-bearing.** The tool list is
    /// rendered into segment 0 of the system prompt, which the server caches as a prefix;
    /// inserting anywhere else would shift every built-in below it and re-prefill the whole
    /// request the first time a server connects. Last also makes the `.empty` case
    /// byte-identical to the prompt this app built before MCP existed — a concatenation with
    /// nothing is the same array.
    ///
    /// The withholding decision is NOT made here: `MCPToolsSnapshot.resolved(humanPresent:)`
    /// already split the catalogue per tool, and this ships the `shipped` half only. A granted
    /// tool that could never reach a decision in this run is therefore absent from the schema
    /// and recognised by the executor's classifier instead (`approval_unavailable`), the same
    /// shape `bash` and the computer-use family use.
    nonisolated static func mcpToolSchemas(
        allowedIDs: Set<String>, mcpTools: MCPResolvedTools
    ) -> [ToolSchema] {
        guard !mcpTools.shipped.isEmpty else { return [] }
        return mcpTools.granted(by: allowedIDs).shipped.map {
            ToolSchema(
                name: $0.modelFacingName,
                description: $0.descriptor.displayDescription,
                parameters: $0.descriptor.inputSchema)
        }
    }

    /// Removes blocked tools from schemas when no real work folder is open.
    /// `nonisolated`: pure filter, no MainActor state touched.
    nonisolated static func filterForDefaultStorage(_ tools: [ToolSchema], isDefaultStorage: Bool) -> [ToolSchema] {
        guard isDefaultStorage else { return tools }
        let blocked = ToolHandlerRegistry.defaultStorageBlocked
        return tools.filter { !blocked.contains($0.name) }
    }

    /// True when `<workFolderRoot>/.git` exists (dir or worktree/submodule file).
    /// Does not walk upward: git tools always run with `workFolderRoot` as `cwd`.
    nonisolated static func isGitRepository(at workFolderRoot: URL, fileManager: FileManager = .default) -> Bool {
        fileManager.fileExists(atPath: workFolderRoot.appendingPathComponent(".git").path)
    }

    /// Strips git tools from schemas when the work folder isn't a git repository.
    /// `GitErrorClassifier.notARepositoryError` remains as a runtime fallback.
    /// `nonisolated`: pure filter (FileManager `.git` read is documented as thread-safe).
    nonisolated static func filterForGitAvailability(
        _ tools: [ToolSchema],
        workFolderRoot: URL,
        fileManager: FileManager = .default
    ) -> [ToolSchema] {
        if isGitRepository(at: workFolderRoot, fileManager: fileManager) { return tools }
        let gitTools = ToolHandlerRegistry.gitReadTools.union(ToolHandlerRegistry.gitWriteTools)
        return tools.filter { !gitTools.contains($0.name) }
    }
}

// MARK: - Turns for the person alone

nonisolated extension LLMMessage {
    /// Whether this turn was written for the PERSON alone — never sent, and never to be handed to
    /// a model by a reader of the display record (`ConversationReplay.rebuildFromDisplayRecord`,
    /// `DelegatedSupervisorAnswerService.buildSeed`).
    ///
    /// The context's own answer (`MessageSourceContext.isForThePersonOnly`), plus the pre-flight's
    /// notes an earlier build wrote untagged — a `.system` turn in the pre-flight's own words
    /// (`LLMExecutionService.isPreflightNoteText`). Until 2026-11-30 those reached a model on the
    /// degraded replay, address and all, although the tag's closure said no reader did.
    var isForThePersonOnly: Bool {
        if let sourceContext { return sourceContext.isForThePersonOnly }
        return role == .system && LLMExecutionService.isPreflightNoteText(content)
    }
}
