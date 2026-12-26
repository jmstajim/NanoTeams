import Foundation

/// Pipeline context building: prior steps summary and project description.
nonisolated extension PromptBuilder {

    /// Builds context from previous pipeline steps.
    /// - Parameters:
    ///   - run: The current run containing steps.
    ///   - upToStepIndex: The index of the current step (exclusive).
    ///   - artifactReader: A closure to read artifact content.
    ///   - excludeArtifactNames: Artifact names to exclude (already shown as required artifacts).
    ///   - requiredArtifactNames: Names of artifacts the CURRENT role requires. When non-nil,
    ///     in-progress steps that don't produce any required artifact are omitted from the
    ///     handoff — they contribute only noise (a name + `Status: running` with no content
    ///     makes models reason in circles about whether they need to fetch the missing artifact).
    ///     Parallel branches (e.g. FAANG PM running in parallel with UXR) are the common case.
    ///     Done steps are always shown (their artifacts are useful even if not strictly required).
    ///     Supervisor is always shown (auto-injects the Supervisor Task content).
    ///     Pass `nil` (default) to preserve legacy no-filter behavior (e.g. for supervisor
    ///     auto-answer, where the supervisor needs broader awareness than any single role).
    static func buildPipelineContext(
        run: Run,
        upToStepIndex: Int,
        artifactReader: (Artifact) -> String?,
        excludeArtifactNames: Set<String> = [],
        requiredArtifactNames: Set<String>? = nil
    ) -> String {
        guard upToStepIndex > 0 else { return "" }

        // `##`/`###` markdown headers — the same sectioning system every sibling
        // user message uses (`## Supervisor Task`, `## Required Artifacts`).
        // This block was the one flat-colon-label holdout [Sclar2024].
        //
        // The header is PREPENDED at the end, never seeded here: the loop below can
        // filter every step out (the Run 14 in-flight filter, reachable exactly when the
        // engine runs ready roles in parallel — CLAUDE.md #45), and a seeded header then
        // survived `trimmingCharacters` as the literal string "## Prior Steps". The
        // caller's `!isEmpty` gate let that through as a user turn consisting of one
        // header and nothing else. `stripOrphanHeaders` cannot help — it only ever runs
        // over the SYSTEM prompt.
        var lines: [String] = []

        // Statuses that mean "still in flight" — only these are noise candidates when
        // the step isn't a dependency. Failure / blocked states (`.failed`,
        // `.needsSupervisorInput`, `.needsApproval`, `.paused`) MUST always reach the
        // downstream role: a downstream that depends on a failed upstream needs to
        // know it's stuck, and even a non-dependency failure can reframe the run for
        // later roles.
        let inFlightStatuses: Set<StepStatus> = [.pending, .running]

        for index in 0..<upToStepIndex {
            let step = run.steps[index]
            if shouldSkipInFlightStep(
                step, requiredArtifactNames: requiredArtifactNames, inFlightStatuses: inFlightStatuses)
            {
                continue
            }
            lines.append(contentsOf: pipelineStepLines(
                step, stepNumber: index + 1,
                artifactReader: artifactReader, excludeArtifactNames: excludeArtifactNames))
        }

        // Every step filtered out ⇒ no section at all, not an empty one.
        let body = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { return "" }
        return "## Prior Steps\n\n" + body
    }

    private static func shouldSkipInFlightStep(
        _ step: StepExecution,
        requiredArtifactNames: Set<String>?,
        inFlightStatuses: Set<StepStatus>
    ) -> Bool {
        guard let required = requiredArtifactNames,
              step.role != .supervisor,
              inFlightStatuses.contains(step.status)
        else { return false }
        return !step.artifacts.contains(where: { required.contains($0.name) })
    }

    private static func pipelineStepLines(
        _ step: StepExecution,
        stepNumber: Int,
        artifactReader: (Artifact) -> String?,
        excludeArtifactNames: Set<String>
    ) -> [String] {
        var lines: [String] = [""]
        let title = (step.title != step.role.displayName && !step.title.isEmpty)
            ? ": \(step.title)" : ""
        lines.append("### Step \(stepNumber) — \(step.role.displayName)\(title) — \(statusPhrase(step.status))")
        appendSupervisorExchangeLines(from: step, into: &lines)

        let artifactsToShow = step.artifacts.filter { !excludeArtifactNames.contains($0.name) }
        if !artifactsToShow.isEmpty {
            lines.append("### Artifacts")
            for artifact in artifactsToShow {
                lines.append(contentsOf: pipelineArtifactLines(
                    artifact, autoInject: step.role == .supervisor, artifactReader: artifactReader))
            }
        }
        if !step.amendments.isEmpty {
            lines.append("Amendments: \(step.amendments.count)")
            for amendment in step.amendments {
                lines.append("  - \(amendment.reason) [requested by \(amendment.requestedByRoleID), \(amendment.meetingDecision)]")
            }
        }
        return lines
    }

    private static func appendSupervisorExchangeLines(
        from step: StepExecution, into lines: inout [String]
    ) {
        let answer = step.lastSupervisorAskResolution == .questionnaireRequest
            ? nil : step.effectiveSupervisorAnswer
        if let question = step.supervisorQuestion, !question.isEmpty {
            lines.append("Supervisor Q: \(question)")
        }
        if let answer, !answer.isEmpty {
            lines.append("Supervisor A: \(answer)")
        }
    }

    private static func pipelineArtifactLines(
        _ artifact: Artifact,
        autoInject: Bool,
        artifactReader: (Artifact) -> String?
    ) -> [String] {
        guard autoInject else {
            let readableSuffix = artifact.llmReadablePath.map { " (path: \($0))" } ?? ""
            return ["- \(artifact.name)\(readableSuffix)"]
        }
        guard let content = artifactReader(artifact),
              !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return ["- \(artifact.name):", "(content missing or unreadable)"] }
        let fence = artifactFence(for: content)
        return ["- \(artifact.name):", fence, content, fence]
    }

    /// Plain-words status for the model — `step.status.rawValue` leaked internal
    /// camelCase enum values (`needsSupervisorInput`) into the prompt.
    private static func statusPhrase(_ status: StepStatus) -> String {
        switch status {
        case .pending: return "not started"
        case .running: return "in progress"
        case .paused: return "paused"
        case .needsSupervisorInput: return "waiting for the Supervisor"
        case .needsApproval: return "waiting for approval"
        case .failed: return "failed"
        case .done: return "done"
        }
    }

    /// Returns the bare work-folder context body for injection via the
    /// `{workFolderContext}` template placeholder. The `## Work folder` header
    /// lives in the template so the author can rename or reposition it — and so
    /// it collapses via `TemplateResolver.stripOrphanHeaders` when the body is
    /// empty.
    ///
    /// Body = bold folder name, then sections joined with a blank line, each
    /// omitted when its source is empty:
    /// 1. `settings.context`, whole: sanitized (`MCPTextSanitizer.sanitizeDisplayedData`) and trimmed.
    ///    Capped at 2000 characters until 2026-11-13 — a January literal nobody had justified,
    ///    while the instruction files below went in uncapped — and nothing told a writer, so
    ///    Generate's 6000–9000 characters on a real repository reached a role as their first 2000;
    /// 2. one `### Agent instructions (<path>)` section per content-injected
    ///    file (auto-discovered main first, then user-attached text files),
    ///    **uncapped** — content is pre-trimmed at scan time;
    /// 3. `### Other agent instruction files` + a bullet list of the remaining
    ///    instruction-file paths (read on demand via `read_file`).
    ///
    /// Returns `nil` only when ALL sources are empty. When no instruction files
    /// exist (`agentInstructions == nil`/`.empty`), the output is byte-identical
    /// to the legacy `**{name}**\n\n{context}` form so existing folders see zero
    /// prompt diff.
    /// Heading level of the `## Work folder` section this message fills — every
    /// template that carries `{workFolderContext}` puts it at h2. Injected bodies nest
    /// below it, which is what keeps a `##` inside third-party text from reading as a
    /// section of the prompt itself.
    static let workFolderHeadingLevel = 2

    /// `toolNames` has NO default on purpose. The capability line below is written from
    /// it, and an omitted argument would read as "this role can run nothing" — the exact
    /// falsehood the line exists to prevent, emitted silently at the one seam where every
    /// role's work-folder context is built.
    static func buildWorkFolderContextMessage(
        workFolder: WorkFolderProjection?,
        agentInstructions: AgentInstructionsSnapshot? = nil,
        toolNames: Set<String>
    ) -> String? {
        guard let wf = workFolder else { return nil }

        var sections: [String] = []

        // Whoever stored it, no character that makes a renderer lie reaches a role: the person
        // reads this text in Settings and the role reads it here, and the two must be one text —
        // directional marks included, which reorder the words a person sees
        // (`sanitizeDisplayedData`). Text without such characters comes through byte-identical,
        // trimmed.
        let context = MCPTextSanitizer.sanitizeDisplayedData(wf.settings.context)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // Re-levelled before it lands. This value is written by a HUMAN in Settings, by
        // Generate, and by a MODEL through `set_work_folder_context` — the built-in Autovisor,
        // and an external agent the person has allowed to
        // (`HostedMCPAgentRecord.mayReplaceWorkFolderContext`). It persists for the folder, and
        // it lands in `## Work folder` — the section immediately before `## Guidance`, which for the
        // default Coding Assistant team carries "A `## Attached Files` section lists paths.
        // Open each before doing anything else … do NOT skip one as unrelated". An
        // unre-levelled `## Attached Files` here therefore FABRICATED a section that the
        // next section instructs the role to obey. Same class as the agent-instructions
        // hole recorded in the playbook's CAV.6.2, with the difference that a tool call
        // can write this one.
        if !context.isEmpty {
            sections.append(SkillConstants.nestedBody(context, under: workFolderHeadingLevel))
        }

        if let snapshot = agentInstructions {
            appendAgentInstructionSections(snapshot: snapshot, toolNames: toolNames, to: &sections)
        }

        if sections.isEmpty {
            return nil
        }
        return "### \(wf.name)\n\n\(sections.joined(separator: "\n\n"))"
    }

    private static func appendAgentInstructionSections(
        snapshot: AgentInstructionsSnapshot, toolNames: Set<String>, to sections: inout [String]
    ) {
        var injectedAnyInstructions = false
        for file in snapshot.injectedFiles {
            guard let content = file.injectedContent,
                  content.contains(where: { !$0.isWhitespace }) else { continue }
            sections.append(
                "### Agent instructions (\(file.relativePath))\n\n"
                    + SkillConstants.nestedBody(content, under: workFolderHeadingLevel + 1))
            injectedAnyInstructions = true
        }
        let listed = snapshot.listedPaths
        if !listed.isEmpty {
            let bullets = listed.map { "- \($0)" }.joined(separator: "\n")
            let lead = toolNames.contains(ToolNames.readFile) ? "Read with read_file when relevant:\n" : ""
            sections.append("### Other agent instruction files\n\n\(lead)\(bullets)")
        }
        if injectedAnyInstructions {
            sections.append(runnableCommandsSection(toolNames: toolNames))
        }
    }

    /// One line reconciling third-party instructions with the role's actual tools.
    ///
    /// An agent-instructions file is written for whoever reads it, and the ones in real
    /// work folders give orders: NanoTeams' own `CLAUDE.md` says "run the project's build
    /// command yourself". Until 2026-09-11 this message took no role, so that order went
    /// verbatim to every role in the team — including the ones holding no runner. A
    /// directive a role cannot carry out is, in the playbook's words, an unfulfillable
    /// directive rather than disobedience (E7.7.6), and MeditationApp task 48 run 1 is what
    /// a model does with one: the planner was refused `run_xcodebuild`, and 0.4 seconds
    /// later wrote `=== BUILD SUCCESS ===` into the brief that five roles downstream took
    /// as fact.
    ///
    /// The capable branch names tools; the incapable branch names NONE — R5.2.4 allows an
    /// engine-authored turn to name only tools that are in the role's own schema, and
    /// "ask someone who can build" to a role with no channel is prose nobody reads.
    private static func runnableCommandsSection(toolNames: Set<String>) -> String {
        var can: [String] = []
        if toolNames.contains(ToolNames.runXcodebuild) || toolNames.contains(ToolNames.runXcodetests) {
            let pair = [ToolNames.runXcodebuild, ToolNames.runXcodetests]
                .filter(toolNames.contains)
                .map { "`\($0)`" }
                .joined(separator: " / ")
            can.append("build and test commands, with \(pair)")
        }
        if toolNames.contains(ToolNames.bash) {
            can.append("shell commands, with `\(ToolNames.bash)`")
        }

        let line: String
        if can.isEmpty {
            line = "The instructions above may ask for commands to be run. None of them is "
                + "yours to run — you hold no tool that runs one. State what such a command "
                + "would have settled as unverified, and never state its result."
        } else {
            line = "Of the commands the instructions above may ask for, you can run "
                + can.joined(separator: "; and ")
                + ". Anything else is not yours to run: state what it would have settled as "
                + "unverified, and never state its result."
        }
        return "### Which of these commands are yours to run\n\n\(line)"
    }
}
