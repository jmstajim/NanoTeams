import SwiftUI

/// Shared URL + token + model override editor, bound to any
/// `LLMOverride?` slot on `StoreConfiguration` via a key path. Wraps
/// `LLMEndpointEditor` with the inherited-URL placeholder, the "Use global: …"
/// empty-model label, the effective-fetch-URL resolution, and the
/// auto-clear-to-nil write-back that every override surface needs — so a fix to
/// any of that lands in one place instead of being copy-pasted per card.
///
/// Cards that need extra rows (e.g. Generate Team's Response-Limit / Temperature)
/// embed this editor and add their own rows around it, routing writes through the
/// same `config.writeOverride(...)` helper.
struct LLMOverrideEditor: View {
    @Bindable var config: StoreConfiguration
    let keyPath: ReferenceWritableKeyPath<StoreConfiguration, LLMOverride?>
    var onTokenSaveError: ((Error) -> Void)? = nil
    var onTokenLoadError: ((Error) -> Void)? = nil

    @Environment(ModelCatalog.self) private var modelCatalog
    @State private var apiToken: String = ""

    private var inheritedURLPrompt: String {
        let global = config.llmBaseURLString.trimmingCharacters(in: .whitespaces)
        return global.isEmpty ? effectiveFetchProvider.defaultBaseURL : global
    }

    private var emptyModelLabel: String {
        Self.emptyModelLabel(
            effectiveProvider: effectiveFetchProvider,
            effectiveURL: effectiveFetchURL,
            globalProvider: config.llmProvider,
            globalURL: config.llmBaseURLString,
            globalModel: config.llmModelName,
            availableModels: modelCatalog.models(for: effectiveFetchURL, provider: effectiveFetchProvider))
    }

    /// Placeholder shown in an override's model picker when no model is explicitly set.
    ///
    /// When the override points at a server-chosen provider (Splash) whose provider or normalized
    /// URL differs from the global slot, the global model belongs to another server — display the
    /// model that server serves (`"Served: <name>"`), or `"Served by <Provider>"` before it answers.
    nonisolated static func emptyModelLabel(
        effectiveProvider: LLMProvider,
        effectiveURL: String,
        globalProvider: LLMProvider,
        globalURL: String,
        globalModel: String,
        availableModels: [String]
    ) -> String {
        let pointsAtOwnServer = effectiveProvider != globalProvider
            || effectiveURL.normalizedBaseURL != globalURL.normalizedBaseURL
        if effectiveProvider.modelChosenByServer, pointsAtOwnServer {
            if let served = availableModels.first?.trimmingCharacters(in: .whitespacesAndNewlines),
               !served.isEmpty
            {
                return "Served: \(served)"
            }
            return "Served by \(effectiveProvider.displayName)"
        }
        let global = globalModel.trimmingCharacters(in: .whitespacesAndNewlines)
        return global.isEmpty ? "Use global model" : "Use global: \(global)"
    }

    /// The URL the picker reads from — the override URL when typed, otherwise the
    /// global LLM URL.
    private var effectiveFetchURL: String {
        let custom = (config[keyPath: keyPath]?.baseURLString ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !custom.isEmpty { return custom }
        return config.llmBaseURLString.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Provider used for the model-list fetch — the override's provider when
    /// set (matches `buildEffectiveConfig` resolution), else the global one.
    private var effectiveFetchProvider: LLMProvider {
        config[keyPath: keyPath]?.provider ?? config.llmProvider
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.small) {
            // A newer build's override kept on this slot: said before the first change replaces it.
            UnreadableSettingNoticeRow(keptProvider: config[keyPath: keyPath]?.unreadable?.provider)

            LLMProviderOverridePicker(selection: providerBinding)

            LLMEndpointEditor(
                baseURL: baseURLBinding,
                modelName: modelNameBinding,
                apiToken: $apiToken,
                urlPrompt: inheritedURLPrompt,
                emptyModelLabel: emptyModelLabel,
                onTokenSaveError: onTokenSaveError,
                onTokenLoadError: onTokenLoadError,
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
            // Load on first appear and when switching provider. URL edits re-trigger via
            // onURLCommit; the Refresh button forces a re-fetch. On a server that chooses its
            // model (Splash), automatically adopts the served model.
            await syncModels(refresh: false)
        }
    }

    private func syncModels(refresh: Bool) async {
        let url = effectiveFetchURL
        let provider = effectiveFetchProvider
        let served = refresh
            ? await modelCatalog.refreshModelField(url: url, provider: provider)
            : await modelCatalog.loadModelField(url: url, provider: provider)
        if let served {
            config.adoptServedModel(served, baseURL: url, provider: provider)
        }
    }

    private func stringOverrideBinding(_ field: WritableKeyPath<LLMOverride, String?>) -> Binding<String> {
        Binding(
            get: { config[keyPath: keyPath]?[keyPath: field] ?? "" },
            set: { config.writeOverride(keyPath, field, $0.isEmpty ? nil : $0) }
        )
    }

    private var baseURLBinding: Binding<String> {
        stringOverrideBinding(\.baseURLString)
    }

    private var providerBinding: Binding<LLMProvider?> {
        Binding(
            get: { config[keyPath: keyPath]?.provider },
            set: { config.writeOverride(keyPath, \.provider, $0) }
        )
    }

    private var modelNameBinding: Binding<String> {
        stringOverrideBinding(\.modelName)
    }
}

extension StoreConfiguration {
    /// Writes one field of an `LLMOverride?` slot, auto-clearing the whole slot to
    /// `nil` once every field is back at its default — the single source of truth
    /// for the "no override" persistence semantics shared by every override card.
    func writeOverride<V>(
        _ keyPath: ReferenceWritableKeyPath<StoreConfiguration, LLMOverride?>,
        _ field: WritableKeyPath<LLMOverride, V>,
        _ value: V
    ) {
        var override = self[keyPath: keyPath] ?? LLMOverride()
        override[keyPath: field] = value
        self[keyPath: keyPath] = override.isEmpty ? nil : override
    }
}
