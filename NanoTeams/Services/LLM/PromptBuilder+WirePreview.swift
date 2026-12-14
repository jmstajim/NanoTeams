import AppKit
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

    /// Same payload as `buildWirePromptPreview`, but rendered as an
    /// `NSAttributedString` with category-colored runs for resolved placeholders.
    /// The trailing global-context separator and Harmony tool-schema block are
    /// emitted as plain monospaced runs.
    ///
    /// No `PlaceholderAttachment` chips materialize — every placeholder is
    /// resolved (synthetic preview values for runtime-only slots like
    /// `meetingTopic`), so the body matches the plain string verbatim.
    static func buildWirePromptPreviewAttributed(
        kind: WirePromptKind,
        inputs: WirePreviewInputs
    ) throws(WirePreviewError) -> NSAttributedString {
        try guardRenderable(team: inputs.team)

        let tools = resolveWirePreviewTools(kind: kind, inputs: inputs)
        let (template, definitions) = wirePreviewTemplateAndDefs(kind: kind, team: inputs.team)
        let values = wirePreviewValues(kind: kind, inputs: inputs)

        let body = PlaceholderParser.attributedString(
            from: template,
            placeholders: definitions,
            resolvedValues: values
        )
        let result = NSMutableAttributedString(attributedString: body)
        // Mirror plain-path `TemplateResolver.resolveSystemPrompt` ordering:
        // strip orphan `Team purpose:` labels BEFORE collapsing blank lines so
        // the removed line's neighbouring newlines collapse correctly.
        stripOrphanInlineLabelsInAttributed(result)
        collapseAttributedBlankLines(result)
        // Mirror plain-path orphan-header strip so the attributed and plain
        // renderers stay byte-equivalent when chips resolve to empty values.
        stripOrphanHeadersInAttributed(result)
        trimAttributedLeadingTrailingWhitespace(result)

        let monoFont = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        let plainAttrs: [NSAttributedString.Key: Any] = [
            .font: monoFont,
            .foregroundColor: Colors.nsTextPrimary,
        ]

        // The chip-less fallback sections (`## Skills`, `## Global guidance`) — the runtime's
        // own list and block (`TemplateResolver.chipLessFallbackSections` / `sectionsBlock`),
        // spliced where the runtime splices them: before a trailing `## Final reminder`. This
        // path appended global guidance AFTER the reminder and never emitted the skills
        // fallback at all until 2026-11-30, so a chip-less custom team's preview showed a
        // prompt the wire does not send. Suppressed for an empty body, as at runtime.
        let bodyTrimmed = result.string.trimmingCharacters(in: .whitespacesAndNewlines)
        if !bodyTrimmed.isEmpty,
           let sections = TemplateResolver.sectionsBlock(TemplateResolver.chipLessFallbackSections(
               template: template, globalContext: inputs.globalContext,
               roleSkills: values["roleSkills"] ?? ""))
        {
            splicing(
                NSAttributedString(string: sections, attributes: plainAttrs),
                into: result, separatorAttributes: plainAttrs)
        }

        // Harmony `## Tool Calling` block is the resolved tools surface — same
        // semantic category as the inline `{toolList}` placeholder ("tools"
        // → orange). Coloring the whole block matches the chip palette in the
        // template editor so users see one consistent visual language for
        // tools across all surfaces.
        //
        // Self-detection: anchor on the resolved Harmony body marker in the
        // already-resolved attributed body, mirroring `ChatWireProjection.systemPrompt`
        // (which the plain path calls). This is more robust than checking the
        // source-template substring (which would miss legacy `{toolCallingBlock}`
        // resolutions and could be fooled by commented-out chip text). Spliced
        // where the wire splices it — before a trailing `## Final reminder`.
        let templateHasToolCallingChip = result.string.contains(
            NativeLMStudioClient.toolBlockMarker)
        if !tools.isEmpty && !templateHasToolCallingChip {
            let toolsAttrs: [NSAttributedString.Key: Any] = [
                .font: monoFont,
                .foregroundColor: PlaceholderAttachment.color(for: "tools"),
            ]
            splicing(
                NSAttributedString(
                    string: NativeLMStudioClient.buildToolSchemaSection(
                        tools: tools, mode: inputs.toolCallingMode),
                    attributes: toolsAttrs),
                into: result, separatorAttributes: toolsAttrs)
        }

        return result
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

    private static func guardRenderable(team: Team?) throws(WirePreviewError) {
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

    /// Splices `block` into `result` exactly where `TemplateResolver` splices a block into the
    /// plain string: before a trailing `## Final reminder` (with the head's surrounding
    /// whitespace trimmed, as `trimmingCharacters` would), else appended after a blank line —
    /// and alone when `result` is empty, as `appendingToolCallingSection` returns the section
    /// alone. The cut is `TemplateResolver.finalReminderSplit`, so the attributed preview and
    /// the wire cannot disagree on where a block lands.
    private static func splicing(
        _ block: NSAttributedString,
        into result: NSMutableAttributedString,
        separatorAttributes: [NSAttributedString.Key: Any]
    ) {
        let text = result.string
        guard !text.isEmpty else {
            result.append(block)
            return
        }
        let blankLine = NSAttributedString(string: "\n\n", attributes: separatorAttributes)
        guard let split = TemplateResolver.finalReminderSplit(in: text) else {
            result.append(blankLine)
            result.append(block)
            return
        }
        let insertion = NSMutableAttributedString(attributedString: blankLine)
        insertion.append(block)
        insertion.append(blankLine)
        // The gap first: it lies AFTER the leading whitespace, so deleting that afterwards
        // leaves the gap's replacement where it was put.
        result.replaceCharacters(in: NSRange(split.head.upperBound..<split.tailStart, in: text), with: insertion)
        result.deleteCharacters(in: NSRange(text.startIndex..<split.head.lowerBound, in: text))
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
            "roleGuidance": wirePreviewCollaborationRoleGuidance(role: role, team: team),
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
            "roleGuidance": wirePreviewMeetingRoleGuidance(role: role, team: team),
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

    /// Meeting role guidance — mirrors `MeetingStreamingService.buildSpeakerSystemPrompt`:
    /// the role's MEETING body when authored, else its step prompt; the same
    /// team-membership rule as the consultation guidance below.
    private static func wirePreviewMeetingRoleGuidance(
        role: TeamRoleDefinition,
        team: Team?
    ) -> String {
        if team?.findRole(byIdentifier: role.id) != nil {
            return role.resolvedMeetingGuidance
        }
        let builtIn = Role.fromDefinition(role)
        return SystemTemplates.roles[builtIn.baseID]?.resolvedMeetingGuidance ?? ""
    }

    /// Consultation role guidance — fall back to `SystemTemplates`
    /// ONLY when the role isn't in the team. Empty `role.prompt` returns "".
    /// Different from step execution's aggressive trim+fallback — both runtime
    /// builders match this contract.
    private static func wirePreviewCollaborationRoleGuidance(
        role: TeamRoleDefinition,
        team: Team?
    ) -> String {
        if team?.findRole(byIdentifier: role.id) != nil {
            return role.prompt
        }
        let builtIn = Role.fromDefinition(role)
        return SystemTemplates.roles[builtIn.baseID]?.prompt ?? ""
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

    /// Mirror of `TemplateResolver.stripOrphanHeaders` for `NSMutableAttributedString`.
    /// Fixed-point regex pass over the underlying string, deleting any `^## …\n`
    /// header line whose body is empty (only whitespace until the next `^##` or
    /// end-of-string). Chip attachments don't sit inside header lines so they're
    /// untouched.
    private static func stripOrphanHeadersInAttributed(_ mas: NSMutableAttributedString) {
        let pattern = #"(?m)^##[ \t]+[^\n]*\n[\s]*(?=^##[ \t]|\z)"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else {
            return
        }
        for _ in 0..<8 {
            let nsRange = NSRange(location: 0, length: (mas.string as NSString).length)
            let matches = regex.matches(in: mas.string, range: nsRange).reversed()
            guard !matches.isEmpty else { break }
            for match in matches {
                mas.replaceCharacters(in: match.range, with: "")
            }
        }
        // Trailing-header case (header line with no body till EOS).
        let trailingPattern = #"(?m)^##[ \t]+[^\n]*[\s]*\z"#
        if let trailingRegex = try? NSRegularExpression(pattern: trailingPattern, options: []) {
            let nsRange = NSRange(location: 0, length: (mas.string as NSString).length)
            let matches = trailingRegex.matches(in: mas.string, range: nsRange).reversed()
            for match in matches {
                mas.replaceCharacters(in: match.range, with: "")
            }
        }
    }

    /// Mirror of `TemplateResolver.stripOrphanInlineLabels` for
    /// `NSMutableAttributedString`. Strips `^Team purpose:[ \t]*$\n?` orphans
    /// left when `{teamDescription}` resolves to an empty string. The `$`
    /// end-of-line anchor ensures non-empty values are never stripped. Chip
    /// attachments don't sit inside this line shape (the label is plain
    /// template text), so they're untouched.
    private static func stripOrphanInlineLabelsInAttributed(_ mas: NSMutableAttributedString) {
        let pattern = #"(?m)^Team purpose:[ \t]*$\n?"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else {
            return
        }
        let nsRange = NSRange(location: 0, length: (mas.string as NSString).length)
        let matches = regex.matches(in: mas.string, range: nsRange).reversed()
        for match in matches {
            mas.replaceCharacters(in: match.range, with: "")
        }
    }

    /// In-place trim of leading/trailing whitespace + newlines. Mirrors
    /// `String.trimmingCharacters(in: .whitespacesAndNewlines)` so attributed
    /// and plain renderers produce equivalent strings byte-for-byte after
    /// placeholder collapse leaves dangling padding around the body.
    private static func trimAttributedLeadingTrailingWhitespace(_ mas: NSMutableAttributedString) {
        let trimSet = CharacterSet.whitespacesAndNewlines
        let ns = mas.string as NSString
        var leading = 0
        while leading < ns.length,
              let scalar = (ns.substring(with: NSRange(location: leading, length: 1)).unicodeScalars.first),
              trimSet.contains(scalar) {
            leading += 1
        }
        var trailing = ns.length
        while trailing > leading,
              let scalar = (ns.substring(with: NSRange(location: trailing - 1, length: 1)).unicodeScalars.first),
              trimSet.contains(scalar) {
            trailing -= 1
        }
        // Trailing first so the leading range stays valid.
        if trailing < ns.length {
            mas.replaceCharacters(in: NSRange(location: trailing, length: ns.length - trailing), with: "")
        }
        if leading > 0 {
            mas.replaceCharacters(in: NSRange(location: 0, length: leading), with: "")
        }
    }

    /// In-place collapse of `\n{3,}` → `\n\n` on the attributed body.
    /// Reverse-walks matches so earlier ranges stay valid as the string shrinks.
    private static func collapseAttributedBlankLines(_ mas: NSMutableAttributedString) {
        // `try!` not `try?` — the pattern is a compile-time literal that
        // cannot fail to compile. Silent-skip-on-regex-failure would let an
        // unmaintained future change to the pattern silently desync the
        // attributed preview from the plain preview's blank-line collapse.
        let regex = try! NSRegularExpression(pattern: "\n{3,}")
        let fullRange = NSRange(location: 0, length: (mas.string as NSString).length)
        let matches = regex.matches(in: mas.string, range: fullRange).reversed()
        for match in matches {
            mas.replaceCharacters(in: match.range, with: "\n\n")
        }
    }
}
