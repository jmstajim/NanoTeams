import Foundation
@testable import NanoTeams

/// Renders the wire payload that production would send on the FIRST chat request
/// for a (team, role) pair, on the configured provider's wire (LM Studio by
/// default) — without a server, without running anything.
///
/// Reuses production assembly path (no parallel rendering logic):
///   1. `NTMSRepository.openOrCreateWorkFolder` to load the team catalog.
///   2. `LLMExecutionService.resolveToolSchemas` for the role's tool array
///      (the pure subset extracted out of the orchestrator-bound instance method).
///   3. `filterForDefaultStorage` + `filterForGitAvailability` to mirror
///      production's post-resolution tool strip (see `startStepExecution`).
///   4. `PromptBuilder.buildChatMessages` for system_prompt + initial input messages.
///   5. `LLMClientRouter.chatRequestBody` to fuse them into the body the router
///      would POST for that provider and mode — the client's own builder, same
///      encoder, same field names, same `## Tool Calling` placement.
///
/// Output is a JSON envelope `{ "wire": {...}, "render_meta": {...} }`:
///   - `wire` is char-identical to a record's `.body` field in a real
///     `network_log.json` (same encoder + same builder).
///   - `render_meta` describes resolution choices and breaks out the tools
///     array for audit (production inlines tool schemas into `system_prompt`,
///     so `tools[]` doesn't appear at top level — `render_meta.tools`
///     surfaces them separately).
///
/// The envelope keeps `wire` structurally identical to what `--from-logs`
/// extracts as `.body` from a real `network_log.json`, so the two surfaces
/// can be diffed without filtering.
enum FirstPromptRenderer {

    enum RenderError: Error, CustomStringConvertible {
        case workfolderNotFound(String)
        case teamNotFound(searched: String, available: [String])
        case roleNotFound(team: String, searched: String, available: [String])
        case ambiguousTeam(searched: String, matches: [String])
        case ambiguousRole(team: String, searched: String, matches: [String])
        case generatedTeamNotRenderable(String)
        case internalInvariantViolation(String)

        var description: String {
            switch self {
            case .workfolderNotFound(let path):
                return "workfolder not found at \(path) (expected .nanoteams/internal/ inside)"
            case .teamNotFound(let searched, let available):
                return "team not found: '\(searched)' (available: \(available.joined(separator: ", ")))"
            case .roleNotFound(let team, let searched, let available):
                return "role '\(searched)' not found in team '\(team)' (available: \(available.joined(separator: ", ")))"
            case .ambiguousTeam(let searched, let matches):
                return "team name '\(searched)' matches \(matches.count) teams (\(matches.joined(separator: ", "))) — pass {\"id\": ...} instead"
            case .ambiguousRole(let team, let searched, let matches):
                return "role substring '\(searched)' matches \(matches.count) roles in team '\(team)' (\(matches.joined(separator: ", "))) — pass {\"id\": ...} instead"
            case .generatedTeamNotRenderable(let teamName):
                return """
                team '\(teamName)' uses the Generated Team placeholder; its real team is built by an LLM call at run time, so the first wire payload cannot be rendered offline. \
                Run the task once and use `./train_first_prompt.sh --from-logs` to extract the real wire payload from the resulting `network_log.json`.
                """
            case .internalInvariantViolation(let detail):
                return "internal invariant violated: \(detail) — please file a bug"
            }
        }
    }

