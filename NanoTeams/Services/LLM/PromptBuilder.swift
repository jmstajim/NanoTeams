import Foundation

/// Builds chat messages and prompts for LLM interactions.
nonisolated struct PromptBuilder {

    /// Context required for building prompts.
    struct Context {
        let task: NTMSTask
        let step: StepExecution
        let stepIndex: Int
        let run: Run
        let workFolder: WorkFolderProjection?
        let artifactReader: (Artifact) -> String?
        let activeTeam: Team?
        let roleDefinition: TeamRoleDefinition?
        /// App-wide instruction appended to the resolved system prompt.
        /// Default `""` keeps existing test call sites compiling.
        let globalContext: String
        /// Auto-discovered agent instruction files (CLAUDE.md, AGENTS.md, …).
        /// The main file's content + the other paths ride the
        /// `{workFolderContext}` placeholder alongside `settings.context`.
        /// Default `nil` keeps existing test call sites compiling and renders
        /// byte-identically to the legacy work-folder-context output.
        let agentInstructions: AgentInstructionsSnapshot?
        /// Agent skills the ROLE carries permanently (`TeamRoleDefinition.attachedSkillIDs`
        /// resolved against the orchestrator's snapshot). Order is the user's, and it is
        /// the order of the rendered `### Skill:` sections. Default `[]` keeps existing
        /// call sites compiling and renders byte-identically to the pre-skills prompt.
        let attachedSkills: [ResolvedRoleSkill]
        /// How the step's tools reach the model — decides what the `{toolCalling}` chip
        /// renders. Default `.promptTaught` keeps every existing call site and its bytes.
        let toolCallingMode: ToolCallingMode
        /// Optional wall-clock date injected into the Autovisor's user turn (never segment 0).
        /// Default `nil` keeps existing prompt tests and wire previews byte-identical.
        let autovisorCurrentDate: Date?
        /// Local timezone paired with `autovisorCurrentDate`.
        let autovisorTimeZone: TimeZone

        init(
            task: NTMSTask,
            step: StepExecution,
            stepIndex: Int,
            run: Run,
            workFolder: WorkFolderProjection?,
            artifactReader: @escaping (Artifact) -> String?,
            activeTeam: Team?,
            roleDefinition: TeamRoleDefinition?,
            globalContext: String = "",
            agentInstructions: AgentInstructionsSnapshot? = nil,
            attachedSkills: [ResolvedRoleSkill] = [],
            toolCallingMode: ToolCallingMode = .promptTaught,
            autovisorCurrentDate: Date? = nil,
            autovisorTimeZone: TimeZone = .current
        ) {
            self.task = task
            self.step = step
            self.stepIndex = stepIndex
            self.run = run
            self.workFolder = workFolder
            self.artifactReader = artifactReader
            self.activeTeam = activeTeam
            self.roleDefinition = roleDefinition
            self.globalContext = globalContext
            self.agentInstructions = agentInstructions
            self.attachedSkills = attachedSkills
            self.toolCallingMode = toolCallingMode
            self.autovisorCurrentDate = autovisorCurrentDate
            self.autovisorTimeZone = autovisorTimeZone
        }
    }

    /// Step messages in conversation order, on a TOTAL order: timestamp first, then the
    /// persisted array index.
    ///
    /// The index tiebreak is not cosmetic. `sorted(by:)` is documented as NOT guaranteed stable,
    /// so a comparator on `createdAt` alone leaves the order of tied messages up to the sort
    /// implementation — and this builder is re-run on every rebuild path (`restartRole`,
    /// `correctRole` branch B). On a stateless transport, the same inputs rendering different
    /// bytes is a prompt-prefix miss whose cause the reader can never locate. Today's Swift sort
    /// happens to preserve order for tied elements, which is exactly what makes the dependency
    /// dangerous: it is an undocumented implementation detail that a toolchain update may drop
    /// silently.
    ///
    /// The tiebreak is the ARRAY INDEX rather than a UUID because `step.messages` is persisted
    /// and decoded in append order, so when the timestamps tie the array order is the only
    /// honest chronology. `MonotonicClock` makes in-process ties impossible, so ties arrive from
    /// legacy or imported data — the one case where that matters.
    static func chronologicallyOrdered(_ messages: [StepMessage]) -> [StepMessage] {
        messages.enumerated()
            .sorted { precedes($0, $1) }
            .map(\.element)
    }

    /// The strict weak ordering behind `chronologicallyOrdered`. Exposed so a test can assert it
    /// is TOTAL — that no two distinct entries are mutually incomparable, which is the property
    /// the stability of the sort would otherwise have to supply.
    static func precedes(
        _ lhs: (offset: Int, element: StepMessage),
        _ rhs: (offset: Int, element: StepMessage)
    ) -> Bool {
        lhs.element.createdAt == rhs.element.createdAt
            ? lhs.offset < rhs.offset
            : lhs.element.createdAt < rhs.element.createdAt
    }

    /// Builds the system prompt and initial chat messages for a step.
    /// - Parameters:
    ///   - context: The prompt building context.
    ///   - tools: The available tools for this step.
    /// - Returns: An array of chat messages to send to the LLM.
    static func buildChatMessages(
        context: Context,
        tools: [ToolSchema]
    ) -> [ChatMessage] {
        var messages: [ChatMessage] = [
            ChatMessage(role: .system, content: buildSystemPrompt(context: context, tools: tools))
        ]
        appendSupervisorTaskTurn(context: context, into: &messages)
        let requiredArtifacts = appendRequiredArtifactsTurn(context: context, into: &messages)
        appendPipelineContextTurn(context: context, excluding: requiredArtifacts, into: &messages)
        appendSupervisorQATurn(context: context, into: &messages)
        appendStepHistoryTurns(context.step, into: &messages)
        appendClosingTurn(step: context.step, into: &messages)
        return messages
    }

    private static func buildSystemPrompt(context: Context, tools: [ToolSchema]) -> String {
        let step = context.step
        let toolNames = tools.map(\.name).sorted()
        let toolNameSet = Set(toolNames)
        let conversationMechanics = buildConversationMechanicsGuidance(
            hasTagProducingTools: !toolNameSet.isDisjoint(with: MemoryTagStore.tagProducingTools))
        let (expectedArtifactsLine, artifactInstructionsBlock) = buildArtifactInstructions(
            step: step, teamArtifacts: context.activeTeam?.artifacts ?? [])
        let template = context.activeTeam?.systemPromptTemplate ?? SystemTemplates.genericTemplate
        let workFolderContext = buildWorkFolderContextMessage(
            workFolder: context.workFolder,
            agentInstructions: context.agentInstructions,
            toolNames: toolNameSet) ?? ""
        let placeholders = systemPlaceholders(
            context: context,
            tools: tools,
            toolNames: toolNames,
            toolNameSet: toolNameSet,
            conversationMechanics: conversationMechanics,
            expectedArtifactsLine: expectedArtifactsLine,
            artifactInstructionsBlock: artifactInstructionsBlock,
            workFolderContext: workFolderContext)
        return TemplateResolver.resolveSystemPrompt(
            template,
            placeholders: placeholders,
            globalContext: context.globalContext,
            roleSkills: placeholders["roleSkills"] ?? "")
    }

    private static func systemPlaceholders(
        context: Context,
        tools: [ToolSchema],
        toolNames: [String],
        toolNameSet: Set<String>,
        conversationMechanics: String,
        expectedArtifactsLine: String,
        artifactInstructionsBlock: String,
        workFolderContext: String
    ) -> [String: String] {
        let step = context.step
        let toolCallingBlock = Self.formatToolCallingBlock(tools: tools, mode: context.toolCallingMode)
        return [
            "roleName": context.roleDefinition?.name ?? step.role.displayName,
            "teamName": context.activeTeam?.name ?? "(unknown team)",
            "teamDescription": buildTeamDescriptionLine(team: context.activeTeam),
            "teamRoles": buildTeamRolesLine(team: context.activeTeam, run: context.run),
            "stepInfo": "",
            "positionContext": buildPositionContext(roleDefinition: context.roleDefinition, team: context.activeTeam),
            "roleGuidance": rolePrompt(for: step.role, roleDefinition: context.roleDefinition),
            "conversationMechanics": conversationMechanics,
            "contextAwareness": conversationMechanics,
            "workFolderContext": workFolderContext,
            "toolList": renderToolListPlaceholder(toolNames: toolNames),
            "expectedArtifacts": expectedArtifactsLine,
            "artifactInstructions": artifactInstructionsBlock,
            "stepEnding": SystemTemplates.stepEnding(
                producing: context.roleDefinition?.producesArtifacts ?? !step.expectedArtifacts.isEmpty,
                canAskSupervisor: toolNameSet.contains(ToolNames.askSupervisor)),
            "globalContext": formatGlobalContext(context.globalContext),
            "roleSkills": formatRoleSkills(context.attachedSkills),
            "toolCalling": toolCallingBlock,
            "toolCallingBlock": toolCallingBlock,
        ]
    }

    private static func appendSupervisorTaskTurn(context: Context, into messages: inout [ChatMessage]) {
        let isAutovisor = context.activeTeam?.templateID == AutovisorConstants.teamTemplateID
        let header = isAutovisor ? "Supervisor Goal" : "Supervisor Task"
        if let section = buildSupervisorTaskSection(task: context.task, header: header) {
            let content = isAutovisor
                ? context.autovisorCurrentDate.map {
                    AutovisorClockContext.prepending(to: section, now: $0, timeZone: context.autovisorTimeZone)
                } ?? section
                : section
            messages.append(ChatMessage(role: .user, content: content))
        } else if isAutovisor, let now = context.autovisorCurrentDate {
            messages.append(ChatMessage(
                role: .user,
                content: AutovisorClockContext.prepending(to: "", now: now, timeZone: context.autovisorTimeZone)))
        }
    }

    private static func appendRequiredArtifactsTurn(
        context: Context, into messages: inout [ChatMessage]
    ) -> [Artifact] {
        let requiredNames = getRequiredArtifactNames(role: context.step.role, team: context.activeTeam)
        let requiredArtifacts = findArtifactsMatchingNames(
            names: requiredNames, run: context.run, upToStepIndex: context.stepIndex)
        if !requiredArtifacts.isEmpty,
           let section = buildRequiredArtifactsSection(
               artifacts: requiredArtifacts, artifactReader: context.artifactReader)
        {
            messages.append(ChatMessage(role: .user, content: section))
        }
        return requiredArtifacts
    }

    private static func appendPipelineContextTurn(
        context: Context, excluding requiredArtifacts: [Artifact], into messages: inout [ChatMessage]
    ) {
        guard context.stepIndex > 0 else { return }
        let excludeNames = Set(requiredArtifacts.map(\.name))
        let pipelineContext = buildPipelineContext(
            run: context.run, upToStepIndex: context.stepIndex,
            artifactReader: context.artifactReader,
            excludeArtifactNames: excludeNames, requiredArtifactNames: excludeNames)
        if !pipelineContext.isEmpty {
            messages.append(ChatMessage(role: .user, content: pipelineContext))
        }
    }

    private static func appendSupervisorQATurn(context: Context, into messages: inout [ChatMessage]) {
        let step = context.step
        guard let question = step.supervisorQuestion, !question.isEmpty else { return }
        guard let answer = step.effectiveSupervisorAnswer, !answer.isEmpty else {
            messages.append(ChatMessage(role: .user, content: "Supervisor question (pending): \(question)"))
            return
        }
        if context.toolCallingMode == .native {
            messages.append(contentsOf: replayedNativeAskSupervisorMessages(question: question, answer: answer))
            return
        }
        messages.append(ChatMessage(role: .assistant, content: replayedAskSupervisorEnvelope(question: question)))
        let prefix = step.lastSupervisorAskResolution == .questionnaireRequest
            ? "" : MessageSourceContext.supervisorAnswerPrefix
        messages.append(ChatMessage(role: .user, content: "\(prefix)\(answer)"))
    }

    private static func appendStepHistoryTurns(_ step: StepExecution, into messages: inout [ChatMessage]) {
        for message in chronologicallyOrdered(step.messages) {
            let role: MessageRole = (message.role == .supervisor) ? .user : .assistant
            messages.append(ChatMessage(role: role, content: message.content))
        }
    }

    private static func appendClosingTurn(step: StepExecution, into messages: inout [ChatMessage]) {
        var closing = messages.count == 1 ? "Start the step." : ""
        if !step.expectedArtifacts.isEmpty, step.revisionComment == nil {
            let quoted = step.expectedArtifacts.map { "\"\($0)\"" }.joined(separator: ", ")
            closing += (closing.isEmpty ? "" : " ") + "Submit via create_artifact when ready: \(quoted)."
        }
        if !closing.isEmpty {
            messages.append(ChatMessage(role: .user, content: closing))
        }
    }

    // MARK: - Private Helpers

    /// Renders a replayed `ask_supervisor` call in the exact Harmony envelope
    /// shape the wire teaches (`<|call|>{"name":…,"arguments":…}<|end|>`), with
    /// the question JSON-encoded so quotes/newlines can't break the envelope.
    /// Internal (not private) for test pinning.
    static func replayedAskSupervisorEnvelope(question: String) -> String {
        let envelope: [String: Any] = [
            "name": ToolNames.askSupervisor,
            "arguments": ["question": question],
        ]
        let json = (try? JSONSerialization.data(withJSONObject: envelope, options: [.sortedKeys, .withoutEscapingSlashes]))
            .flatMap { String(data: $0, encoding: .utf8) }
            ?? #"{"arguments":{"question":""},"name":"ask_supervisor"}"#
        return "<|call|>\(json)<|end|>"
    }

    private static func rolePrompt(for role: Role, roleDefinition: TeamRoleDefinition?) -> String {
        if let roleDefinition {
            let trimmed = roleDefinition.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        // Fallback to default prompt for built-in roles
        return SystemTemplates.roles[role.baseID]?.prompt ?? ""
    }

    /// `{toolList}` is deprecated as of 2026-05 — the no-tools notice and the
    /// Harmony tool catalog were merged into a single `{toolCalling}` chip
    /// (see `PromptBuilder.buildChatMessages` placeholders dict; the legacy
    /// `{toolCallingBlock}` placeholder name resolves to the same value for
    /// backwards-compat with stored teams.json files). Returns "" so any
    /// legacy stored template with `## Tools\n{toolList}` gets stripped
    /// quietly via `TemplateResolver.stripOrphanHeaders`. Kept on the
    /// placeholder list so legacy chips don't render as a literal `{toolList}`
    /// token in the editor / wire payload.
    static func renderToolListPlaceholder(toolNames _: [String]) -> String {
        ""
    }

    /// Returns the bare trimmed `globalContext` value (no `## Global guidance`
    /// wrap). The `## Global guidance` header lives in the template — author
    /// renames / repositions it there. Empty input returns `""` so the
    /// surrounding template header gets stripped by
    /// `TemplateResolver.stripOrphanHeaders`.
    static func formatGlobalContext(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Returns the bare body of the `## Skills` section — one `### Skill: <name>`
    /// block per attached skill, in the ROLE'S ORDER. The `## Skills` header lives
    /// in the template, so a role with no skills resolves this to `""` and
    /// `TemplateResolver.stripOrphanHeaders` removes the section entirely — the
    /// prompt is then byte-identical to the pre-skills build.
    ///
    /// Bodies are injected in full (no cap, no truncation — chat parity), but
    /// re-levelled by `SkillConstants.nestedBody` so a third-party skill's own
    /// `#`/`##` headings nest under its `### Skill:` header instead of reading as
    /// prompt-level sections. Empty-bodied entries never reach here — resolution
    /// drops them (see `RoleSkillsSnapshot.resolve`) so an empty header can't ship.
    static func formatRoleSkills(_ skills: [ResolvedRoleSkill]) -> String {
        skills.compactMap { skill -> String? in
            let body = skill.body.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !body.isEmpty else { return nil }
            return SkillConstants.systemPromptHeader(name: skill.name)
                + "\n\n"
                + SkillConstants.nestedBody(body, under: SkillConstants.systemPromptHeaderLevel)
        }
        .joined(separator: "\n\n")
    }

    /// Single source of truth for the merged `{toolCalling}` chip value.
    /// Returns the Harmony format spec + per-tool entries when the role has
    /// tools; returns the "no tools available" notice otherwise. Same value
    /// powers the deprecated `{toolCallingBlock}` alias for stored templates.
    ///
    /// Function name retains `Block` suffix from the pre-rename era (was
    /// `formatToolCallingBlock` when `{toolCallingBlock}` was the primary
    /// chip name). The PRIMARY chip is now `{toolCalling}`; the function
    /// name stayed to minimise churn at the call sites.
    ///
    /// `mode` reaches the body: under `.native` the catalog rides the provider's `tools` field
    /// and the chip keeps only what the model's template does not say (`buildToolSchemaBody`).
    static func formatToolCallingBlock(
        tools: [ToolSchema], mode: ToolCallingMode = .promptTaught
    ) -> String {
        tools.isEmpty
            ? "None available — respond directly without tool calls."
            : NativeLMStudioClient.buildToolSchemaBody(tools: tools, mode: mode)
    }

    /// Returns the bare body of the conversation-mechanics section (no
    /// `## Conversation mechanics` wrap). The header lives in the template
    /// — author controls naming and position. NOT role guidance: the content
    /// is invariant across roles. The resource-tracking sentence is only
    /// emitted when the role actually has tools that produce tagged results
    /// (`MemoryTagStore.tagProducingTools`).
    static func buildConversationMechanicsGuidance(hasTagProducingTools: Bool) -> String {
        var parts = [
            "The Supervisor Task and upstream artifacts are already in the conversation — act on them directly, don't re-search or re-summarize.",
        ]
        if hasTagProducingTools {
            // This sentence only teaches the tag legend and steers reuse: every
            // supported result gets a fresh tag, and referencing the tag beats
            // re-quoting the content.
            // Scope note: only the listed result kinds carry tags — `list_files`
            // / `search` / `git_log` / `delete_file` results are untagged, so
            // don't claim "every" tool result is tagged. The enumeration must
            // cover every live `TagType`; it drifted once (a dead `<§P1§>` was
            // advertised while the live `<§S1§>` was not).
            parts.append(
                "Tool results may carry a tag: <§R1§> read, <§E1§> edit, <§W1§> write, <§B1§> build, <§G1§> git, <§S1§> shell. Reference a tag in your reasoning instead of re-quoting that result."
            )
        }
        return parts.joined(separator: "\n")
    }

    /// Native-mode replay of an answered `ask_supervisor` exchange: structured `tool_calls`
    /// assistant turn plus matching `.tool` result (`R1.5.3`/`R3.3.1`), never Harmony text.
    private static func replayedNativeAskSupervisorMessages(
        question: String, answer: String
    ) -> [ChatMessage] {
        let options: JSONSerialization.WritingOptions = [.sortedKeys, .withoutEscapingSlashes]
        let argsJSON = (try? JSONSerialization.data(withJSONObject: ["question": question], options: options))
            .flatMap { String(data: $0, encoding: .utf8) }
            ?? #"{"question":""}"#
        let resultDict: [String: Any] = ["ok": true, "tool": ToolNames.askSupervisor, "response": answer]
        let resultJSON = (try? JSONSerialization.data(withJSONObject: resultDict, options: options))
            .flatMap { String(data: $0, encoding: .utf8) }
            ?? #"{"ok":true,"response":"(response available)","tool":"ask_supervisor"}"#
        let callID = "replayed_ask_supervisor"
        return [
            ChatMessage(
                role: .assistant,
                content: "",
                toolCalls: [ChatToolCall(id: callID, name: ToolNames.askSupervisor, argumentsJSON: argsJSON)]),
            ChatMessage(role: .tool, content: resultJSON, toolCallID: callID),
        ]
    }

}
