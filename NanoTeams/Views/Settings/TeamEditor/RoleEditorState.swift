import Foundation

// MARK: - Role Section

/// Tab sections available in the role editor.
nonisolated enum RoleSection: String, CaseIterable, Identifiable {
    case general
    case prompt
    case tools
    case dependencies
    case skills
    case llm
    case delegation

    var id: String { rawValue }

    private static let labelMap: [Self: String] = [
        .general: "General", .prompt: "Prompt", .tools: "Tools",
        .dependencies: "Dependencies", .skills: "Skills",
        .llm: "LLM", .delegation: "Delegation",
    ]
    var label: String { Self.labelMap[self] ?? rawValue.capitalized }
}

// MARK: - Role Editor State

/// Consolidated state for `RoleEditorSheet`. Using a single `@State` struct lets SwiftUI
/// track changes through one projected `Binding<RoleEditorState>` with key-path subscripts
/// (`$editorState.roleName`, etc.) instead of 17 separate `@State` properties.
///
/// `Equatable` so `hasUnsavedChanges(mode:)` compares every field without listing them: a
/// field added here is compared the day it is added.
nonisolated struct RoleEditorState: Equatable {
    var roleName: String = ""
    var roleIcon: String = "person"
    var rolePrompt: String = ""
    /// The MEETING body draft. Empty means "not authored" — the meeting turn then reads
    /// `rolePrompt` (`TeamRoleDefinition.resolvedMeetingGuidance`).
    var meetingGuidance: String = ""
    var selectedTools: Set<String> = []
    /// Off for a NEW role. The phase is a multi-turn read-and-plan stretch now,
    /// not the single `update_scratchpad` call it used to be, so it is opt-in
    /// everywhere except the Software Engineer template.
    var usePlanningPhase: Bool = false
    var requiredArtifacts: [String] = []
    var producedArtifacts: [String] = []
    var llmBaseURL: String = ""
    var llmModelName: String = ""
    /// `nil` = inherit the global provider. Set when the override URL points
    /// at a different provider's server (mirrors `LLMOverride.provider`).
    var llmProviderOverride: LLMProvider? = nil
    /// The role's stored override when a newer build wrote it with a provider this build does
    /// not know (`LLMOverride.unreadable`). The three drafts above load empty for it, so without
    /// this a save of ANY tab — a prompt edit — would write the role back with no override and
    /// lose it. Kept while the drafts stay empty; a draft the person fills replaces it.
    var keptUnreadableLLMOverride: LLMOverride? = nil
    // No availableModels / fetch-error fields, on purpose (wave 32): the LLM tab renders
    // models, spinner AND fetch errors straight from the shared `ModelCatalog`
    // (`EndpointStatus.resolve(fetchError:isFetching:)`) — parallel copies here were
    // never written past their defaults and never read.
    var roleIconColor: String = "#FFFFFF"
    var roleIconBackground: String = "#007AFF"
    var activeSection: RoleSection = .general
    var showingPromptPreview: Bool = false
    /// Whitelist of project teams this role may delegate to.
    var selectedDelegationTeamIDs: Set<NTMSID> = []
    /// When `true`, the role can pass `team_id == "generated"` to spin up new teams.
    var allowDelegationToGeneratedTeams: Bool = false
    /// Agent skills attached to this role, as scanner ids.
    ///
    /// An ORDERED array, deliberately not a `Set` like the delegation whitelist
    /// beside it: this order is the order of the `### Skill:` sections in the
    /// system prompt, i.e. segment-0 bytes. `Array(Set<String>)` yields a
    /// different order per process (Swift seeds string hashing per launch), so a
    /// no-op re-save would reshuffle the prompt and cost a full re-prefill.
    var attachedSkillIDs: [String] = []

    /// Pure value constructor for the `.edit` mode of `RoleEditorSheet`.
    /// Used by the sheet's `init` to seed `@State` synchronously, so the
    /// very first body evaluation already reflects the role's persisted
    /// fields. Replaces the previous `.onAppear { load(from: role) }`
    /// pattern, which left a window between first render and onAppear
    /// during which the view rendered with the default-empty state and
    /// any user input landing in that window raced against the load.
    static func loaded(from role: TeamRoleDefinition) -> RoleEditorState {
        var state = RoleEditorState()
        state.load(from: role)
        return state
    }

    mutating func load(from role: TeamRoleDefinition) {
        roleName = role.name
        roleIcon = role.icon
        roleIconColor = role.iconColor
        roleIconBackground = role.iconBackground
        rolePrompt = role.prompt
        meetingGuidance = role.meetingGuidance ?? ""
        selectedTools = Set(role.toolIDs)
        usePlanningPhase = role.usePlanningPhase
        requiredArtifacts = role.dependencies.requiredArtifacts
        producedArtifacts = role.dependencies.producesArtifacts

        // Override fields seed from the persisted struct directly. With no
        // master toggle, the runtime treats empty fields as "use global"
        // and a fully-empty struct round-trips back to `nil` at save time.
        if let override = role.llmOverride {
            llmBaseURL = override.baseURLString ?? ""
            llmModelName = override.modelName ?? ""
            llmProviderOverride = override.provider
            keptUnreadableLLMOverride = override.unreadable == nil ? nil : override
        }

        // Delegation: whitelist + generated flag round-trip directly from the
        // role definition. Auto-injection of the 4-tool delegation pack derives
        // from these two fields alone (see `LLMExecutionService+ToolResolution`).
        selectedDelegationTeamIDs = Set(role.allowedDelegationTeamIDs)
        allowDelegationToGeneratedTeams = role.allowDelegationToGeneratedTeams
        // Verbatim — order is meaningful (see `attachedSkillIDs`).
        attachedSkillIDs = role.attachedSkillIDs
    }

    /// The override the drafts describe — what both save paths and the preview write
    /// (`RoleEditorMutations`, `provisionalDefinition`). Empty drafts mean no override, unless
    /// the role holds one this build cannot read, which is then written back unchanged.
    var draftLLMOverride: LLMOverride? {
        let candidate = LLMOverride(
            baseURLString: llmBaseURL.isEmpty ? nil : llmBaseURL,
            modelName: llmModelName.isEmpty ? nil : llmModelName,
            provider: llmProviderOverride
        )
        guard candidate.isEmpty else { return candidate }
        return keptUnreadableLLMOverride
    }

    /// The ONE normalisation of the meeting-guidance draft, shared by the preview
    /// (`provisionalDefinition`) and both save paths (`RoleEditorMutations`) so they
    /// cannot disagree: a blank draft persists as `nil` (not authored — the meeting turn
    /// falls back to the step prompt), anything else verbatim — never the trimmed copy,
    /// for the same reason `attachedSkillIDs` is stored verbatim: the bytes the author
    /// wrote are the bytes the model reads.
    static func normalizedMeetingGuidance(_ draft: String) -> String? {
        draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : draft
    }

    /// Whether closing the editor now would throw away something the person changed: this
    /// draft against the editor as it opened — the role as stored for `.edit`, the empty form
    /// for `.create`. What Cancel and Escape ask before closing (`EditorSheetClosePolicy`).
    ///
    /// Compared as drafts rather than by building two roles (`provisionalDefinition`) and
    /// diffing them: the sheet asks on every body pass and a role carries its whole prompt, and
    /// the draft already holds the role's set-valued fields as sets, so a stored list in another
    /// order is not a change. Normalized where Save normalizes — a blank meeting guidance is
    /// none — and blind to the two fields that only move the view, so an edit that would save
    /// nothing never asks. `RoleEditorUnsavedChangesTests` fails when a field is added without
    /// a side.
    func hasUnsavedChanges(mode: EditorMode<TeamRoleDefinition>) -> Bool {
        let opened: RoleEditorState
        switch mode {
        case .edit(let role): opened = .loaded(from: role)
        case .create: opened = RoleEditorState()
        }
        return Self.asSaved(self) != Self.asSaved(opened)
    }

    /// `state` as Save would store it: the view-only fields set aside, the meeting guidance
    /// normalized.
    private static func asSaved(_ state: RoleEditorState) -> RoleEditorState {
        var saved = state
        saved.activeSection = .general
        saved.showingPromptPreview = false
        saved.meetingGuidance = normalizedMeetingGuidance(state.meetingGuidance) ?? ""
        return saved
    }

    /// The role as it would be saved RIGHT NOW, from the in-flight draft.
    ///
    /// Lets tabs run the real resolvers (tool schemas, prompt preview) against the
    /// unsaved edit instead of re-deriving each rule from `RoleEditorState` fields —
    /// the duplication that let the editor's "Auto-injected" list drift from what
    /// the runtime actually injects. Lives on the state because the state owns the
    /// draft (Information Expert); every consumer must build it the same way, since
    /// a dropped field here is a silently wrong preview.
    func provisionalDefinition(mode: EditorMode<TeamRoleDefinition>) -> TeamRoleDefinition {
        var role: TeamRoleDefinition
        if case .edit(let existing) = mode {
            role = existing
        } else {
            role = TeamRoleDefinition(
                id: UUID().uuidString,
                name: "",
                prompt: "",
                toolIDs: [],
                usePlanningPhase: false,
                dependencies: RoleDependencies(),
                isSystemRole: false,
                systemRoleID: nil)
        }

        role.name = roleName
        role.icon = roleIcon
        role.iconColor = roleIconColor
        role.iconBackground = roleIconBackground
        role.prompt = rolePrompt
        role.meetingGuidance = Self.normalizedMeetingGuidance(meetingGuidance)
        role.toolIDs = Array(selectedTools)
        role.usePlanningPhase = usePlanningPhase
        role.dependencies = RoleDependencies(
            requiredArtifacts: requiredArtifacts,
            producesArtifacts: producedArtifacts
        )
        role.llmOverride = draftLLMOverride
        role.allowedDelegationTeamIDs = Array(selectedDelegationTeamIDs)
        role.allowDelegationToGeneratedTeams = allowDelegationToGeneratedTeams
        role.attachedSkillIDs = attachedSkillIDs
        return role
    }
}

