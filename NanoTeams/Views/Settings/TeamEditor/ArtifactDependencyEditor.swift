import SwiftUI

// MARK: - Artifact Dependency Editor

/// Reusable component for editing artifact dependencies.
struct ArtifactDependencyEditor: View {
    @Binding var requiredArtifacts: [String]
    @Binding var producedArtifacts: [String]
    let availableArtifacts: [String]
    /// Artifacts excluded from the "Produced" selector (e.g. SystemTemplates.supervisorTaskArtifactName is Supervisor-only)
    var excludeFromProduced: Set<String> = []
    var onCreateNewForRequired: (() -> Void)? = nil
    var onCreateNewForProduced: (() -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.standard) {
            // Required Artifacts
            VStack(alignment: .leading, spacing: Spacing.s) {
                HStack(spacing: Spacing.xs) {
                    Text("↓").font(Typography.termSm).foregroundStyle(Colors.info)
                    MonoLabel(text: "Required Artifacts")
                }

                ArtifactSelectorView(
                    selected: $requiredArtifacts,
                    availableArtifacts: availableArtifacts,
                    placeholder: "This role doesn't require any artifacts",
                    onCreateNew: onCreateNewForRequired
                )
            }

            TerminalDivider()

            // Produced Artifacts
            VStack(alignment: .leading, spacing: Spacing.s) {
                HStack(spacing: Spacing.xs) {
                    Text("↑").font(Typography.termSm).foregroundStyle(Colors.artifact)
                    MonoLabel(text: "Produced Artifacts")
                }

                ArtifactSelectorView(
                    selected: $producedArtifacts,
                    availableArtifacts: availableArtifacts.filter { !excludeFromProduced.contains($0) },
                    placeholder: "This role doesn't produce any artifacts",
                    onCreateNew: onCreateNewForProduced
                )
            }
        }
    }
}

// MARK: - Artifact Selector View

/// Individual artifact selector with add/remove functionality.
struct ArtifactSelectorView: View {
    @Binding var selected: [String]
    let availableArtifacts: [String]
    let placeholder: String
    var onCreateNew: (() -> Void)? = nil

    private var remaining: [String] {
        availableArtifacts.filter { !selected.contains($0) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            // Selected artifacts (with remove button)
            if selected.isEmpty {
                Text(placeholder)
                    .font(Typography.caption)
                    .foregroundStyle(Colors.textSecondary)
                    .italic()
                    .padding(Spacing.s)
            } else {
                TerminalFlowLayout(spacing: Spacing.s, lineSpacing: Spacing.s) {
                    ForEach(selected, id: \.self) { artifact in
                        HStack(spacing: Spacing.xs) {
                            Text(artifact)
                                .font(Typography.caption)

                            Button {
                                selected.removeAll { $0 == artifact }
                            } label: {
                                Image(systemName: "xmark")
                                    .font(Typography.caption)
                                    .foregroundStyle(Colors.textSecondary)
                                    .frame(width: 16, height: 16)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Remove \(artifact)")
                        }
                        .padding(.horizontal, Spacing.s)
                        .padding(.vertical, Spacing.xs)
                        .background(Colors.surfaceCard)
                        .overlay(
                            Rectangle()
                                .strokeBorder(Colors.borderSubtle, lineWidth: 1)
                        )
                    }
                }
            }

            // Add artifact menu — terminal-style chrome over a native borderless Menu
            Menu {
                ForEach(remaining, id: \.self) { artifact in
                    Button(artifact) {
                        selected.append(artifact)
                    }
                }

                if remaining.isEmpty {
                    Text("All artifacts selected")
                        .foregroundStyle(Colors.textSecondary)
                }

                if let onCreateNew {
                    Divider()
                    Button("New Artifact...") {
                        onCreateNew()
                    }
                }
            } label: {
                HStack(spacing: Spacing.xs) {
                    Image(systemName: "plus")
                        .font(Typography.caption)
                    Text("Add Artifact")
                        .font(Typography.caption)
                    Image(systemName: "chevron.down")
                        .font(Typography.term2xs)
                        .foregroundStyle(Colors.textSecondary)
                }
                .foregroundStyle(Colors.textPrimary)
                .padding(.horizontal, Spacing.s)
                .padding(.vertical, Spacing.xxs)
                .background(Colors.surfaceElevated)
                .overlay(
                    Rectangle()
                        .strokeBorder(Colors.borderSubtle, lineWidth: 1)
                )
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .disabled(remaining.isEmpty && onCreateNew == nil)
        }
        .padding(Spacing.m)
        .background(Colors.surfacePrimary)
        .overlay(
            Rectangle()
                .strokeBorder(Colors.borderSubtle, lineWidth: Spacing.hairline)
        )
        
    }
}

#Preview("Artifact Dependencies") {
    @Previewable @State var required = ["Supervisor Task", "Product Requirements"]
    @Previewable @State var produced = ["Implementation Plan"]

    ArtifactDependencyEditor(
        requiredArtifacts: $required,
        producedArtifacts: $produced,
        availableArtifacts: [
            "Supervisor Task", "Product Requirements", "Implementation Plan",
            "Design Spec", "Engineering Notes", "Code Review Summary"
        ],
        excludeFromProduced: ["Supervisor Task"]
    )
    .padding()
    .frame(width: 400)
    .background(Colors.surfacePrimary)
}
