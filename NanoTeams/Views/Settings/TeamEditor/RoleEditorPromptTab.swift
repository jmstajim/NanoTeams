import SwiftUI

// MARK: - Prompt Tab

struct RoleEditorPromptTab: View {
    @Binding var editorState: RoleEditorState
    let mode: EditorMode<TeamRoleDefinition>
    let team: Team

    @Environment(NTMSOrchestrator.self) private var store

    /// The role as the editor currently has it — what "Preview Full Prompt"
    /// renders, so it must reflect EVERY field that reaches the prompt.
    ///
    /// Built by mutating the edited role rather than by enumerating fields into
    /// the memberwise init. The enumerate-fields shape silently dropped whatever
    /// it forgot — it was missing both delegation fields (so the preview omitted
    /// the auto-injected 4-tool delegation pack) and `provider:` on the LLM
    /// override. Mutating a copy also means a field added later shows up in the
    /// preview with no edit here. Same lesson as `Team.duplicate`.
    private var currentRoleDefinition: TeamRoleDefinition {
        editorState.provisionalDefinition(mode: mode)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.small) {
            HStack(spacing: Spacing.xs) {
                MonoLabel(text: "Role Guidance")
                InfoTip(
                    "This text is injected into the team's system prompt template as **{roleGuidance}**. It defines what this role focuses on, its expertise, and how it should approach tasks.",
                    accessibilityLabel: "About role guidance"
                )
                Spacer(minLength: 0)

                Button {
                    editorState.showingPromptPreview = true
                } label: {
                    Label("Preview Full Prompt", systemImage: "eye")
                        .font(Typography.caption)
                }
                .buttonStyle(TerminalButtonStyle(variant: .secondary, size: .compact))
                .help("Preview the complete system prompt that the LLM receives, with this guidance inserted into the template")
            }
            .padding(.horizontal, Spacing.standard)
            .padding(.top, Spacing.small)
            .infoTipHoverScope()

            TextEditor(text: $editorState.rolePrompt)
                .font(Typography.termBase)
                .inputSurface(.editor) { PromptMarker() }
                .padding(.horizontal, Spacing.standard)
                .padding(.bottom, Spacing.small)

            HStack(spacing: Spacing.xs) {
                MonoLabel(text: "Meeting Guidance")
                InfoTip(
                    "In team meetings this replaces the Role Guidance above as **{roleGuidance}** of the meeting template. Leave it empty to reuse the Role Guidance. Meeting turns hold no artifact, Supervisor or teammate tools, so name none here.",
                    accessibilityLabel: "About meeting guidance"
                )
                Spacer(minLength: 0)
            }
            .padding(.horizontal, Spacing.standard)
            .infoTipHoverScope()

            TextEditor(text: $editorState.meetingGuidance)
                .font(Typography.termBase)
                .frame(minHeight: 60, maxHeight: 140)
                .inputSurface(.editor) { PromptMarker() }
                .padding(.horizontal, Spacing.standard)
                .padding(.bottom, Spacing.small)
        }
        .sheet(isPresented: $editorState.showingPromptPreview) {
            PromptPreviewSheet(
                roleDefinition: currentRoleDefinition,
                team: team,
                workFolder: store.snapshot?.projection
            )
        }
    }
}

#Preview("Role Prompt Editor") {
    @Previewable @State var previewStore = PreviewStore.make()
    @Previewable @State var editorState: RoleEditorState = {
        var s = RoleEditorState()
        s.roleName = "Software Engineer"
        s.rolePrompt = "You are an expert software engineer focused on writing clean, maintainable code.\n\nKey responsibilities:\n- Implement features according to the technical plan\n- Write unit tests for all new code\n- Follow project conventions and best practices"
        return s
    }()

    let role = TeamRoleDefinition(id: "swe", name: "Software Engineer", prompt: "", toolIDs: [], usePlanningPhase: false, dependencies: RoleDependencies())

    RoleEditorPromptTab(
        editorState: $editorState,
        mode: .edit(role),
        team: Team(name: "Preview Team")
    )
    .frame(width: 600, height: 250)
    .background(Colors.surfacePrimary)
    .environment(previewStore)
}
