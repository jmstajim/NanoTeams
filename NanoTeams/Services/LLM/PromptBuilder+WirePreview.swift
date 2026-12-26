import Foundation

/// LLM call site whose system prompt the preview reproduces.
///
/// - `.stepExecution`: step run loop. Full `resolveToolSchemas` pipeline,
///   Harmony tool-calling block appended.
/// - `.consultation`: `ask_teammate` flow. Runtime passes `tools: []` — no
///   Harmony block.
/// - `.meeting`: meeting turn. Tool pipeline filtered through
///   `MeetingCoordinator.filterMeetingTools`.
nonisolated enum WirePromptKind: Sendable {
    case stepExecution
    case consultation
    case meeting
}

nonisolated extension PromptBuilder {

    /// Where the project lives, for the tool-resolution pipeline. The type moved
    /// to `EffectiveToolset.Storage` once that pipeline gained a third consumer
    /// (the role-list tool badge); this alias keeps every existing
    /// `PromptBuilder.WireWorkFolder` spelling — and `.from(orchestratorURL:)` —
    /// resolving against the ONE definition instead of a parallel enum.
    typealias WireWorkFolder = EffectiveToolset.Storage

    /// Inputs for the wire-preview renderer — bundled so the renderer never
    /// touches orchestrator state. Callers thread these explicitly.
    struct WirePreviewInputs: Sendable {
        let role: TeamRoleDefinition
        let team: Team?
        let allTeams: [Team]
        let workFolder: WorkFolderProjection?
        /// Replaces the previous `(workFolderRoot: URL?, isDefaultStorage: Bool)`
        /// pair — see `WorkFolderState`.
        let workFolderState: WireWorkFolder
        let selectedScheme: String?
        let isVisionConfigured: Bool
        /// What the run could do with `bash` and the computer-use family — the two
        /// execution modes read against whether a human is there to approve
        /// (`ToolApprovalAvailability.forTeam` for a team-holding surface). Strip semantics
        /// live at `resolveToolSchemas` steps 3.2-bis / 3.2-ter; threading it here is what
        /// keeps the preview byte-identical to the wire.
        let approval: ToolApprovalAvailability
        /// The external tools the run would ship, already split on whether a human is there
        /// to approve. Default `.empty` — a preview surface that has not been handed a
        /// catalogue has none, and renders the bytes this app rendered before MCP existed.
        let mcpTools: MCPResolvedTools
        /// Native macOS integrations policy (Autovisor only) — mirrors
        /// `StoreConfiguration.effectiveMacOSIntegrationsPolicy` so the Autovisor
        /// wire preview reflects enabled Calendar / Reminders / Contacts tools
        /// byte-for-byte with runtime. Default `.default` (off) keeps existing
        /// call sites compiling and unchanged.
        let macOSPolicy: MacOSIntegrationPolicy
        let globalContext: String
        /// `.meeting` kind only: preview the prompt the **coordinator** would
        /// see at turn 1 (mid- and late-meeting branches are runtime-dynamic
        /// and not previewable in this single-turn model). UI surfaces can
        /// toggle this; default `false` matches the non-coordinator branch.
        /// Ignored for `.stepExecution` / `.consultation`.
        let isCoordinator: Bool
        /// Auto-discovered agent instruction files — mirrors the runtime
        /// `PromptBuilder.Context.agentInstructions` so the `{workFolderContext}`
        /// preview is byte-identical to the wire. Default `nil` keeps existing
        /// call sites compiling and renders as the legacy work-folder-context.
        let agentInstructions: AgentInstructionsSnapshot?
        /// Role-attached agent skills — mirrors the runtime
        /// `PromptBuilder.Context.attachedSkills` so the `{roleSkills}` preview is
        /// byte-identical to the wire. Default `[]` keeps existing call sites
        /// compiling and renders as the pre-skills prompt.
        let attachedSkills: [ResolvedRoleSkill]
        /// How the role's tools reach the model — decides what the `{toolCalling}` chip and
        /// the auto-appended block render. The sheets resolve it through the orchestrator
        /// (`resolveToolCallingMode(for:)`) for the role's EFFECTIVE config; the default keeps
        /// every existing call site rendering the prompt-taught bytes.
        let toolCallingMode: ToolCallingMode

        init(
            role: TeamRoleDefinition,
            team: Team?,
            allTeams: [Team],
            workFolder: WorkFolderProjection?,
            workFolderState: WireWorkFolder,
            selectedScheme: String?,
            isVisionConfigured: Bool,
            approval: ToolApprovalAvailability,
            mcpTools: MCPResolvedTools = .empty,
            macOSPolicy: MacOSIntegrationPolicy = .default,
            globalContext: String,
            isCoordinator: Bool = false,
            agentInstructions: AgentInstructionsSnapshot? = nil,
            attachedSkills: [ResolvedRoleSkill] = [],
            toolCallingMode: ToolCallingMode = .promptTaught
        ) {
            self.role = role
            self.team = team
            self.allTeams = allTeams
            self.workFolder = workFolder
            self.workFolderState = workFolderState
            self.selectedScheme = selectedScheme
            self.isVisionConfigured = isVisionConfigured
            self.approval = approval
            self.mcpTools = mcpTools
            self.macOSPolicy = macOSPolicy
            self.globalContext = globalContext
            self.isCoordinator = isCoordinator
            self.agentInstructions = agentInstructions
            self.attachedSkills = attachedSkills
            self.toolCallingMode = toolCallingMode
        }
    }

    /// Errors surfaced by the wire-preview renderer.
    enum WirePreviewError: Error, CustomStringConvertible, Equatable {
        /// Generated Team placeholder cannot be previewed — its real team is
        /// built by an LLM call at run time, so the first wire payload doesn't
        /// exist before the run.
        case generatedTeamNotRenderable

        /// Selected role id is not in the team — typically a stale selection
        /// when the sheet is open and the role got deleted from another
        /// surface. Without this, `TemplatePreviewSheet` falls through to an
        /// empty `WirePreviewRender` and the user sees a blank pane with no
        /// diagnostic.
        case roleNotFoundInTeam(roleID: String, teamName: String)

        var description: String {
            switch self {
            case .generatedTeamNotRenderable:
                return "This team uses the Generated Team placeholder; the real team is built by an LLM call at run time, so the first wire payload cannot be previewed before the run."
            case .roleNotFoundInTeam(let roleID, let teamName):
                return "Role \(roleID) is not in team '\(teamName)'. The role may have been deleted — pick another role to preview."
            }
        }
    }

    // MARK: - Public API

    /// Returns the resolved system_prompt string for the chosen call site.
    /// `.stepExecution` is byte-identity-tested against the production wire
    /// payload (`NativeChatRequest.systemPrompt` from
    /// `NativeLMStudioClient.buildRequest(...)`). `.consultation`
    /// / `.meeting` share the same `TemplateResolver.resolveSystemPrompt`
    /// pipeline as their runtime, so body parity is structural; the meeting
    /// Harmony block is appended via the same builder the runtime uses.
    static func buildWirePromptPreview(
        kind: WirePromptKind,
        inputs: WirePreviewInputs
    ) throws(WirePreviewError) -> String {
        try guardRenderable(team: inputs.team)
        let tools = resolveWirePreviewTools(kind: kind, inputs: inputs)
        let body = resolveWirePreviewBody(kind: kind, inputs: inputs)
        // The wire's own function, not a copy of it: the block lands where the request puts it.
        return ChatWireProjection.systemPrompt(text: body, tools: tools, mode: inputs.toolCallingMode)
    }

    // MARK: - Internal (test-visible) helpers

    /// Per-kind template + placeholder definitions. Internal visibility for
    /// the renderer's test surface.
    static func wirePreviewTemplateAndDefs(
        kind: WirePromptKind,
        team: Team?
    ) -> (template: String, definitions: [(key: String, label: String, category: String)]) {
        switch kind {
        case .stepExecution:
            return (team?.systemPromptTemplate ?? SystemTemplates.genericTemplate,
                    SystemTemplates.systemPromptPlaceholders)
        case .consultation:
            return (team?.consultationPromptTemplate ?? SystemTemplates.genericConsultationTemplate,
                    SystemTemplates.consultationPlaceholders)
        case .meeting:
            return (team?.meetingPromptTemplate ?? SystemTemplates.genericMeetingTemplate,
                    SystemTemplates.meetingPlaceholders)
        }
    }

    /// Per-kind resolved-values dictionary. Internal visibility for tests.
    static func wirePreviewValues(
        kind: WirePromptKind,
        inputs: WirePreviewInputs
    ) -> [String: String] {
        switch kind {
        case .stepExecution:
            return wirePreviewSystemValues(inputs: inputs)
        case .consultation:
            return wirePreviewConsultationValues(inputs: inputs)
        case .meeting:
            return wirePreviewMeetingValues(inputs: inputs)
        }
    }

    /// Filtered tool schemas the renderer attaches to the Harmony block.
    /// Internal visibility for tests.
    static func resolveWirePreviewTools(
        kind: WirePromptKind,
        inputs: WirePreviewInputs
    ) -> [ToolSchema] {
        switch kind {
        case .consultation:
            // Production passes `tools: []` to `streamChat` for consultations.
            return []
        case .stepExecution:
            return runtimeToolPipeline(inputs: inputs)
        case .meeting:
            // The flag, not the stored id. `WirePreviewInputs.isCoordinator` is the sheet's
            // chair toggle, and `wirePreviewMeetingValues` already honours it — reading
            // `meetingCoordinatorID` here made the preview contradict ITSELF before it ever
            // contradicted a vote: the toggle moved the coordinator hint and the tool block
            // stayed put. The runtime's rule is `speaker == the RESOLVED chair`
            // (`LLMExecutionService+TeamMeeting`), which since 1.9.18 need not be the stored
            // coordinator at all, so previewing a stand-in's turn is the point (DEBTS D-B12).
            return MeetingCoordinator.speakerTools(
                base: runtimeToolPipeline(inputs: inputs),
                isCoordinator: inputs.isCoordinator)
        }
    }

    // MARK: - Private

    static func guardRenderable(team: Team?) throws(WirePreviewError) {
        if team?.isGeneratedPlaceholder == true {
            throw .generatedTeamNotRenderable
        }
    }

    /// Resolves the body via `TemplateResolver.resolveSystemPrompt` — the
    /// shared helper that runtime step / consultation / meeting builders also
    /// use, so body parity is structural rather than test-enforced.
    private static func resolveWirePreviewBody(
        kind: WirePromptKind,
        inputs: WirePreviewInputs
    ) -> String {
        let (template, _) = wirePreviewTemplateAndDefs(kind: kind, team: inputs.team)
        let values = wirePreviewValues(kind: kind, inputs: inputs)
        return TemplateResolver.resolveSystemPrompt(
            template,
            placeholders: values,
            globalContext: inputs.globalContext,
            // Mirrors the runtime's chip-less fallback. `values` carries "" for
            // the consultation / meeting kinds, so only step execution can append.
            roleSkills: values["roleSkills"] ?? ""
        )
    }

    /// Step-execution placeholder dictionary — same keys, same string
    /// sources, same fallback chains as `PromptBuilder.buildChatMessages`.
    /// Reuses the same `PromptBuilder.build…` helpers (`buildTeamRolesLine`,
    /// `buildPositionContext`, `buildArtifactInstructions`, etc.) so refactors
    /// in one path can't silently desync the preview.
    private static func wirePreviewSystemValues(inputs: WirePreviewInputs) -> [String: String] {
        let roleDef = inputs.role
        let team = inputs.team
        let role = Role.fromDefinition(roleDef)

        let tools = resolveWirePreviewTools(kind: .stepExecution, inputs: inputs)
        let toolNames = tools.map(\.name).sorted()

        // Synthetic 1-step run — `buildTeamRolesLine` / `buildArtifactInstructions`
        // walk these structures.
        let step = StepExecution.make(for: roleDef)
        let run = Run(id: 0, steps: [step], teamID: team?.id)

        let teamRolesLine = buildTeamRolesLine(team: team, run: run)
        let teamDescriptionLine = buildTeamDescriptionLine(team: team)
        let positionContext = buildPositionContext(roleDefinition: roleDef, team: team)
        let (expectedArtifactsLine, artifactInstructionsBlock) = buildArtifactInstructions(
            step: step,
            teamArtifacts: team?.artifacts ?? []
        )
        let toolList = renderToolListPlaceholder(toolNames: toolNames)
        let hasTagProducingTools = !Set(toolNames).isDisjoint(with: MemoryTagStore.tagProducingTools)
        let conversationMechanics = buildConversationMechanicsGuidance(hasTagProducingTools: hasTagProducingTools)
        let workFolderContext = buildWorkFolderContextMessage(
            workFolder: inputs.workFolder,
            agentInstructions: inputs.agentInstructions,
            toolNames: Set(toolNames)
        ) ?? ""
        let roleGuidance = wirePreviewStepRoleGuidance(role: roleDef, builtIn: role)

        return [
            "roleName": roleDef.name,
            "teamName": team?.name ?? "(unknown team)",
            "teamDescription": teamDescriptionLine,
            "teamRoles": teamRolesLine,
            // Runtime emits this exact string on first iteration of a 1-step
            // run — must match for byte parity.
            "stepInfo": "",  // retired chip — resolves empty (matches runtime)
            "positionContext": positionContext,
            "roleGuidance": roleGuidance,
            "conversationMechanics": conversationMechanics,
            // Backwards-compat alias for stored team templates created before the
            // 2026-05 rename — keeps the wire-preview byte-identical to runtime
            // on legacy teams.json files.
            "contextAwareness": conversationMechanics,
            "workFolderContext": workFolderContext,
            "toolList": toolList,
            "expectedArtifacts": expectedArtifactsLine,
            "artifactInstructions": artifactInstructionsBlock,
            "stepEnding": SystemTemplates.stepEnding(
                producing: roleDef.producesArtifacts,
                canAskSupervisor: toolNames.contains(ToolNames.askSupervisor)),
            "globalContext": PromptBuilder.formatGlobalContext(inputs.globalContext),
            "roleSkills": PromptBuilder.formatRoleSkills(inputs.attachedSkills),
            "toolCalling": PromptBuilder.formatToolCallingBlock(tools: tools, mode: inputs.toolCallingMode),
            // Backwards-compat alias for stored templates with the older
            // `{toolCallingBlock}` placeholder name.
            "toolCallingBlock": PromptBuilder.formatToolCallingBlock(tools: tools, mode: inputs.toolCallingMode),
        ]
    }

    /// Consultation placeholder dictionary — mirrors the runtime
    /// `TeammateConsultationService.buildSystemPrompt`.
    private static func wirePreviewConsultationValues(inputs: WirePreviewInputs) -> [String: String] {
        let role = inputs.role
        let team = inputs.team
        return [
            "consultedRoleName": role.name,
            // Runtime resolves `{requestingRoleName}` generically: the persistent
            // consultation chat serves every requester and each question turn
            // names who is asking. Byte-identical to
            // `LLMExecutionService.buildConsultationSystemPrompt`.
            "requestingRoleName": "a teammate",
            // Consultation's role-guidance resolution returns roleDef.prompt
            // as-is (no trim+fallback for empty strings). Match it.
            "roleGuidance": wirePreviewRoleGuidance(
                role: role, team: team,
                roleGuidance: \.prompt,
                templateGuidance: \.prompt),
            "teamDescription": team?.description ?? "",
            "globalContext": PromptBuilder.formatGlobalContext(inputs.globalContext),
            // Role skills are step-execution-only by design. Mapped to "" rather
            // than left out so a hand-typed `{roleSkills}` chip resolves away
            // instead of shipping as a literal token — mirrors the runtime.
            "roleSkills": "",
        ]
    }

    /// Meeting placeholder dictionary — mirrors the runtime
    /// `MeetingStreamingService.buildSpeakerSystemPrompt`. Turn 1 baseline;
    /// `inputs.isCoordinator` toggles the coordinator vs non-coordinator
    /// branch. Late-meeting wrap-up / steering hints are runtime-dynamic and
    /// not previewable in this single-turn model.
    private static func wirePreviewMeetingValues(inputs: WirePreviewInputs) -> [String: String] {
        let role = inputs.role
        let team = inputs.team
        let tools = resolveWirePreviewTools(kind: .meeting, inputs: inputs)
        return [
            "speakerName": role.name,
            // Meeting role guidance mirrors `MeetingStreamingService.buildSpeakerSystemPrompt`:
            // the role's meeting body when authored, else its step prompt.
            "roleGuidance": wirePreviewRoleGuidance(
                role: role, team: team,
                roleGuidance: \.resolvedMeetingGuidance,
                templateGuidance: \.resolvedMeetingGuidance),
            "meetingTopic": "(example: meeting topic)",
            // Both RETIRED (2026-07) and resolved to "" by the runtime for EVERY speaker —
            // they were derived from `meeting.turnCount`, so they changed segment 0 on every
            // turn and the server re-prefilled the whole meeting; both moved into
            // `MeetingCoordinator.turnDirective`, last on the wire. The preview went on
            // emitting them, and its byte-identity test justified that by citing
            // `MeetingStreamingService:142-143` — a line that had stopped saying it. So a
            // user template still carrying the chip rendered a sentence the wire never sends
            // (DEBTS D-B12, same wave).
            "turnNumber": "",
            "coordinatorHint": "",
            "teamDescription": team?.description ?? "",
            "globalContext": PromptBuilder.formatGlobalContext(inputs.globalContext),
            // Step-execution-only by design — see `wirePreviewConsultationValues`.
            "roleSkills": "",
            "toolCalling": PromptBuilder.formatToolCallingBlock(tools: tools, mode: inputs.toolCallingMode),
            // Backwards-compat alias for stored templates with the older
            // `{toolCallingBlock}` placeholder name.
            "toolCallingBlock": PromptBuilder.formatToolCallingBlock(tools: tools, mode: inputs.toolCallingMode),
        ]
    }

    /// Step-execution role guidance — trim + empty-fallback to
    /// `SystemTemplates.roles[builtIn.baseID].prompt`. Built-in roles with an
    /// empty `roleDefinition.prompt` still emit canonical guidance.
    private static func wirePreviewStepRoleGuidance(
        role: TeamRoleDefinition,
        builtIn: Role
    ) -> String {
        let trimmed = role.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        return SystemTemplates.roles[builtIn.baseID]?.prompt ?? ""
    }

    /// Collaboration/meeting role guidance — fall back to `SystemTemplates`
    /// only when the role isn't in the team. Empty `role.prompt` returns `""`
    /// (unlike step execution's trim+fallback), matching both runtime builders.
    private static func wirePreviewRoleGuidance(
        role: TeamRoleDefinition,
        team: Team?,
        roleGuidance: (TeamRoleDefinition) -> String,
        templateGuidance: (SystemRoleTemplate) -> String
    ) -> String {
        if team?.findRole(byIdentifier: role.id) != nil {
            return roleGuidance(role)
        }
        let builtIn = Role.fromDefinition(role)
        return SystemTemplates.roles[builtIn.baseID].map(templateGuidance) ?? ""
    }

    /// Production tool-resolution pipeline, composed once in `EffectiveToolset`
    /// so the preview, the runtime and the role-list badge can't drift on which
    /// stages count. Enters with the DEFINITION (not `Role.fromDefinition`) —
    /// the reverse lookup binds a duplicated system role to its twin's toolset.
    private static func runtimeToolPipeline(inputs: WirePreviewInputs) -> [ToolSchema] {
        EffectiveToolset.resolve(
            role: inputs.role,
            team: inputs.team,
            allTeams: inputs.allTeams,
            storage: inputs.workFolderState,
            selectedScheme: inputs.selectedScheme,
            isVisionConfigured: inputs.isVisionConfigured,
            approval: inputs.approval,
            // Sourced from the real projection (single source of truth) so the
            // Autovisor Manager role's create_managed_task preview stays
            // byte-identical to the wire when generation is disabled for the folder.
            autovisorTeamPolicy: inputs.workFolder.map { AutovisorTeamPolicy(settings: $0.settings) } ?? .unrestricted,
            mcpTools: inputs.mcpTools,
            macOSPolicy: inputs.macOSPolicy
        )
    }
}
