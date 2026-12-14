import SwiftUI

// MARK: - Tools Tab

struct RoleEditorToolsTab: View {
    @Binding var editorState: RoleEditorState
    /// Tools the runtime adds on top of the user's selection, resolved once by
    /// `RoleEditorSheet` against the live draft. Replaces the booleans this tab used
    /// to derive itself (`isNonProducingNonObserver` / `isMeetingCoordinator` /
    /// `canDelegate` / `injectsAskSupervisor`) — each was a local restatement of a
    /// rule that lives in `LLMExecutionService+ToolResolution`, free to drift from it.
    let autoInjectedTools: [String]
    /// What the run could do with `bash` and the computer-use family, resolved by
    /// `RoleEditorSheet` for the team being edited (`ToolApprovalAvailability.forTeam`) —
    /// this tab holds no team, and the hint must say what the wire will do.
    let approval: ToolApprovalAvailability
    /// Mandatory tools shown as locked/Required (Autovisor manager). Default empty.
    var lockedTools: [String] = []
    /// When non-nil, only these tools are offered as toggles (Autovisor manager).
    var restrictToTools: Set<String>? = nil
    /// The MCP catalogue, read once by `RoleEditorSheet`. Empty for the Autovisor manager,
    /// whose toolset is template-owned — and which gets no MCP by design.
    var mcpGrants: MCPGrantCatalogue = .empty
    /// True when editing the managed singleton's (Autovisor's) Manager role.
    /// Enables the read-only `MACOS INTEGRATIONS` section and Autovisor-specific hints.
    var isManagedSingletonRole: Bool = false
    /// App-level native macOS integrations policy, read once by `RoleEditorSheet`.
    var macOSPolicy: MacOSIntegrationPolicy = .default
    @Environment(StoreConfiguration.self) private var config

    /// Hint text describing the delegation configuration. Surfaces target count
    /// + generated-permission so the user can see at a glance what the LLM will
    /// be allowed to do.
    private var delegationHint: String {
        let teamCount = editorState.selectedDelegationTeamIDs.count
        let teamPart: String? = {
            switch teamCount {
            case 0: return nil
            case 1: return "1 team"
            default: return "\(teamCount) teams"
            }
        }()
        let genPart: String? = editorState.allowDelegationToGeneratedTeams ? "generated" : nil
        return [teamPart, genPart].compactMap { $0 }.joined(separator: " + ")
    }

    var body: some View {
        ToolSelectionView(
            selectedTools: $editorState.selectedTools,
            producedArtifacts: editorState.producedArtifacts,
            isVisionConfigured: config.isVisionAvailable(for: editorState.draftLLMOverride),
            approval: approval,
            autoInjectedTools: autoInjectedTools,
            delegationHint: delegationHint,
            lockedTools: lockedTools,
            restrictToTools: restrictToTools,
            mcpGrants: mcpGrants,
            isManagedSingletonRole: isManagedSingletonRole,
            macOSPolicy: macOSPolicy
        )
        .onAppear {
            // Safety: ensure the mandatory tools are always selected (persisted to
            // toolIDs) even if a stale team somehow lacked one — they're locked in the UI.
            editorState.selectedTools.formUnion(lockedTools)
        }
    }
}

#Preview("Role Tools Tab") {
    @Previewable @State var editorState: RoleEditorState = {
        var s = RoleEditorState()
        s.selectedTools = ["read_file", "write_file", "edit_file", "git_status", "git_diff"]
        s.producedArtifacts = ["Engineering Notes"]
        return s
    }()

    RoleEditorToolsTab(
        editorState: $editorState, autoInjectedTools: [ToolNames.createArtifact], approval: .available)
        .environment(StoreConfiguration())
        .frame(width: 500, height: 500)
        .background(Colors.surfacePrimary)
}
