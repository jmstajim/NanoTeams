import SwiftUI

// MARK: - Team Prompts Detail View

/// View for editing team prompt templates (system, consultation, meeting).
/// Shows one template at a time via a picker to reduce visual clutter.
/// Displayed under the "Prompts" tab in TeamEditorView.
struct TeamPromptsDetailView: View {
    @Binding var team: Team
    let onSave: () -> Void

    @Environment(NTMSOrchestrator.self) private var store
    @State private var selectedTemplate: PromptTemplate = .system
    @State private var hoveredTemplate: PromptTemplate? = nil
    @State private var showPreview = false
    @State private var pendingInsertion: String?

    var body: some View {
        VStack(spacing: 0) {
            // Underline sub-tab bar (each tab hugs its label; underline sits in overlay
            // so Rectangle() never forces equal-width sibling division with Spacer)
            HStack(spacing: Spacing.medium) {
                ForEach(availablePromptTemplates) { template in
                    let isSelected = selectedTemplate == template
                    let isHovered = hoveredTemplate == template
                    Button {
                        selectedTemplate = template
                    } label: {
                        Text(template.label)
                            .font(Typography.termXs.weight(isSelected ? .semibold : .medium))
                            .foregroundStyle(isSelected || isHovered ? Colors.textPrimary : Colors.textSecondary)
                            .lineLimit(1)
                            .fixedSize()
                            .padding(.vertical, Spacing.xs)
                            .frame(minHeight: 26)
                            .overlay(alignment: .bottom) {
                                Rectangle()
                                    .fill(isSelected ? Colors.accent : .clear)
                                    .frame(height: 2)
                            }
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .onHover { hovering in
                        if hovering {
                            hoveredTemplate = template
                        } else if hoveredTemplate == template {
                            hoveredTemplate = nil
                        }
                    }
                    .accessibilityAddTraits(isSelected ? [.isSelected] : [])
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, Spacing.standard)
            .overlay(alignment: .bottom) {
                TerminalDivider()
            }

            // Description
            Text(selectedTemplate.description)
                .font(Typography.caption)
                .foregroundStyle(Colors.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, Spacing.standard)
                .padding(.top, Spacing.small)

            // Editor
            PromptTemplateEditor(
                template: templateBinding,
                pendingInsertion: $pendingInsertion,
                placeholders: selectedTemplate.placeholders
            )
            .frame(maxHeight: .infinity)
            // Before the border: it has to land on the NSScrollView's own edge, and a padded
            // ancestor would float it off. This editor had no border at all until 2026-08-24 —
            // it filled `surfaceCard` on a `surfacePrimary` pane, the opposite polarity from
            // every other input in the tree.
            .inputSurfaceBorder()
            .padding(.horizontal, Spacing.small)
            .padding(.vertical, Spacing.xs)
            .onChange(of: templateBinding.wrappedValue) { _, _ in onSave() }

            TerminalDivider()

            // Actions bar
            HStack {
                InsertVariableButton(
                    placeholders: selectedTemplate.placeholders,
                    onInsert: { placeholder in
                        pendingInsertion = placeholder
                    }
                )

                Spacer()

                Button("Preview") {
                    showPreview = true
                }
                .buttonStyle(.terminalSecondary)
                .fixedSize(horizontal: true, vertical: false)

                Button("Reset to Default") {
                    resetCurrentTemplate()
                }
                .buttonStyle(.terminalSecondary)
                .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.horizontal, Spacing.standard)
            .padding(.vertical, Spacing.small)
        }
        .sheet(isPresented: $showPreview) {
            TemplatePreviewSheet(
                team: team,
                templateType: selectedTemplate.previewType,
                workFolder: store.snapshot?.projection
            )
        }
        .onChange(of: selectedTemplate) { _, _ in
            pendingInsertion = nil
        }
    }

    // MARK: - Helpers

    /// The managed singleton (Autovisor) is a single-role chat-mode team, so the
    /// Consultation and Meeting templates never apply — only the System prompt is shown.
    private var availablePromptTemplates: [PromptTemplate] {
        team.isManagedSingleton ? [.system] : PromptTemplate.allCases
    }

    private var templateBinding: Binding<String> {
        Binding(
            get: { team[keyPath: selectedTemplate.keyPath] },
            set: { newValue in
                team.assignPromptTemplate(selectedTemplate.promptField, value: newValue)
            }
        )
    }

    private func resetCurrentTemplate() {
        team.assignPromptTemplate(
            selectedTemplate.promptField,
            value: selectedTemplate.defaultTemplate(for: team.templateID)
        )
        onSave()
    }

    // MARK: - Supporting Types

    private enum PromptTemplate: String, CaseIterable, Identifiable {
        case system
        case consultation
        case meeting

        var id: String { rawValue }

        private static let metadata: [PromptTemplate: (
            label: String,
            description: String,
            keyPath: WritableKeyPath<Team, String>,
            placeholders: [(key: String, label: String, category: String)],
            previewType: TemplatePreviewSheet.TemplateType,
            defaultTemplate: (String?) -> String
        )] = [
            .system: (
                "System",
                "The main prompt sent to each role during step execution. Use variables to inject role-specific context.",
                \.systemPromptTemplate,
                SystemTemplates.systemPromptPlaceholders,
                .system,
                { SystemTemplates.defaultSystemTemplate(for: $0) }
            ),
            .consultation: (
                "Consultation",
                "Prompt for teammate consultations via the ask_teammate tool.",
                \.consultationPromptTemplate,
                SystemTemplates.consultationPlaceholders,
                .consultation,
                { SystemTemplates.defaultConsultationTemplate(for: $0) }
            ),
            .meeting: (
                "Meeting",
                "Prompt for meeting participants during team meetings.",
                \.meetingPromptTemplate,
                SystemTemplates.meetingPlaceholders,
                .meeting,
                { SystemTemplates.defaultMeetingTemplate(for: $0) }
            ),
        ]

        var label: String { Self.metadata[self]!.label }
        var description: String { Self.metadata[self]!.description }
        var keyPath: WritableKeyPath<Team, String> { Self.metadata[self]!.keyPath }
        var placeholders: [(key: String, label: String, category: String)] { Self.metadata[self]!.placeholders }
        var previewType: TemplatePreviewSheet.TemplateType { Self.metadata[self]!.previewType }
        func defaultTemplate(for templateID: String?) -> String { Self.metadata[self]!.defaultTemplate(templateID) }

        /// Maps the local UI enum to the domain-level `Team.PromptField` so
        /// `team.assignPromptTemplate(...)` gets the typed surface instead of
        /// a raw `WritableKeyPath<Team, String>` that could accept any String
        /// field on `Team`.
        var promptField: Team.PromptField {
            switch self {
            case .system: return .system
            case .consultation: return .consultation
            case .meeting: return .meeting
            }
        }
    }
}

// MARK: - Previews

#Preview("Prompts Editor") {
    @Previewable @State var team = Team.default
    @Previewable @State var previewStore = PreviewStore.make()
    TeamPromptsDetailView(team: $team, onSave: {})
        .frame(width: 600, height: 500)
        .environment(previewStore)
}
