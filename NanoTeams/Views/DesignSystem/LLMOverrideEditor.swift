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
    /// How this slot's empty fields resolve at request time — which server and model its
    /// served-model row compares (`LLMOverrideInheritance`). No default: a judge inherits the
    /// calling role's config, team generation the global one.
    let inheritance: LLMOverrideInheritance
    var onTokenSaveError: ((Error) -> Void)? = nil
    var onTokenLoadError: ((Error) -> Void)? = nil

    @Environment(ModelCatalog.self) private var modelCatalog
    @State private var apiToken: String = ""

    private var inheritedURLPrompt: String {
        let global = config.llmBaseURLString.trimmingCharacters(in: .whitespaces)
        return global.isEmpty ? effectiveFetchProvider.defaultBaseURL : global
    }

    private var emptyModelLabel: String {
        let global = config.llmModelName.trimmingCharacters(in: .whitespacesAndNewlines)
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
        VStack(alignment: .leading, spacing: Spacing.s) {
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

            // The model this slot's server CHOSE, when it is not the one this slot sends — only
            // while the slot names a model the row can speak for (`inheritance`).
            ServedModelMismatchRow(
                target: inheritance.target(of: config[keyPath: keyPath], global: config.globalLLMConfig),
                onUse: { notice in config.useServedModel(notice, inOverride: keyPath) })
        }
        .task {
            // First-appear load only. URL edits re-trigger via onURLCommit; the
            // Refresh button forces a re-fetch. Each also asks a server that chooses
            // its model what it serves now, for the row above.
            await modelCatalog.loadModelField(url: effectiveFetchURL, provider: effectiveFetchProvider)
        }
    }

    private var baseURLBinding: Binding<String> {
        Binding(
            get: { config[keyPath: keyPath]?.baseURLString ?? "" },
            set: { config.writeOverride(keyPath, \.baseURLString, $0.isEmpty ? nil : $0) }
        )
    }

    private var providerBinding: Binding<LLMProvider?> {
        Binding(
            get: { config[keyPath: keyPath]?.provider },
            set: { config.writeOverride(keyPath, \.provider, $0) }
        )
    }

    private var modelNameBinding: Binding<String> {
        Binding(
            get: { config[keyPath: keyPath]?.modelName ?? "" },
            set: { config.writeOverride(keyPath, \.modelName, $0.isEmpty ? nil : $0) }
        )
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

    /// The served-model row's action on an override slot (`ServedModelMismatchRow` under
    /// `LLMOverrideEditor`): the slot's model becomes the one its server serves, through the
    /// slot's own writer — its address, its provider and every other slot untouched.
    func useServedModel(
        _ notice: ServedModelMismatch.Notice,
        inOverride keyPath: ReferenceWritableKeyPath<StoreConfiguration, LLMOverride?>
    ) {
        var model = self[keyPath: keyPath]?.modelName ?? ""
        notice.apply(to: &model)
        writeOverride(keyPath, \.modelName, Optional(model))
    }
}