    /// Runs one render pass per the config, writes JSON to `config.outputPath`.
    /// Returns the number of bytes written.
    @discardableResult
    @MainActor
    static func run(
        config: FirstPromptRendererConfig,
        fileManager: FileManager = .default
    ) throws -> Int {
        // 1. Load workfolder
        let workfolderURL = URL(fileURLWithPath: config.projectPath)
        guard fileManager.fileExists(atPath: workfolderURL.path) else {
            throw RenderError.workfolderNotFound(config.projectPath)
        }
        let repository = NTMSRepository(fileManager: fileManager)
        let snapshot = try repository.openOrCreateWorkFolder(at: workfolderURL)

        // 2. Resolve team. The Autovisor is a hidden singleton the app materialises lazily
        //    (`NTMSOrchestrator.ensureAutovisorTeam`, on first enable), so a folder that never
        //    enabled it has no such team in `teams.json` and the Manager's first prompt could
        //    not be rendered offline — the 2026-06-15 audit copied another folder's persisted
        //    teams to get one. Materialise it IN MEMORY exactly as the app does (factory +
        //    template sync) and never on disk: the renderer reads the real folder and must not
        //    change it. Harmless for every other target — the team is chat-mode, so the
        //    `delegate_to_team` catalog filters it out as it does in production.
        var teams = snapshot.projection.teams
        if !teams.contains(where: { $0.templateID == AutovisorConstants.teamTemplateID }) {
            teams.append(TeamTemplateFactory.autovisor())
            _ = TeamManagementService.syncAutovisorTeamToTemplate(teams: &teams)
        }
        let team = try resolveTeam(in: teams, target: config.target.team)
        // 2a. Generated Team placeholder cannot be rendered offline — the real
        //     team is materialised by `runTeamGeneration` at start-of-run.
        //     Rendering the placeholder would silently fabricate a wire payload
        //     that never actually ships.
        if team.templateID == "generated" {
            throw RenderError.generatedTeamNotRenderable(team.name)
        }
        // 3. Resolve role within team
        let roleDefinition = try resolveRole(in: team, target: config.target.role)

        // 4. Build synthetic execution context — the smallest NTMSTask / Run /
        //    Step quartet that PromptBuilder.buildChatMessages can consume.
        let role = Role.fromDefinition(roleDefinition)
        let step = StepExecution.make(for: roleDefinition)
        let run = Run(id: 0, steps: [step], teamID: team.id)
        let task = NTMSTask(
            id: 0,
            title: "render-only",
            supervisorTask: config.supervisorTaskBrief,
            runs: [run],
            preferredTeamID: team.id
        )

        // 5. Resolve tool schemas via the pure static subset — same logic
        //    `LLMExecutionService.toolSchemas` runs in production. Whether a human is there
        //    to approve is read from the team ON DISK, exactly as the wire reads it — so a
        //    folder a headless run left in `.autonomous` renders WITHOUT `bash` under the
        //    default Manual mode, and `render_meta` says so (`human_present`), because a
        //    render that silently differed from the last one is the defect this field exists
        //    to name. A fresh folder is not Autovisor-supervised.
        let humanPresent = ApprovalPresence.humanPresent(
            supervisorMode: team.settings.supervisorMode, underAutovisor: false)
        let approval = ToolApprovalAvailability(
            bashMode: config.resolvedBashMode,
            computerUseMode: config.resolvedComputerUseMode,
            humanPresent: humanPresent)
        // 5a. `URL ==` is the exact comparison `startStepExecution` uses;
        //     anything fancier here (path standardisation, case folding) would
        //     silently diverge from production's runtime classification.
        let isDefaultStorage = workfolderURL == NTMSOrchestrator.defaultStorageURL
        // 5b. Discover agent instruction files the same way production does at
        //     run start (`NTMSOrchestrator.refreshAgentInstructions`). Skipped
        //     for default storage — mirrors the runtime gate on `hasRealWorkFolder`.
        let agentInstructions: AgentInstructionsSnapshot? = isDefaultStorage
            ? nil
            : AgentInstructionsScanner.scan(workFolderRoot: workfolderURL, fileManager: fileManager)

        // 5c. Resolve the role's attached agent skills the same way production
        //     does at run start (`NTMSOrchestrator.refreshAgentSkills`). NOT
        //     gated on default storage: global and plugin skills live under the
        //     home directory and resolve with no work folder open — the one place
        //     this deliberately differs from instruction files above.
        let attachedSkills = Self.resolveAttachedSkills(
            role: roleDefinition,
            projectRoot: isDefaultStorage ? nil : workfolderURL)


        // 6. The kind's messages and toolset. `.step` runs the production `PromptBuilder`
        //    and tool pipeline; `.consultation` / `.meeting` render the side call's system
        //    prompt and toolset through the wire-preview seam, whose runtime parity is
        //    pinned elsewhere — their user turns are runtime-dynamic and not rendered.
        let messages: [ChatMessage]
        let toolSchemas: [ToolSchema]
        switch config.resolvedKind {
        case .step:
            let rawToolSchemas = LLMExecutionService.resolveToolSchemas(
                for: role,
                team: team,
                allTeams: teams,
                selectedScheme: config.selectedScheme,
                isVisionConfigured: config.resolvedVisionConfigured,
                approval: approval,
                // Read from the on-disk folder settings (the renderer scans the real
                // folder) so a create_managed_task render for the Autovisor Manager
                // reflects whether generation is enabled for this folder.
                autovisorTeamPolicy: AutovisorTeamPolicy(settings: snapshot.projection.settings),
                macOSPolicy: config.resolvedMacOSPolicy
            )

            toolSchemas = LLMExecutionService.filterForGitAvailability(
                LLMExecutionService.filterForDefaultStorage(
                    rawToolSchemas,
                    isDefaultStorage: isDefaultStorage
                ),
                workFolderRoot: workfolderURL,
                fileManager: fileManager
            )

            // 6. Build chat messages via the production PromptBuilder. No artifacts
            //    exist on first call, so artifactReader returns nil for everything.
            let promptContext = PromptBuilder.Context(
                task: task,
                step: step,
                stepIndex: 0,
                run: run,
                workFolder: snapshot.projection,
                artifactReader: { _ in nil },
                activeTeam: team,
                roleDefinition: roleDefinition,
                globalContext: config.resolvedGlobalContext,
                agentInstructions: agentInstructions,
                attachedSkills: attachedSkills,
                toolCallingMode: config.resolvedToolCallingMode
            )
            messages = PromptBuilder.buildChatMessages(context: promptContext, tools: toolSchemas)
        case .consultation, .meeting:
            let kind = config.resolvedKind.wireKind
            let inputs = PromptBuilder.WirePreviewInputs(
                role: roleDefinition,
                team: team,
                allTeams: teams,
                workFolder: snapshot.projection,
                workFolderState: .from(orchestratorURL: workfolderURL),
                selectedScheme: config.selectedScheme,
                isVisionConfigured: config.resolvedVisionConfigured,
                approval: approval,
                macOSPolicy: config.resolvedMacOSPolicy,
                globalContext: config.resolvedGlobalContext,
                isCoordinator: team.meetingCoordinatorID == roleDefinition.id,
                agentInstructions: agentInstructions,
                attachedSkills: attachedSkills,
                toolCallingMode: config.resolvedToolCallingMode)
            let systemPrompt = try PromptBuilder.buildWirePromptPreview(kind: kind, inputs: inputs)
            toolSchemas = PromptBuilder.resolveWirePreviewTools(kind: kind, inputs: inputs)
            messages = [ChatMessage(role: .system, content: systemPrompt)]
        }

        // 7. Fuse into the request body the router would POST for this provider and mode —
        //    `LLMClientRouter.chatRequestBody`, the dispatch's own choice of builder and the
        //    wire encoder. Every call is stateless → the system prompt is NOT omitted, the tool
        //    section IS placed. LM Studio under `.native` with tools is the OpenAI-shaped
        //    `/v1/chat/completions` body with a top-level `tools` array, otherwise its native
        //    `/api/v1/chat` body; Ollama is `/api/chat`; Splash is `/v1/chat/completions` on
        //    both protocols (the catalog on `tools` only under `.native`).
        let provider = config.resolvedProvider
        let llmConfig = LLMConfig(
            provider: provider,
            baseURLString: provider.defaultBaseURL,
            modelName: config.resolvedModelName,
            temperature: config.temperature,
            toolCallingMode: config.resolvedToolCallingMode
        )
        let wireData = try LLMClientRouter.chatRequestBody(
            config: llmConfig, messages: messages, tools: toolSchemas)

        // 8. Encode wire payload, wrap in `{wire, render_meta}` envelope, write
        //    out. Envelope keeps `wire` structurally identical to a real
        //    `network_log.json` record's `.body`, so audits can diff
        //    `--render`'s `wire` directly against `--from-logs`'s `wire`.
        guard let wireDict = try JSONSerialization.jsonObject(with: wireData) as? [String: Any] else {
            throw RenderError.internalInvariantViolation(
                "wire encode did not produce a JSON object"
            )
        }
        let renderMeta = try makeRenderMeta(
            kind: config.resolvedKind,
            provider: provider,
            toolCallingMode: config.resolvedToolCallingMode,
            team: team,
            roleDefinition: roleDefinition,
            toolSchemas: toolSchemas,
            wireDict: wireDict,
            bashMode: config.resolvedBashMode,
            computerUseMode: config.resolvedComputerUseMode,
            humanPresent: humanPresent
        )
        let renderMetaData = try JSONCoderFactory.makeWireEncoder().encode(renderMeta)
        guard let renderMetaJSON = try JSONSerialization.jsonObject(with: renderMetaData) as? [String: Any] else {
            throw RenderError.internalInvariantViolation("render_meta encode did not produce a JSON object")
        }
        let envelope: [String: Any] = [
            "wire": wireDict,
            "render_meta": renderMetaJSON
        ]

        let outData = try JSONSerialization.data(
            withJSONObject: envelope,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        )
        let outURL = URL(fileURLWithPath: config.outputPath)
        try outData.write(to: outURL, options: .atomic)
        return outData.count
    }

