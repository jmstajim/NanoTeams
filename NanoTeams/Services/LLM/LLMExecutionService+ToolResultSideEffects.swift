import Foundation

/// Extension for tool result side effects: scratchpad updates, artifact persistence,
/// tool event recording, and error guidance generation.
extension LLMExecutionService {

    // MARK: - Scratchpad Result Processing

    /// - Parameter wireIsMidPlanning: the phase verdict `applyPlanningPhase` derived this
    ///   iteration (`Authorization.wireIsMidPlanning`); no default, because a default would
    ///   assert a fact about the caller's wire.
    /// - Returns: Optional wire note to fold into `update_scratchpad`'s own `.tool` message at
    ///   append time (Playbook R3.8.3 / P1.1 — avoids a standalone `.user` turn that breaks
    ///   prefix-cache continuity, with zero index mutation on `conversationMessages`).
    func processScratchpadResult(
        result: ToolExecutionResult,
        stepID: String,
        taskID: Int,
        wireIsMidPlanning: Bool
    ) async -> String? {
        guard result.toolName == ToolNames.updateScratchpad, !result.isError else { return nil }
        // `result.argumentsJSON` is what the handler received — renamed already — so the
        // declared key is the whole story, with `requiredString`'s recovery of a prose call.
        guard let dict = JSONUtilities.parseJSONDictionary(result.argumentsJSON),
              let content = try? requiredString(dict, "content") else { return nil }

        await updateScratchpad(stepID: stepID, taskID: taskID, content: content)

        // Resolved ONCE, and BEFORE the content branch. It used to sit behind
        // `!content.isEmpty &&`, so a blank manager write short-circuited past it
        // and could not be classified at all — which is the one case that has to
        // be told apart, because it is the case where the app declines to do what
        // the call asked for.
        let isAutovisor = isAutovisorStep(stepID: stepID, taskID: taskID)
        let hasContent = !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        // Autovisor memory write-through: the manager's scratchpad IS its
        // standing memory. Persist it to folder settings so it survives across
        // fresh runs (recurrence creates a new run each fire) and is editable in
        // Settings. Other roles' scratchpads stay step-scoped as before. A failed
        // write is surfaced to the manager (memory is its only cross-run state — a
        // silent failure means it silently forgets and re-derives next pass).
        var memoryOutcome: ScratchpadNotePolicy.MemoryOutcome?
        var wireNotes: [String] = []
        if isAutovisor {
            let outcome = await persistAutovisorScratchpad(
                content: content, hasContent: hasContent, stepID: stepID, taskID: taskID)
            if let earlyNote = outcome.earlyNote { return earlyNote }
            memoryOutcome = outcome.memoryOutcome
            wireNotes.append(contentsOf: outcome.wireNotes)
        }
        let writer = Self.scratchpadWriter(
            memoryOutcome: memoryOutcome, wireIsMidPlanning: wireIsMidPlanning)
        if let surfaceWireNote = await emitScratchpadSurfaces(for: writer, stepID: stepID, taskID: taskID) {
            wireNotes.append(surfaceWireNote)
        }
        return wireNotes.isEmpty ? nil : wireNotes.joined(separator: "\n\n")
    }

    private struct AutovisorScratchpadOutcome {
        let earlyNote: String?
        let memoryOutcome: ScratchpadNotePolicy.MemoryOutcome?
        let wireNotes: [String]
    }

    private func persistAutovisorScratchpad(
        content: String, hasContent: Bool, stepID: String, taskID: Int
    ) async -> AutovisorScratchpadOutcome {
        guard hasContent else {
            let note = await emitScratchpadSurfaces(
                for: .autovisorMemory(.clearedWithoutPersisting),
                stepID: stepID, taskID: taskID)
            return AutovisorScratchpadOutcome(earlyNote: note, memoryOutcome: nil, wireNotes: [])
        }
        let persisted = await delegate?.persistAutovisorMemory(content) ?? false
        if persisted {
            return AutovisorScratchpadOutcome(earlyNote: nil, memoryOutcome: .persisted, wireNotes: [])
        }
        let warning = "Memory write to disk failed — it may not survive the next run. Retry update_scratchpad."
        await appendLLMMessage(stepID: stepID, taskID: taskID, role: .user, content: warning,
                               sourceContext: .runtimeWarning)
        return AutovisorScratchpadOutcome(earlyNote: nil, memoryOutcome: .writeFailed, wireNotes: [warning])
    }

