import SwiftUI

/// Vision (image analysis) configuration card.
///
/// Reads the model list from the shared `ModelCatalog` (keyed by URL), so
/// opening this card on the same server as the global LLM card is a
/// cache hit — no extra `/api/v1/models` request. Refresh button always
/// force-refreshes.
///
/// All fields are always editable when "Enable Vision Model" is on.
/// Empty fields fall back to the main LLM configuration — placeholders
/// surface the live defaults so the user sees what would be used. A
/// "Reset to Defaults" button clears the override fields without
/// disabling vision.
struct LLMVisionCard: View {
    @Bindable var config: StoreConfiguration
    @Binding var apiToken: String
    var onTokenSaveError: ((Error) -> Void)? = nil
    var onTokenLoadError: ((Error) -> Void)? = nil

    @Environment(ModelCatalog.self) private var modelCatalog

    private var inheritedURLPrompt: String {
        let global = config.llmBaseURLString.trimmingCharacters(in: .whitespaces)
        return global.isEmpty ? config.resolvedVisionProvider.defaultBaseURL : global
    }

    private var emptyModelLabel: String {
        LLMOverrideEditor.emptyModelLabel(
            effectiveProvider: config.resolvedVisionProvider,
            effectiveURL: effectiveFetchURL,
            globalProvider: config.llmProvider,
            globalURL: config.llmBaseURLString,
            globalModel: config.llmModelName,
            availableModels: modelCatalog.models(
                for: effectiveFetchURL, provider: config.resolvedVisionProvider, visionOnly: true))
    }

    /// URL the picker reads from — override URL when typed, otherwise
    /// the global LLM URL. Mirrors the runtime fallback in
    /// `buildEffectiveConfig`.
    private var effectiveFetchURL: String {
        let custom = config.visionBaseURLString
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !custom.isEmpty { return custom }
        return config.llmBaseURLString.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        SettingsCard(
            header: "Image Analysis (Vision)",
            info: "Enables image analysis for roles via analyze_image. "
                + "Empty fields fall back to the main LLM configuration."
        ) {
            // A newer build's Vision setup kept on this slot: said before the first change — the
            // toggle included — replaces it.
            UnreadableSettingNoticeRow(keptProvider: config.unreadableVisionSlot?.providerRawValue)

            Toggle(isOn: Binding(
                get: { config.visionEnabled },
                set: { newValue in
                    config.visionEnabled = newValue
                    if newValue {
                        // Adopt the main LLM model as the default vision model
                        // — most setups run a single multimodal model for both,
                        // so this just works out of the box. User can pick a
                        // different one if needed.
                        if config.visionModelName.isEmpty,
                           !config.resolvedVisionProvider.modelChosenByServer
                        {
                            config.visionModelName = config.llmModelName
                        }
                    } else {
                        config.visionModelName = ""
                        config.visionBaseURLString = ""
                        config.visionProvider = nil
                        // Don't touch `apiToken` here — `LLMTokenField` is
                        // removed from the tree when `visionEnabled = false`,
                        // and clearing the binding could race the field's
                        // own onChange handlers and delete the shared
                        // Keychain entry that the main LLM card depends on
                        // (single-server setups share one entry per
                        // CLAUDE.md "Per-URL keying").
                    }
                }
            )) {
                Text("Enable Vision Model")
                    .font(Typography.subheadline)
            }
            .toggleStyle(.terminal)

            if config.visionEnabled {
                // The Vision server can be a DIFFERENT machine/provider than
                // the global chat LLM — pin its wire format here. `nil` =
                // inherit the global provider (`resolvedVisionProvider`).
                LLMProviderOverridePicker(selection: $config.visionProvider)

                LLMEndpointEditor(
                    baseURL: $config.visionBaseURLString,
                    modelName: $config.visionModelName,
                    apiToken: $apiToken,
                    urlPrompt: inheritedURLPrompt,
                    emptyModelLabel: emptyModelLabel,
                    onTokenSaveError: onTokenSaveError,
                    onTokenLoadError: onTokenLoadError,
                    onURLCommit: {
                        Task { await syncModels(refresh: false) }
                    },
                    availableModels: modelCatalog.models(for: effectiveFetchURL, provider: config.resolvedVisionProvider, visionOnly: true),
                    isFetchingModels: modelCatalog.isFetching(effectiveFetchURL, provider: config.resolvedVisionProvider, visionOnly: true),
                    status: EndpointStatus.resolve(
                        fetchError: modelCatalog.error(for: effectiveFetchURL, provider: config.resolvedVisionProvider, visionOnly: true),
                        isFetching: modelCatalog.isFetching(effectiveFetchURL, provider: config.resolvedVisionProvider, visionOnly: true)
                    ),
                    onRefreshModels: {
                        Task { await syncModels(refresh: true) }
                    }
                )
            }
        }
        .onChange(of: config.resolvedVisionProvider) { oldEffective, newEffective in
            // Switching from another provider (either via the Vision provider override or by
            // flipping the global provider while Vision inherits it) onto a server-chosen provider
            // (Splash) must drop a foreign model name (such as LM Studio's, copied on toggle
            // enable) so a text-only or offline Splash server never retains another provider's
            // label. Never touch a kept newer-build Vision slot (`unreadableVisionSlot != nil`).
            if config.visionEnabled,
               config.unreadableVisionSlot == nil,
               !config.visionModelName.isEmpty,
               Self.shouldClearModelOnProviderChange(from: oldEffective, to: newEffective)
            {
                config.visionModelName = ""
            }
        }
        .task(id: "\(config.visionEnabled)|\(config.resolvedVisionProvider.rawValue)") {
            // Populate on first appear, when toggled on, or when the Vision provider changes.
            // URL changes do NOT re-trigger here — that would fetch on every keystroke. The
            // Refresh button + URL field's onCommit are the user-driven re-fetch paths.
            guard config.visionEnabled else { return }
            await syncModels(refresh: false)
        }
    }

    nonisolated static func shouldClearModelOnProviderChange(
        from oldEffective: LLMProvider,
        to newEffective: LLMProvider
    ) -> Bool {
        newEffective.modelChosenByServer && oldEffective != newEffective
    }

    private func syncModels(refresh: Bool) async {
        let url = effectiveFetchURL
        let provider = config.resolvedVisionProvider
        let served = refresh
            ? await modelCatalog.refreshModelField(url: url, provider: provider, visionOnly: true)
            : await modelCatalog.loadModelField(url: url, provider: provider, visionOnly: true)
        if let served {
            config.adoptServedModel(served, baseURL: url, provider: provider)
        }
    }
}