    // MARK: - Resolution helpers

    private static func resolveTeam(in teams: [Team], target: TeamTarget) throws -> Team {
        switch target {
        case .id(let id):
            guard let team = teams.first(where: { $0.id == id }) else {
                throw RenderError.teamNotFound(searched: id, available: teams.map(\.name))
            }
            return team
        case .name(let name):
            let lower = name.lowercased()
            let matches = teams.filter { $0.name.lowercased() == lower }
            if matches.count == 1 { return matches[0] }
            if matches.isEmpty {
                throw RenderError.teamNotFound(searched: name, available: teams.map(\.name))
            }
            throw RenderError.ambiguousTeam(searched: name, matches: matches.map(\.name))
        }
    }

    private static func resolveRole(in team: Team, target: RoleTarget) throws -> TeamRoleDefinition {
        switch target {
        case .id(let id):
            if let role = team.findRole(byIdentifier: id) { return role }
            throw RenderError.roleNotFound(team: team.name, searched: id, available: team.roles.map(\.name))
        case .name(let name):
            // findRole handles formatted display names via the
            // systemRoleID / name / formatted-display-name fallback chain.
            if let role = team.findRole(byIdentifier: name) { return role }
            // Last-resort: case-insensitive substring on the role's display name.
            let lower = name.lowercased()
            let matches = team.roles.filter { $0.name.lowercased().contains(lower) }
            if matches.count == 1 { return matches[0] }
            if matches.isEmpty {
                throw RenderError.roleNotFound(team: team.name, searched: name, available: team.roles.map(\.name))
            }
            throw RenderError.ambiguousRole(team: team.name, searched: name, matches: matches.map(\.name))
        }
    }