    private nonisolated static func scratchpadWriter(
        memoryOutcome: ScratchpadNotePolicy.MemoryOutcome?, wireIsMidPlanning: Bool
    ) -> ScratchpadNotePolicy.Writer {
        if let memoryOutcome { return .autovisorMemory(memoryOutcome) }
        return wireIsMidPlanning ? .planningPhase : .ordinaryRole
    }

    /// Legacy compatibility overload for direct unit-test callers that pass a wire array;
    /// production `processRegularToolResult` calls the `String?`-returning overload above and
    /// folds the note directly into `update_scratchpad`'s `.tool` message at append time.
    func processScratchpadResult(
        result: ToolExecutionResult,
        stepID: String,
        taskID: Int,
        wireIsMidPlanning: Bool,
        conversationMessages: inout [ChatMessage]
    ) async {
        if let note = await processScratchpadResult(
            result: result, stepID: stepID, taskID: taskID, wireIsMidPlanning: wireIsMidPlanning
        ) {
            conversationMessages.append(ChatMessage(role: .user, content: note))
        }
    }

    /// Emits the persisted feed surface `ScratchpadNotePolicy` prescribes and returns the
    /// optional wire message for the caller to attach to the tool turn. Neither is unconditional:
    /// a plain "it worked" reaches the model nowhere (the tool envelope already says so) and the
    /// feed nowhere (the tool card already renders `→ ok`).
    private func emitScratchpadSurfaces(
        for writer: ScratchpadNotePolicy.Writer,
        stepID: String,
        taskID: Int
    ) async -> String? {
        // `.toolAcknowledgement` so the note survives the feed's
        // `.user`-with-no-context filter — an unattributed turn is invisible
        // outside Debug mode.
        if let note = ScratchpadNotePolicy.note(for: writer) {
            await appendLLMMessage(stepID: stepID, taskID: taskID, role: .user, content: note,
                                   sourceContext: .toolAcknowledgement)
        }
        return ScratchpadNotePolicy.wireMessage(for: writer)
    }

    // MARK: - Create Artifact Result Processing

    func processCreateArtifactResult(result: ToolExecutionResult, stepID: String, taskID: Int) async {
        guard result.toolName == ToolNames.createArtifact, !result.isError,
              case .artifact(let name, let content, let format) = result.signal,
              let delegate, isExecutionLive(stepID: stepID, taskID: taskID),
              let workFolderRoot = delegate.workFolderURL,
              let task = delegate.loadedTask(taskID),
              let runIndex = task.runs.indices.last
        else { return }

        // Normalize artifact name: if the LLM embellished the name (e.g., "Design Spec – Calculator"
        // instead of "Design Spec"), match it to the expected artifact name.
        // Must resolve BEFORE persisting so the file slug matches the in-memory artifact name.
        let resolvedName: String
        if let step = task.runs[runIndex].steps.first(where: { $0.id == stepID }) {
            resolvedName = Self.resolveArtifactName(name, expectedArtifacts: step.expectedArtifacts)
        } else {
            resolvedName = name
        }

        // Persist artifact file to disk (uses resolvedName for consistent slug)
        // Markdown is always written — it's the primary format for downstream roles and UI.
        guard let relativePath = try? repository.persistStepArtifactFile(
            at: workFolderRoot,
            taskID: task.id,
            runID: task.runs[runIndex].id,
            roleID: stepID,
            artifactName: resolvedName,
            content: content
        ) else { return }

        // Best-effort binary export (PDF/RTF/DOCX) alongside the markdown file.
        // The markdown remains the primary artifact (relativePath points to .md);
        // the binary file is a side-car for user download.
        if let formatString = format,
           let exportFormat = DocumentTextExtractor.ExportFormat(rawValue: formatString.lowercased()),
           let exportData = DocumentTextExtractor.export(text: content, to: exportFormat) {
            _ = try? repository.persistStepArtifactBinary(
                at: workFolderRoot,
                taskID: task.id,
                runID: task.runs[runIndex].id,
                roleID: stepID,
                artifactName: resolvedName,
                data: exportData,
                fileExtension: exportFormat.rawValue
            )
        }

        let now = MonotonicClock.shared.now()
        let artifact = Artifact(
            name: resolvedName,
            icon: Artifact.defaultIconForName(resolvedName),
            mimeType: "text/markdown",
            createdAt: now,
            updatedAt: now,
            relativePath: relativePath
        )

        // Add to step.artifacts (replace if already exists with same name)
        await delegate.mutateTask(taskID: taskID) { task in
            guard let ri = task.runs.indices.last,
                  let si = task.runs[ri].steps.firstIndex(where: { $0.id == stepID })
            else { return }
            if let existing = task.runs[ri].steps[si].artifacts.firstIndex(where: { $0.name == resolvedName }) {
                task.runs[ri].steps[si].artifacts[existing] = artifact
            } else {
                task.runs[ri].steps[si].artifacts.append(artifact)
            }
            // Clear revision flag — LLM has produced an artifact via create_artifact,
            // so checkArtifactCompleteness can resume normal operation.
            if task.runs[ri].steps[si].revisionComment != nil {
                task.runs[ri].steps[si].revisionComment = nil
                task.runs[ri].steps[si].revisionCommentAuthor = nil
                task.runs[ri].steps[si].revisionCommentIsFromAutomatedSupervisor = nil
            }
        }
    }

