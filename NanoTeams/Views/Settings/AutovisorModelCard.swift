import SwiftUI

/// The Autovisor's Model card — the same endpoint editor the Vision / Generate-Team cards use:
/// URL + inherited token + model picker with Refresh. Empty fields fall back to the global LLM
/// (placeholders surface the live defaults). Backed by the Manager role's `llmOverride` rather
/// than a `StoreConfiguration` field, so every write goes through the orchestrator's setter
/// (`onSetOverride`).
///
/// Its own view (it was a computed property of `AutovisorSettingsView`) so that its states
/// (such as a manager model a newer build stored) have a canvas with no work folder or
/// orchestrator behind it.
struct AutovisorModelCard: View {
    @Environment(ModelCatalog.self) private var modelCatalog

    /// Read for the global slot the override inherits from.
    let configuration: StoreConfiguration
    /// The Manager role's override (`NTMSOrchestrator.autovisorRole?.llmOverride`).
    let managerOverride: LLMOverride?
    /// `setAutovisorLLMOverride(baseURL:model:provider:)` — the card's only manual write path.
    let onSetOverride: (_ baseURL: String?, _ model: String?, _ provider: LLMProvider?) -> Void
    /// Syncs a freshly read served model against the LIVE manager override (never a stale view snapshot).
    let onAdoptServedModel: (_ served: ServedModel, _ baseURL: String, _ provider: LLMProvider) -> Void
    let onTokenError: (Error) -> Void

    /// Per-server bearer token for the manager's LLM override. `LLMTokenField`
    /// (inside `LLMEndpointEditor`) owns the load/save lifecycle keyed by the URL.
    @State private var managerApiToken = ""

    var body: some View {
        SettingsCard(
            header: "Model"
        ) {
            // A newer build's model setting kept on the manager role: said before the first
            // change replaces it.
            UnreadableSettingNoticeRow(keptProvider: managerOverride?.unreadable?.provider)

            // The manager's model can live on a different provider than the
            // global chat LLM — pin its wire format here (`nil` = inherit).
            LLMProviderOverridePicker(selection: managerProviderBinding)

            LLMEndpointEditor(
                baseURL: baseURLBinding,
                modelName: modelNameBinding,
                apiToken: $managerApiToken,
                urlPrompt: inheritedURLPrompt,
                emptyModelLabel: emptyModelLabel,
                onTokenSaveError: onTokenError,
                onTokenLoadError: onTokenError,
                onURLCommit: {
                    Task { await syncModels(refresh: false) }
                },
                availableModels: modelCatalog.models(for: effectiveFetchURL, provider: effectiveFetchProvider),
                isFetchingModels: modelCatalog.isFetching(effectiveFetchURL, provider: effectiveFetchProvider),
                status: EndpointStatus.resolve(
                    fetchError: modelCatalog.error(for: effectiveFetchURL, provider: effectiveFetchProvider),
                    isFetching: modelCatalog.isFetching(effectiveFetchURL, provider: effectiveFetchProvider)
                ),
                onRefreshModels: {
                    Task { await syncModels(refresh: true) }
                }
            )
        }
        .task(id: effectiveFetchProvider) {
            // Load on first appear and when switching provider. URL edits re-fetch via
            // onURLCommit / Refresh; on a server that chooses its model (Splash), automatically
            // adopts the served model.
            await syncModels(refresh: false)
        }
    }

    private func syncModels(refresh: Bool) async {
        let url = effectiveFetchURL
        let provider = effectiveFetchProvider
        let served = refresh
            ? await modelCatalog.refreshModelField(url: url, provider: provider)
            : await modelCatalog.loadModelField(url: url, provider: provider)
        guard let served else { return }
        onAdoptServedModel(served, url, provider)
    }

    // MARK: - LLM override helpers (mirror GenerateTeamLLMOverrideCard)

    private var globalURL: String {
        configuration.llmBaseURLString.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var inheritedURLPrompt: String {
        globalURL.isEmpty ? effectiveFetchProvider.defaultBaseURL : globalURL
    }

    private var emptyModelLabel: String {
        LLMOverrideEditor.emptyModelLabel(
            effectiveProvider: effectiveFetchProvider,
            effectiveURL: effectiveFetchURL,
            globalProvider: configuration.llmProvider,
            globalURL: globalURL,
            globalModel: configuration.llmModelName,
            availableModels: modelCatalog.models(for: effectiveFetchURL, provider: effectiveFetchProvider))
    }

    /// URL the picker reads from — override URL when typed, else the global LLM URL.
    private var effectiveFetchURL: String {
        let custom = (managerOverride?.baseURLString ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return custom.isEmpty ? globalURL : custom
    }

    /// Provider for the model-list fetch — the override's provider when set
    /// (matches `buildEffectiveConfig` resolution), else the global one.
    private var effectiveFetchProvider: LLMProvider {
        managerOverride?.provider ?? configuration.llmProvider
    }

    private var baseURLBinding: Binding<String> {
        Binding(
            get: { managerOverride?.baseURLString ?? "" },
            set: { onSetOverride($0, managerOverride?.modelName, managerOverride?.provider) }
        )
    }

    private var managerProviderBinding: Binding<LLMProvider?> {
        Binding(
            get: { managerOverride?.provider },
            set: { onSetOverride(managerOverride?.baseURLString, managerOverride?.modelName, $0) }
        )
    }

    private var modelNameBinding: Binding<String> {
        Binding(
            get: { managerOverride?.modelName ?? "" },
            set: { onSetOverride(managerOverride?.baseURLString, $0, managerOverride?.provider) }
        )
    }
}

// MARK: - Previews

/// The manager's override as a newer build stored it, with a provider this one does not know.
#Preview("Autovisor model — kept newer setting") {
    @Previewable @State var configuration = PreviewStore.configuration()
    @Previewable @State var catalog = PreviewStore.catalog()
    ScrollView {
        AutovisorModelCard(
            configuration: configuration,
            managerOverride: autovisorModelCardPreviewKeptOverride,
            onSetOverride: { _, _, _ in }, onAdoptServedModel: { _, _, _ in }, onTokenError: { _ in })
            .padding(Spacing.m)
    }
    .environment(catalog)
    .frame(width: 669, height: 420)
    .background(Colors.surfacePrimary)
}

/// Decoded from the JSON a newer build writes, so the canvas shows the value storage really keeps.
// periphery:ignore - used in #Preview macros
private let autovisorModelCardPreviewKeptOverride: LLMOverride? = try? JSONDecoder().decode(
    LLMOverride.self,
    from: Data(#"{"provider":"mlx-server","baseURLString":"http://127.0.0.1:8080","modelName":"m"}"#.utf8))
