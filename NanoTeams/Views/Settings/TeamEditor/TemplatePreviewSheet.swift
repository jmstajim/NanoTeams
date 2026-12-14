import AppKit
import SwiftUI

// MARK: - Template Preview Sheet

/// Sheet showing the wire system_prompt for the selected role and template
/// kind. Built by `PromptBuilder.buildWirePromptPreview` — only the
/// step-execution kind is byte-identity tested against the production wire
/// build; consultation and meeting share the same `TemplateResolver.resolveSystemPrompt`
/// pipeline as their runtime, so byte parity is structural for the body, plus
/// the meeting Harmony block is appended verbatim from the same
/// `NativeLMStudioClient.buildToolSchemaSection` the runtime uses.
///
/// Runtime-only slots (`requestingRoleName`, `meetingTopic`) get deterministic
/// preview values so the body matches wire shape. Generated Team placeholder
/// surfaces an explanatory error pane — its real team is built by an LLM call
/// at run time.
///
/// Body never reads `store.*` directly — env reads only inside `.task`
/// closures so orchestrator emissions during a running task don't fire body
/// re-evals here.
struct TemplatePreviewSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(StoreConfiguration.self) private var config
    @Environment(NTMSOrchestrator.self) private var store
    let team: Team
    let templateType: TemplateType
    let workFolder: WorkFolderProjection?
    @State private var selectedRoleID: String?
    @State private var rendered: WirePreviewRender = .notRendered
    /// Meeting kind only — toggle between non-coordinator (default) and
    /// coordinator views. The runtime emits a different `coordinatorHint`
    /// for each; without this toggle the meeting preview was locked to the
    /// non-coordinator branch and silently diverged from the actual wire
    /// payload for coordinator roles.
    @State private var previewAsCoordinator: Bool = false
    /// The mode the selected role's next request would run under, resolved in `.task`
    /// through the orchestrator's memo for the role's EFFECTIVE config (its override, else the
    /// global one). `.promptTaught` until resolved — the bytes every earlier preview showed.
    @State private var toolCallingMode: ToolCallingMode = .promptTaught
    @State private var isVisionAvailable: Bool = false

    enum TemplateType {
        case system
        case consultation
        case meeting

        fileprivate var kind: WirePromptKind {
            switch self {
            case .system: return .stepExecution
            case .consultation: return .consultation
            case .meeting: return .meeting
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: Spacing.s) {
                MonoLabel(text: "Template Preview", rule: true)
                Spacer()
                if templateType == .meeting {
                    Toggle("As Coordinator", isOn: $previewAsCoordinator)
                        .toggleStyle(.terminal)
                        .help("Preview the prompt the meeting coordinator role receives. Runtime emits a different coordinator hint than non-coordinator participants.")
                }
                TerminalPicker(
                    selection: $selectedRoleID,
                    options: nonSupervisorRoles.map { (value: Optional($0.id), label: $0.name) }
                )
                .frame(width: 200)
                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .buttonStyle(TerminalButtonStyle(variant: .secondary, size: .compact))
            }
            .padding(.horizontal, Spacing.standard)
            .padding(.vertical, Spacing.m)

            TerminalDivider()

            if selectedRoleID == nil {
                Text("(select a role)")
                    .font(Typography.termBase)
                    .foregroundStyle(Colors.textSecondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                switch rendered {
                case .notRendered:
                    Color.clear
                case .success(_, let attributed):
                    ResolvedPromptView(attributed: attributed)
                case .failure(let error):
                    WirePreviewUnavailableView(error: error)
                }
            }
        }
        .frame(minWidth: 600, minHeight: 400)
        .background(Colors.surfacePrimary)
        .fontDesign(.monospaced)
        .onAppear {
            if selectedRoleID == nil {
                selectedRoleID = nonSupervisorRoles.first?.id
            }
        }
        // `.task` closures run outside the body-tracking context — env reads
        // inside don't register observation, so orchestrator emissions during
        // a running task no longer fire body re-evals here. Refreshes on
        // role selection or coordinator-toggle change.
        .task(id: TaskFingerprint(selectedRoleID: selectedRoleID, isCoordinator: previewAsCoordinator)) {
            // Rescan agent instruction files first — the wire rescans at every
            // startRun, so a preview rendered from a stale snapshot would be
            // byte-identical to the PREVIOUS wire, not the upcoming one.
            await store.refreshAgentInstructions()
            // Same reason for role-attached skills: their bodies are read at
            // scan time, so a stale snapshot would preview the previous wire.
            await store.refreshAgentSkills()
            let resolvedCapabilities = await resolveCapabilitiesFromEnv()
            toolCallingMode = resolvedCapabilities.mode
            isVisionAvailable = resolvedCapabilities.visionAvailable
            rendered = renderFromEnv()
        }
    }

    /// The role's effective config — override, else global — resolved through the same memos
    /// the step uses, so the preview matches both the tool-calling block and `analyze_image`
    /// availability that the wire will carry.
    private func resolveCapabilitiesFromEnv() async -> (mode: ToolCallingMode, visionAvailable: Bool) {
        guard let id = selectedRoleID, let role = team.roles.first(where: { $0.id == id })
        else { return (.promptTaught, store.visionLLMConfig != nil) }
        let effective = LLMExecutionService.buildEffectiveConfig(
            globalConfig: store.globalLLMConfig, roleOverride: role.llmOverride)
        guard let resolved = try? await store.resolveServedModel(for: effective) else {
            // `resolveServedModel` throws only on `.foreignServer` — do not report a stale
            // cached native-vision verdict from a previous server at this address.
            return (.promptTaught, store.visionLLMConfig != nil)
        }
        let mode = await store.resolveToolCallingMode(for: resolved)
        let needsVisionCheck = templateType == .system && role.toolIDs.contains(ToolNames.analyzeImage)
        let visionAvailable = needsVisionCheck
            ? await store.resolveVisionAvailability(for: resolved)
            : store.visionLLMConfig != nil
        return (mode, visionAvailable)
    }

    /// Combined identity for `.task(id:)` — re-runs the renderer when either
    /// the selected role or the coordinator toggle changes.
    private struct TaskFingerprint: Hashable {
        let selectedRoleID: String?
        let isCoordinator: Bool
    }

    private var nonSupervisorRoles: [TeamRoleDefinition] {
        team.nonSupervisorRoles
    }

    /// Reads env (`store`, `config`, `workFolder`) inside a `.task` closure so
    /// the reads happen outside SwiftUI's observation-tracking context.
    /// Without this isolation, every orchestrator emission during a running
    /// task would fire a body re-eval here.
    private func renderFromEnv() -> WirePreviewRender {
        // Nothing selected yet — the sheet displays a "(select a role)" hint
        // separately. Return `.notRendered` (no error) so the UI doesn't show
        // the error pane during the brief pre-selection moment.
        guard let id = selectedRoleID else { return .notRendered }

        // Role id is set but no longer in the team — stale selection (role
        // got deleted from another surface while the sheet is open). Surface
        // an explanatory error instead of a blank pane.
        guard let role = team.roles.first(where: { $0.id == id }) else {
            return .failure(.roleNotFoundInTeam(roleID: id, teamName: team.name))
        }
        let inputs = PromptBuilder.WirePreviewInputs(
            role: role,
            team: team,
            allTeams: store.snapshot?.projection.teams ?? [],
            workFolder: workFolder,
            workFolderState: PromptBuilder.WireWorkFolder.from(orchestratorURL: store.workFolderURL),
            selectedScheme: workFolder?.settings.selectedScheme,
            isVisionConfigured: isVisionAvailable,
            approval: ToolApprovalAvailability.forTeam(
                bashMode: config.bashMode,
                computerUseMode: config.computerUseMode,
                team: team,
                workFolderSettings: workFolder?.settings),
            macOSPolicy: config.effectiveMacOSIntegrationsPolicy,
            globalContext: config.globalContext,
            isCoordinator: previewAsCoordinator,
            agentInstructions: store.agentInstructions,
            attachedSkills: store.roleSkills?.resolve(role.attachedSkillIDs) ?? [],
            toolCallingMode: toolCallingMode
        )
        return renderWirePreview(kind: templateType.kind, inputs: inputs)
    }
}

// MARK: - Previews

#Preview("System Template") {
    @Previewable @State var previewStore = PreviewStore.make()
    TemplatePreviewSheet(
        team: Team.default,
        templateType: .system,
        workFolder: nil
    )
    .environment(StoreConfiguration())
    .environment(previewStore)
    .frame(width: 700, height: 1000)
}

#Preview("Consultation Template") {
    @Previewable @State var previewStore = PreviewStore.make()
    TemplatePreviewSheet(
        team: Team.default,
        templateType: .consultation,
        workFolder: nil
    )
    .environment(StoreConfiguration())
    .environment(previewStore)
    .frame(width: 700, height: 1000)
}

#Preview("Meeting Template") {
    @Previewable @State var previewStore = PreviewStore.make()
    TemplatePreviewSheet(
        team: Team.default,
        templateType: .meeting,
        workFolder: nil
    )
    .environment(StoreConfiguration())
    .environment(previewStore)
    .frame(width: 700, height: 1000)
}
