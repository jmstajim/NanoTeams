import SwiftUI
import UniformTypeIdentifiers

// MARK: - Artifact List View

/// List of artifacts in a team with search, add/edit/delete, and double-click to edit.
struct ArtifactListView: View {
    @Binding var team: Team
    /// What an artifact sheet opened from here saves into — handed to it by the click that opens it.
    let session: TeamEditCommitQueue.Session
    let onSave: () -> Void

    @State var selectedArtifactID: String? = nil
    /// The artifact sheet a click asked for, with the session that click captured
    /// (`TeamEditSheetRequest`).
    @State private var artifactSheet: TeamEditSheetRequest<TeamArtifact>? = nil
    @State var showingDeleteConfirmation: TeamArtifact? = nil
    @State var importError: ImportExportError? = nil
    @State private var searchText: String = ""

    private var filteredArtifacts: [TeamArtifact] {
        if searchText.isEmpty {
            return team.artifacts
        }
        let query = searchText.lowercased()
        return team.artifacts.filter { artifact in
            artifact.name.lowercased().contains(query) ||
                artifact.description.lowercased().contains(query)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            // Toolbar: search + add
            HStack(spacing: Spacing.small) {
                SearchFieldView(placeholder: "Filter artifacts...", text: $searchText)

                TeamEditorListAddControls(
                    addHelp: "Add artifact",
                    newItemTitle: "New Artifact",
                    importItemTitle: "Import Artifact...",
                    onCreate: { openArtifactEditor(.create) },
                    onImport: handleImportArtifact
                )
            }
            .padding(.horizontal, Spacing.medium)
            .padding(.vertical, Spacing.small)

            // Content
            if team.artifacts.isEmpty {
                emptyState
            } else if filteredArtifacts.isEmpty {
                NTMSSearchEmptyState(searchText: searchText)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                artifactList
            }
        }
        .sheet(item: $artifactSheet) { request in
            ArtifactEditorSheet(
                team: $team,
                session: request.session,
                mode: request.mode,
                onSave: { _ in handleSaveArtifact() }
            )
        }
        .alert("Delete Artifact", isPresented: Binding(
            get: { showingDeleteConfirmation != nil },
            set: { if !$0 { showingDeleteConfirmation = nil } }
        )) {
            Button("Cancel", role: .cancel) {
                showingDeleteConfirmation = nil
            }
            Button("Delete", role: .destructive) {
                if let artifact = showingDeleteConfirmation {
                    handleDeleteArtifact(artifact)
                }
            }
        } message: {
            if let artifact = showingDeleteConfirmation {
                Text("Are you sure you want to delete '\(artifact.name)'? Roles depending on this artifact will need to be updated.")
            }
        }
        .alert("Import Error", isPresented: Binding(
            get: { importError != nil },
            set: { if !$0 { importError = nil } }
        )) {
            Button("OK", role: .cancel) {
                importError = nil
            }
        } message: {
            if let error = importError {
                Text(error.localizedDescription)
            }
        }
    }

    /// Opens the artifact sheet as the click that called this saw the team: its session is this
    /// render's, never the one presenting the sheet (`TeamEditSheetRequest`).
    private func openArtifactEditor(_ mode: EditorMode<TeamArtifact>) {
        artifactSheet = TeamEditSheetRequest(mode: mode, session: session)
    }

    // MARK: - Empty State

    private var emptyState: some View {
        SettingsEmptyState(
            title: "No Artifacts",
            systemImage: "doc.text",
            description: "Add artifacts to define the deliverables produced by roles",
            actionTitle: "Add First Artifact",
            action: { openArtifactEditor(.create) }
        )
    }

    // MARK: - Artifact List

    private var artifactList: some View {
        // Custom LazyVStack instead of the native `List(selection:)` — DS
        // requires `Colors.accentTint` selection + `CornerRadius.small`
        // corners; List's system-tint wash + rounded-pill selection clash
        // with the palette. See sibling refactor in `RoleListView.roleList`.
        ScrollView {
            LazyVStack(spacing: Spacing.xxs) {
                ForEach(filteredArtifacts) { artifact in
                    SelectableArtifactRow(
                        artifact: artifact,
                        team: team,
                        isSelected: selectedArtifactID == artifact.id,
                        onSelect: { selectedArtifactID = artifact.id },
                        onEdit: { openArtifactEditor(.edit(artifact)) }
                    )
                    .accessibilityAction(named: "Edit") {
                        openArtifactEditor(.edit(artifact))
                    }
                    .contextMenu {
                        Button {
                            openArtifactEditor(.edit(artifact))
                        } label: {
                            Label("Edit...", systemImage: "pencil")
                        }

                        Button {
                            handleDuplicateArtifact(artifact)
                        } label: {
                            Label("Duplicate", systemImage: "doc.on.doc")
                        }

                        Divider()

                        Button {
                            handleExportArtifact(artifact)
                        } label: {
                            Label("Export Artifact...", systemImage: "square.and.arrow.up")
                        }

                        Divider()

                        Button(role: .destructive) {
                            showingDeleteConfirmation = artifact
                        } label: {
                            Label("Delete", systemImage: "trash")
                        }
                    }
                }
            }
            .padding(.horizontal, Spacing.small)
            .padding(.vertical, Spacing.xs)
        }
    }

}