    // MARK: - Render meta (typed audit envelope)

    /// Audit metadata emitted alongside the wire payload. Typed end-to-end so
    /// the renderer can't silently corrupt the audit on encode failure (would
    /// throw instead of fall back to `0` / empty dicts).
    struct RenderMeta: Codable {
        struct ToolAudit: Codable {
            let name: String
            let chars: Int
        }
        struct Sizes: Codable {
            let system_prompt_chars: Int
            let input_chars: Int
            let tools_count: Int
            let tools_total_chars: Int
        }
        /// Which call site was rendered — `step`, `consultation` or `meeting`.
        let kind: String
        /// Whose wire `wire` is — `lmStudio`, `ollama` or `splash` — and under which tool-calling
        /// protocol, so a render states the request shape it holds rather than leaving the
        /// reader to infer it from the keys.
        let provider: String
        let tool_calling_mode: String
        let team_id: String
        let team_name: String
        let role_id: String
        let role_display_name: String
        let rendered_at: String
        let tools: [ToolAudit]
        let tool_schemas: [ToolSchema]
        let sizes: Sizes
        /// The inputs behind the approval-gated tool families, so a diff between two renders
        /// of one role explains itself: the team's Supervisor mode as read off disk, the two
        /// execution modes the config resolved, and the presence answer they were read against.
        let supervisor_mode: String
        let bash_mode: String
        let computer_use_mode: String
        let human_present: Bool
    }

