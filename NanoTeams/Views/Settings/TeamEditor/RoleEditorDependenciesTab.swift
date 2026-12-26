import SwiftUI

// MARK: - Dependencies Tab

struct RoleEditorDependenciesTab: View {
    @Binding var editorState: RoleEditorState
    let isEditingSupervisor: Bool
    @Binding var team: Team
    /// The role sheet's own session: an artifact created here is saved into the team and folder
    /// the role sheet was opened on, or nowhere.
    let session: TeamEditCommitQueue.Session

    @State private var showingNewArtifact = false
    @State private var newArtifactTargetIsProduced = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Spacing.medium) {
                HStack(spacing: Spacing.xs) {
                    MonoLabel(text: "Artifact Dependencies")
                    InfoTip(
                        "Required artifacts must be produced by upstream roles before this role can start. Produced artifacts become available to downstream roles.",
                        accessibilityLabel: "About artifact dependencies"
                    )
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, Spacing.standard)
                .padding(.top, Spacing.medium)
                .infoTipHoverScope()

                if isEditingSupervisor {
                    supervisorDependenciesView
                        .padding(.horizontal, Spacing.standard)
                } else {
                    ArtifactDependencyEditor(
                        requiredArtifacts: $editorState.requiredArtifacts,
                        producedArtifacts: $editorState.producedArtifacts,
                        availableArtifacts: team.artifactNames,
                        excludeFromProduced: [SystemTemplates.supervisorTaskArtifactName],
                        onCreateNewForRequired: { showNewArtifactSheet(forProduced: false) },
                        onCreateNewForProduced: { showNewArtifactSheet(forProduced: true) }
                    )
                    .padding(.horizontal, Spacing.standard)
                }

                roleTypeBanner
                    .padding(.horizontal, Spacing.standard)
                    .padding(.bottom, Spacing.medium)
            }
        }
        .sheet(isPresented: $showingNewArtifact) {
            // `onSave` comes only once the artifact's write landed (`ArtifactEditorSheet.save`):
            // a refused one stays in that sheet, and the role's draft never names it.
            ArtifactEditorSheet(team: $team, session: session, mode: .create) { artifact in
                autoAssignNewArtifact(artifact)
            }
        }
    }

    // MARK: - New Artifact

    private func showNewArtifactSheet(forProduced: Bool) {
        newArtifactTargetIsProduced = forProduced
        showingNewArtifact = true
    }

    /// Assign the artifact the sheet just created to whichever list the user
    /// opened it from.
    ///
    /// Takes the artifact from the callback rather than diffing
    /// `team.artifactNames` against a pre-sheet snapshot, which could never
    /// work while the sheet's `team` Binding write was an async
    /// `Task { await store.mutateWorkFolder … }` fired in the same turn as
    /// `onSave`: `team` here was still the pre-write snapshot and the diff was
    /// always empty — the auto-assign silently never fired. The callback says
    /// which artifact was stored without anyone diffing anything.
    private func autoAssignNewArtifact(_ artifact: TeamArtifact) {
        let name = artifact.name
        if newArtifactTargetIsProduced {
            guard !editorState.producedArtifacts.contains(name) else { return }
            editorState.producedArtifacts.append(name)
        } else {
            guard !editorState.requiredArtifacts.contains(name) else { return }
            editorState.requiredArtifacts.append(name)
        }
    }

    // MARK: - Supervisor Layout

    private var supervisorDependenciesView: some View {
        VStack(alignment: .leading, spacing: Spacing.standard) {
            VStack(alignment: .leading, spacing: Spacing.small) {
                HStack(spacing: Spacing.xs) {
                    Text("↓").font(Typography.termSm).foregroundStyle(Colors.info)
                    MonoLabel(text: "Required Artifacts")
                }

                ArtifactSelectorView(
                    selected: $editorState.requiredArtifacts,
                    availableArtifacts: team.artifactNames,
                    placeholder: "This role doesn't require any artifacts",
                    onCreateNew: { showNewArtifactSheet(forProduced: false) }
                )
            }

            VStack(alignment: .leading, spacing: Spacing.small) {
                HStack {
                    Text("↑").font(Typography.termSm).foregroundStyle(Colors.artifact)
                    MonoLabel(text: "Produced Artifacts")
                    Text("(locked)")
                        .font(Typography.caption)
                        .foregroundStyle(Colors.textSecondary)
                }

                Text(SystemTemplates.supervisorTaskArtifactName)
                    .font(Typography.caption)
                    .padding(.horizontal, Spacing.small)
                    .padding(.vertical, Spacing.xs)
                    .background(Colors.surfaceCard)
                    .overlay(
                        Rectangle()
                            .strokeBorder(Colors.borderSubtle, lineWidth: Spacing.hairline)
                    )
                    .padding(Spacing.medium)
            }
        }
    }

    // MARK: - Role Type Banner

    @ViewBuilder
    private var roleTypeBanner: some View {
        if !isEditingSupervisor {
            if !editorState.producedArtifacts.isEmpty {
                roleTypeRow(
                    glyph: TerminalGlyph.bullet,
                    color: Colors.artifact,
                    text: "Producing role \u{2014} completes when all deliverables are submitted via create_artifact."
                )
            } else if !editorState.requiredArtifacts.isEmpty {
                roleTypeRow(
                    glyph: TerminalGlyph.bullet,
                    color: Colors.teal,
                    text: "Chat role \u{2014} responds continuously; no deliverables."
                )
            } else {
                roleTypeRow(
                    glyph: TerminalGlyph.skipped,
                    color: Colors.textSecondary,
                    text: "Observer role \u{2014} participates only via consultations and meetings."
                )
            }
        }
    }

    private func roleTypeRow(glyph: String, color: Color, text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.xs) {
            StatusGlyph(glyph: glyph, color: color)
            Text(text)
                .font(Typography.caption)
                .foregroundStyle(color)
        }
    }
}

#Preview("Producing Role") {
    @Previewable @State var store = PreviewStore.make()
    @Previewable @State var state = RoleEditorState(
        roleName: "Software Engineer",
        requiredArtifacts: ["Implementation Plan", "Design Spec"],
        producedArtifacts: ["Engineering Notes"]
    )
    @Previewable @State var team = Team.default
    let lifecycle = store.currentFolderLifecycle
    RoleEditorDependenciesTab(
        editorState: $state,
        isEditingSupervisor: false,
        team: $team,
        session: TeamEditCommitQueue.Session(team: team, lifecycle: lifecycle)
    )
    .frame(width: 500, height: 400)
    .background(Colors.surfacePrimary)
}

#Preview("Supervisor") {
    @Previewable @State var store = PreviewStore.make()
    @Previewable @State var state = RoleEditorState(
        roleName: "Supervisor",
        requiredArtifacts: ["Release Notes"],
        producedArtifacts: ["Supervisor Task"]
    )
    @Previewable @State var team = Team.default
    let lifecycle = store.currentFolderLifecycle
    RoleEditorDependenciesTab(
        editorState: $state,
        isEditingSupervisor: true,
        team: $team,
        session: TeamEditCommitQueue.Session(team: team, lifecycle: lifecycle)
    )
    .frame(width: 500, height: 400)
    .background(Colors.surfacePrimary)
}