// MARK: - Shared Team Editor List Controls

struct TeamEditorListAddControls: View {
    let addHelp: String
    let newItemTitle: String
    let importItemTitle: String
    let onCreate: () -> Void
    let onImport: () -> Void

    var body: some View {
        Button(action: onCreate) {
            Image(systemName: "plus")
                .font(Typography.termBase.weight(.bold))
                .foregroundStyle(Colors.accent)
                .frame(width: 28, height: 28)
                .background(Colors.accentTint)
                .overlay(
                    Rectangle()
                        .strokeBorder(Colors.accentBorder, lineWidth: Spacing.hairline)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(addHelp)
        .accessibilityLabel(addHelp)

        Menu {
            Button(action: onCreate) {
                Label(newItemTitle, systemImage: "plus")
            }

            Button(action: onImport) {
                Label(importItemTitle, systemImage: "square.and.arrow.down")
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(Typography.subheadlineMedium)
                .foregroundStyle(Colors.textSecondary)
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .buttonStyle(.plain)
        .fixedSize()
    }
}

// MARK: - Selectable Artifact Row

/// DS-styled wrapper around `ArtifactListItemView` — see
/// `SelectableRoleRow` for rationale.
private struct SelectableArtifactRow: View {
    let artifact: TeamArtifact
    let team: Team
    let isSelected: Bool
    let onSelect: () -> Void
    let onEdit: () -> Void

    @State private var isHovered = false

    var body: some View {
        ArtifactListItemView(artifact: artifact, team: team)
            .modifier(SelectableListRowChrome(
                isSelected: isSelected,
                isHovered: isHovered,
                onHover: { isHovered = $0 },
                onSelect: onSelect,
                onEdit: onEdit
            ))
    }
}

// MARK: - Artifact List Item View

/// Compact artifact list item showing icon, name, MIME type, and role connections.
private struct ArtifactListItemView: View {
    let artifact: TeamArtifact
    let team: Team

    private static let iconSize: CGFloat = 28

    var body: some View {
        HStack(spacing: Spacing.medium) {
            // Artifact icon — bare glyph, matching `RoleListItemView`.
            Image(systemName: artifact.icon)
                .font(Typography.termLg)
                .foregroundStyle(Colors.accent)
                .frame(width: Self.iconSize, height: Self.iconSize)

            // Name + details
            VStack(alignment: .leading, spacing: Spacing.xxs) {
                Text(artifact.name)
                    .font(Typography.subheadlineSemibold)
                    .foregroundStyle(Colors.textPrimary)
                    .lineLimit(1)

                // Role connections summary
                if !roleConnectionSummary.isEmpty {
                    Text(roleConnectionSummary)
                        .font(Typography.caption)
                        .foregroundStyle(Colors.textSecondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 0)

            // MIME type label
            Text(artifact.mimeType)
                .font(Typography.term2xs)
                .lineLimit(1)
                .foregroundStyle(Colors.textSecondary)
        }
        .padding(.vertical, Spacing.xs)
    }

    // MARK: - Helpers

    private var roleConnectionSummary: String {
        let producers = team.rolesProducing(artifactName: artifact.name)
        let consumers = team.rolesRequiring(artifactName: artifact.name)

        var parts: [String] = []
        if let producer = producers.first {
            parts.append(producer.name)
        }
        if !consumers.isEmpty {
            let names = consumers.prefix(2).map(\.name).joined(separator: ", ")
            let suffix = consumers.count > 2 ? " +\(consumers.count - 2)" : ""
            parts.append(names + suffix)
        }
        return parts.joined(separator: " \u{2192} ")
    }
}

#Preview {
    // A store only for the folder lifecycle a session needs: the list itself reads none.
    @Previewable @State var store = PreviewStore.make()
    let team = Team.default
    let lifecycle = store.currentFolderLifecycle
    ArtifactListView(
        team: .constant(team),
        session: TeamEditCommitQueue.Session(team: team, lifecycle: lifecycle),
        onSave: {}
    )
    .frame(width: 600, height: 800)
}