    // MARK: - Artifact Name Resolution

    /// Matches an LLM-provided artifact name to the closest expected artifact.
    /// LLMs often embellish names — adding camelCase ("CalculatorDesignSpec.md"),
    /// punctuation ("Design Spec — Calculator"), reordering ("Calculator: Design Spec"),
    /// or appending file extensions (".md", ".markdown", ".txt").
    /// Strategy: strip extensions, then try four passes on the slugified form (longest
    /// candidate first to avoid short-name shadowing), falling back to a compact form
    /// (alphanumeric-only, no separators) so "DesignSpec" matches "design_spec".
    static func resolveArtifactName(_ name: String, expectedArtifacts: [String]) -> String {
        // Exact match — fast path
        if expectedArtifacts.contains(name) { return name }

        let strippedName = Self.stripArtifactExtension(name)
        let slugifiedName = Artifact.slugify(strippedName)
        let compactInput = strippedName.lowercased().filter { $0.isLetter || $0.isNumber }

        // Pre-compute candidates sorted by length descending (longest first = most specific match)
        struct Candidate {
            let original: String
            let slug: String
            let compact: String
        }
        let candidates: [Candidate] = expectedArtifacts
            .map { Candidate(
                original: $0,
                slug: Artifact.slugify($0),
                compact: $0.lowercased().filter { $0.isLetter || $0.isNumber }
            )}
            .sorted { $0.slug.count > $1.slug.count }

        // Pass 1: prefix match on slug ("Design Spec – Calculator" → "design_spec_calculator" starts with "design_spec")
        for c in candidates where slugifiedName.hasPrefix(c.slug) { return c.original }
        // Pass 2: contains match on slug ("Calculator: Design Spec" → contains "design_spec")
        for c in candidates where slugifiedName.contains(c.slug) { return c.original }
        // Pass 3: compact contains ("CalculatorDesignSpec.md" → "calculatordesignspec" contains "designspec")
        for c in candidates where !c.compact.isEmpty && compactInput.contains(c.compact) { return c.original }

        return name
    }

    /// Strips a single common artifact file extension (case-insensitive).
    static func stripArtifactExtension(_ name: String) -> String {
        let knownExtensions = [".markdown", ".docx", ".html", ".json", ".pdf", ".rtf", ".txt", ".md"]
        let lowered = name.lowercased()
        for ext in knownExtensions where lowered.hasSuffix(ext) {
            return String(name.dropLast(ext.count))
        }
        return name
    }

}
