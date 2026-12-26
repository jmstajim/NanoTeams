import Foundation

// Envelope builders + delegation-field cleanup + generated-team tool
// stripping shared across the delegate_to_team entry, awaiter, and
// pause-and-decide handlers.
extension LLMExecutionService {

    /// Envelope shape for the `paused_by_supervisor` outcome. Mirrors the
    /// success-envelope contract used elsewhere (`ok: true`) but with a
    /// distinct `status` value so the LLM disambiguates from terminal
    /// success and reaches for `cancel_delegation` / `resume_delegation` /
    /// `forward_to_team` instead of treating the call as complete.
    func buildPausedEnvelope(
        childTID: Int,
        targetTeamName: String,
        supervisorMessage: String
    ) -> String {
        struct PausedData: Codable {
            var status: String
            var child_task_id: Int
            var team: String
            var supervisor_message: String?
            var next_actions: String
        }
        let data = PausedData(
            status: "paused_by_supervisor",
            child_task_id: childTID,
            team: targetTeamName,
            supervisor_message: supervisorMessage.isEmpty ? nil : supervisorMessage,
            next_actions: "Choose one: `cancel_delegation` (abort), `resume_delegation` (continue waiting), or `forward_to_team` (inject guidance and continue)."
        )
        return makeSuccessEnvelope(data: data)
    }

    /// runtime-prompt
    /// Envelope shape for the `child_paused` outcome when a delegated child task pauses
    /// on its own (run timeout or iteration limit reached) without a parent-initiated
    /// pause cascade. Keeps `activeDelegationChildID` set so the parent role can choose
    /// `cancel_delegation` / `resume_delegation` / `forward_to_team`.
    static func renderChildPausedEnvelope(
        childTID: Int,
        targetTeamName: String,
        reason: TaskCompletionAwaiter.ChildPauseReason
    ) -> String {
        struct ChildPausedData: Codable {
            var status: String
            var child_task_id: Int
            var team: String
            var pause_reason: String
            var next_actions: String
        }
        let pauseReason: String
        switch reason {
        case .runTimedOut(let seconds):
            pauseReason = seconds > 0
                ? "Run timeout reached (\(seconds)s)"
                : "Run timeout reached"
        case .iterationLimitReached(let limit):
            pauseReason = "Iteration limit (\(limit)) reached"
        }
        let data = ChildPausedData(
            status: "child_paused",
            child_task_id: childTID,
            team: targetTeamName,
            pause_reason: pauseReason,
            next_actions: "Choose one: `cancel_delegation` (abort), `resume_delegation` (resume the child and continue waiting), or `forward_to_team` (inject guidance, resume, and continue waiting)."
        )
        return makeSuccessEnvelope(data: data)
    }

    /// Removes `delegate_to_team` from every role's toolset and zeroes the
    /// per-role delegation whitelist + generated-team allowance. Applied to
    /// teams synthesized inside `delegate_to_team` so they cannot themselves
    /// delegate further — depth-2+ chains are structurally prevented at
    /// generation time, regardless of what the team-generator LLM emitted
    /// in `tools`. The literal `"list_teams"` is also stripped — that tool
    /// was removed (the catalog now lives inline in `delegate_to_team`'s
    /// description), but smaller models still occasionally emit the legacy
    /// name.
    /// Internal (not private) so unit tests can verify the contract directly
    /// without driving a full `delegate_to_team` invocation.
    func stripDelegationTools(from team: Team) -> Team {
        var stripped = team
        let blocked: Set<String> = [ToolNames.delegateToTeam, "list_teams"]
        for index in stripped.roles.indices {
            stripped.roles[index].toolIDs.removeAll { blocked.contains($0) }
            stripped.roles[index].allowedDelegationTeamIDs = []
            stripped.roles[index].allowDelegationToGeneratedTeams = false
        }
        return stripped
    }

    /// Clears `activeDelegationChildID` on the parent step when the delegation
    /// reaches any terminal outcome. Called from every exit path of the awaiter
    /// loop so the next `delegate_to_team` call starts clean and `pauseRun` no
    /// longer treats the step as mid-delegation. The append-only
    /// `delegationChildIDs` history is deliberately preserved.
    func clearDelegationFields(
        parentTID: Int,
        stepID: String,
        delegate: any LLMStateDelegate
    ) async {
        await delegate.mutateTask(taskID: parentTID) { task in
            guard let runIndex = task.runs.indices.last,
                  let stepIndex = task.runs[runIndex].steps.firstIndex(where: { $0.id == stepID })
            else { return }
            // Single mutator clears both `activeChildID` and `session` while
            // preserving the chronological `history` for audit / graph
            // history layers.
            task.runs[runIndex].steps[stepIndex].clearActiveDelegation()
        }
    }

    // MARK: - Envelope Builders

    /// Reads the child task's most recent run, collects produced artifact contents
    /// for the team's required outputs, and returns a success envelope JSON string.
    func buildSuccessEnvelope(
        childTID: Int,
        targetTeam: Team,
        isGeneratedFlow: Bool,
        generationWarnings: [String],
        delegate: any LLMStateDelegate
    ) async -> String {
        struct ArtifactPayload: Codable {
            let content: String
            let role_id: String
            /// `true` when the record exists but its body could not be read; `nil` (omitted)
            /// otherwise. This envelope is the only channel by which the child's work reaches
            /// the parent, and `missing_artifacts` means "never submitted" — so an unreadable
            /// body used to arrive as a produced-and-empty artifact, silence the model reads
            /// as success (R1.8.7). `path` is the file the parent can read itself.
            let unreadable: Bool?
            let path: String?
        }
        struct DelegationSuccessData: Codable {
            let child_task_id: Int
            let team: String
            let generated: Bool
            let artifacts: [String: ArtifactPayload]
            let missing_artifacts: [String]
            let generation_warnings: [String]?
        }

        var artifacts: [String: ArtifactPayload] = [:]
        var missing: [String] = []
        let requiredNames = targetTeam.supervisorRequiredArtifacts
        if let childTask = delegate.loadedTask(childTID),
           let lastRun = childTask.runs.last
        {
            let produced = lastRun.producedArtifactsByName()
            let workFolderRoot = delegate.workFolderURL
            let setRequired = Set(requiredNames)
            // For chat-mode teams (no required artifacts) we still surface every produced one.
            let namesToReturn: [String] = requiredNames.isEmpty
                ? Array(produced.keys).sorted()
                : requiredNames
            for name in namesToReturn {
                guard let record = produced[name] else {
                    if setRequired.contains(name) { missing.append(name) }
                    continue
                }
                if let root = workFolderRoot,
                   let body = ArtifactService.readContent(artifact: record.artifact, workFolderRoot: root)
                {
                    artifacts[name] = ArtifactPayload(
                        content: body, role_id: record.roleID, unreadable: nil, path: nil)
                } else {
                    artifacts[name] = ArtifactPayload(
                        content: "", role_id: record.roleID, unreadable: true,
                        path: record.artifact.llmReadablePath)
                }
            }
        }
        let data = DelegationSuccessData(
            child_task_id: childTID,
            team: targetTeam.name,
            generated: isGeneratedFlow,
            artifacts: artifacts,
            missing_artifacts: missing,
            generation_warnings: generationWarnings.isEmpty ? nil : generationWarnings
        )
        return makeSuccessEnvelope(data: data)
    }
}