// MARK: - Auto-selecting a server-chosen model

extension RoleEditorState {
    /// Updates the draft override's `llmModelName` to `served.suggestedName` when the role
    /// already carries an override pointing at `(provider, baseURL)` and its model is not answered
    /// by `served`. Leaves roles without an override (and roles keeping an unreadable override
    /// from a newer build) untouched so inheritance and kept settings stay intact.
    mutating func adoptServedModel(
        _ served: ServedModel,
        baseURL: String,
        provider: LLMProvider,
        globalProvider: LLMProvider,
        globalBaseURL: String,
        globalModel: String
    ) {
        let normalized = baseURL.normalizedBaseURL
        let url = llmBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard provider.modelChosenByServer, !normalized.isEmpty, draftLLMOverride?.unreadable == nil else { return }
        guard shouldAdoptServedModel(
            served,
            trimmedURL: url,
            normalizedBaseURL: normalized,
            provider: provider,
            globalProvider: globalProvider,
            globalBaseURL: globalBaseURL,
            globalModel: globalModel
        ) else { return }
        llmModelName = served.suggestedName
    }

    private func shouldAdoptServedModel(
        _ served: ServedModel,
        trimmedURL: String,
        normalizedBaseURL: String,
        provider: LLMProvider,
        globalProvider: LLMProvider,
        globalBaseURL: String,
        globalModel: String
    ) -> Bool {
        let hasOverride = !trimmedURL.isEmpty || !llmModelName.isEmpty || llmProviderOverride != nil
        guard hasOverride else { return false }
        let effectiveProvider = llmProviderOverride ?? globalProvider
        let effectiveURL = (trimmedURL.isEmpty ? globalBaseURL : trimmedURL).normalizedBaseURL
        guard effectiveProvider == provider, effectiveURL == normalizedBaseURL else { return false }
        if !llmModelName.isEmpty {
            return !served.answers(to: llmModelName)
        }
        let globalMatches = globalProvider == provider && globalBaseURL.normalizedBaseURL == normalizedBaseURL
        return !globalMatches || !served.answers(to: globalModel)
    }
}
