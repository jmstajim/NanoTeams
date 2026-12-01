import SwiftUI

/// The Autovisor's Model card — the same endpoint editor the Vision / Generate-Team cards use:
/// URL + inherited token + model picker with Refresh. Empty fields fall back to the global LLM
/// (placeholders surface the live defaults). Backed by the Manager role's `llmOverride` rather
/// than a `StoreConfiguration` field, so every write goes through the orchestrator's setter
/// (`onSetOverride`).
///
/// Its own view (it was a computed property of `AutovisorSettingsView`) so that each of its states
/// has a canvas — a manager model a newer build stored, a server that serves another model — with
/// no work folder or orchestrator behind it.
struct AutovisorModelCard: View {
    @Environment(ModelCatalog.self) private var modelCatalog

    /// Read for the global slot the override inherits from.
    let configuration: StoreConfiguration
    /// The Manager role's override (`NTMSOrchestrator.autovisorRole?.llmOverride`).
    let managerOverride: LLMOverride?
    /// `setAutovisorLLMOverride(baseURL:model:provider:)` — the card's only write path.
    let onSetOverride: (_ baseURL: String?, _ model: String?, _ provider: LLMProvider?) -> Void
    /// The served-model row's action (`useServedModelForAutovisorManager`).
    let onUseServedModel: (ServedModelMismatch.Notice) -> Void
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
                    Task { await modelCatalog.loadModelField(url: effectiveFetchURL, provider: effectiveFetchProvider) }
                },
                availableModels: modelCatalog.models(for: effectiveFetchURL, provider: effectiveFetchProvider),
                isFetchingModels: modelCatalog.isFetching(effectiveFetchURL, provider: effectiveFetchProvider),
                status: EndpointStatus.resolve(
                    fetchError: modelCatalog.error(for: effectiveFetchURL, provider: effectiveFetchProvider),
                    isFetching: modelCatalog.isFetching(effectiveFetchURL, provider: effectiveFetchProvider)
                ),
                onRefreshModels: {
                    Task { await modelCatalog.refreshModelField(url: effectiveFetchURL, provider: effectiveFetchProvider) }
                }
            )

            // The model the manager's server CHOSE, when it is not the one the manager sends —
            // while the manager has an override of its own (otherwise it runs on Settings → LLM,
            // whose row covers it).
            ServedModelMismatchRow(
                target: ModelFieldTarget.inheritingGlobal(
                    managerOverride, global: configuration.globalLLMConfig),
                onUse: onUseServedModel)
        }
        .task {
            // First-appear populate. URL edits re-fetch via onURLCommit / Refresh; each also
            // asks a server that chooses its model what it serves now, for the row above.
            await modelCatalog.loadModelField(url: effectiveFetchURL, provider: effectiveFetchProvider)
        }
    }

    // MARK: - LLM override helpers (mirror GenerateTeamLLMOverrideCard)

    private var globalURL: String {
        configuration.llmBaseURLString.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var inheritedURLPrompt: String {
        globalURL.isEmpty ? effectiveFetchProvider.defaultBaseURL : globalURL
    }

    private var emptyModelLabel: String {
        let g = configuration.llmModelName.trimmingCharacters(in: .whitespacesAndNewlines)
        return g.isEmpty ? "Use global model" : "Use global: \(g)"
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

/// The manager on its own Splash, naming a model the server no longer serves: the row offers the
/// one it does.
#Preview("Autovisor model — Splash serves another model") {
    @Previewable @State var configuration = PreviewStore.configuration()
    @Previewable @State var catalog = PreviewStore.catalog(serving: PreviewStore.servedSplashModel)
    ScrollView {
        AutovisorModelCard(
            configuration: configuration,
            managerOverride: LLMOverride(
                baseURLString: "http://127.0.0.1:8000", modelName: "org/old-model:Q4", provider: .splash),
            onSetOverride: { _, _, _ in }, onUseServedModel: { _ in }, onTokenError: { _ in })
            .padding(Spacing.xl)
    }
    .environment(catalog)
    .frame(width: 669, height: 420)
    .background(Colors.surfacePrimary)
}

/// The manager's override as a newer build stored it, with a provider this one does not know.
#Preview("Autovisor model — kept newer setting") {
    @Previewable @State var configuration = PreviewStore.configuration()
    @Previewable @State var catalog = PreviewStore.catalog()
    ScrollView {
        AutovisorModelCard(
            configuration: configuration,
            managerOverride: autovisorModelCardPreviewKeptOverride,
            onSetOverride: { _, _, _ in }, onUseServedModel: { _ in }, onTokenError: { _ in })
            .padding(Spacing.xl)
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