    private static func makeRenderMeta(
        kind: RenderKind,
        provider: LLMProvider,
        toolCallingMode: ToolCallingMode,
        team: Team,
        roleDefinition: TeamRoleDefinition,
        toolSchemas: [ToolSchema],
        wireDict: [String: Any],
        bashMode: BashExecutionMode,
        computerUseMode: ComputerUseMode,
        humanPresent: Bool
    ) throws -> RenderMeta {
        let encoder = JSONCoderFactory.makeWireEncoder()
        // Per-tool char sizes for the audit's token-economy dimension. Each
        // tool is a `ToolSchema` (Codable since LLMTypes.swift §ToolSchema) —
        // encode failures bubble up rather than masquerading as a `0` char
        // entry that would silently distort the audit.
        let toolsAudit: [RenderMeta.ToolAudit] = try toolSchemas.map { tool in
            let encoded = try encoder.encode(tool)
            return RenderMeta.ToolAudit(name: tool.name, chars: encoded.count)
        }
        // `system_prompt` on the native endpoint's request; the OpenAI shape carries it as
        // the first `messages` entry.
        let systemPrompt = (wireDict["system_prompt"] as? String)
            ?? ((wireDict["messages"] as? [[String: Any]])?
                .first(where: { $0["role"] as? String == "system" })?["content"] as? String)
            ?? ""
        let inputChars: Int
        if let s = wireDict["input"] as? String {
            inputChars = s.count
        } else if let parts = wireDict["input"] as? [[String: Any]] {
            // Multimodal — text parts contribute by char count; image parts
            // contribute by base64 payload length (which is also the byte
            // cost on the wire). This keeps `input_chars` consistent with
            // what actually ships, not just the text we can see.
            inputChars = parts.reduce(into: 0) { acc, part in
                if let text = part["content"] as? String { acc += text.count }
                if let dataURL = part["data_url"] as? String { acc += dataURL.count }
            }
        } else if let messages = wireDict["messages"] as? [[String: Any]] {
            // The OpenAI shape: every non-system message is the input.
            inputChars = messages.filter { $0["role"] as? String != "system" }.reduce(into: 0) { acc, m in
                if let text = m["content"] as? String { acc += text.count }
                if let parts = m["content"] as? [[String: Any]] {
                    for part in parts {
                        if let text = part["text"] as? String { acc += text.count }
                        if let image = part["image_url"] as? [String: Any], let url = image["url"] as? String {
                            acc += url.count
                        }
                    }
                }
            }
        } else {
            inputChars = 0
        }
        return RenderMeta(
            kind: kind.rawValue,
            provider: provider.rawValue,
            tool_calling_mode: toolCallingMode.rawValue,
            team_id: team.id,
            team_name: team.name,
            role_id: roleDefinition.id,
            role_display_name: roleDefinition.name,
            rendered_at: JSONCoderFactory.iso8601Formatter.string(from: Date()),
            tools: toolsAudit,
            tool_schemas: toolSchemas,
            sizes: RenderMeta.Sizes(
                system_prompt_chars: systemPrompt.count,
                input_chars: inputChars,
                tools_count: toolSchemas.count,
                tools_total_chars: toolsAudit.reduce(0) { $0 + $1.chars }
            ),
            supervisor_mode: team.settings.supervisorMode.rawValue,
            bash_mode: bashMode.rawValue,
            computer_use_mode: computerUseMode.rawValue,
            human_present: humanPresent
        )
    }

    /// Offline equivalent of `NTMSOrchestrator.refreshAgentSkills` + the
    /// per-role resolution `LLMExecutionService.buildChatMessages` performs:
    /// scan the catalogue, then read the bodies of exactly this role's ids, in
    /// this role's order. Unreadable / unknown ids are skipped, matching
    /// `RoleSkillsSnapshot.resolve` — the renderer must show what the wire will
    /// actually carry, not what was configured.
    private static func resolveAttachedSkills(
        role: TeamRoleDefinition?,
        projectRoot: URL?
    ) -> [ResolvedRoleSkill] {
        guard let role, !role.attachedSkillIDs.isEmpty else { return [] }
        let catalogue = AgentSkillsScanner.scan(projectRoot: projectRoot)
        let byID = Dictionary(catalogue.items.map { ($0.id, $0) },
                              uniquingKeysWith: { first, _ in first })
        var seen: Set<String> = []
        return role.attachedSkillIDs.compactMap { id in
            guard seen.insert(id).inserted,
                  let item = byID[id],
                  let body = AgentSkillsScanner.readFullContent(at: item.fileURL),
                  !body.isEmpty
            else { return nil }
            return ResolvedRoleSkill(id: id, name: item.name, body: body)
        }
    }
}
