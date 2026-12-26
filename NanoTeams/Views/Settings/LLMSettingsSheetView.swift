import SwiftUI

/// LLM settings with card layout.
///
/// Owns Test-Connection state. Model lists come from the shared
/// `ModelCatalog`, so opening multiple settings tabs against the same
/// server doesn't re-issue `/api/v1/models`.
struct LLMSettingsView: View {
    @Environment(StoreConfiguration.self) var config
    @Environment(NTMSOrchestrator.self) var store
    @Environment(ModelCatalog.self) var modelCatalog
    /// Optional on purpose: this view's `#Preview` injects no monitor, and a
    /// missing `@Observable` environment value is a runtime trap rather than nil.
    @Environment(LLMStatusMonitor.self) private var statusMonitor: LLMStatusMonitor?

    @State private var connectionStatus: LLMConnectionStatus = .idle
    @State private var statusMessage: String = ""

    /// In-memory mirror of the LM Studio bearer token for the currently-typed
    /// URL. `LLMTokenField` (inside `LLMEndpointEditor`) owns the
    /// load-on-appear / save-on-change Keychain lifecycle — this view only
    /// holds the binding so it can pass the live value to Test Connection.
    @State private var apiToken: String = ""

    private var availableModels: [String] {
        modelCatalog.models(for: config.llmBaseURLString, provider: config.llmProvider)
    }

    private var isFetchingModels: Bool {
        modelCatalog.isFetching(config.llmBaseURLString, provider: config.llmProvider)
    }

    private var modelFetchError: String? {
        modelCatalog.error(for: config.llmBaseURLString, provider: config.llmProvider)
    }

    var body: some View {
        @Bindable var config = config

        ScrollView {
            VStack(spacing: Spacing.small) {
                HStack(spacing: Spacing.small) {
                    Image(systemName: "info.circle")
                        .font(Typography.caption)
                        .foregroundStyle(Colors.info)
                    Text(providerRequirementNote)
                        .font(Typography.caption)
                        .foregroundStyle(Colors.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, Spacing.xs)
                .padding(.vertical, Spacing.xxs)

                LLMServerConfigCard(
                    config: config,
                    apiToken: $apiToken,
                    connectionStatus: connectionStatus,
                    statusMessage: statusMessage,
                    availableModels: availableModels,
                    isFetchingModels: isFetchingModels,
                    modelFetchError: modelFetchError,
                    onTestConnection: { Task { await testConnection() } },
                    onRefreshModels: { Task { await refreshModels() } },
                    onTokenSaveError: { error in
                        store.lastErrorMessage = "Could not save API token: \(error.localizedDescription)"
                    },
                    onTokenLoadError: { error in
                        store.lastErrorMessage = "Could not read saved API token: \(error.localizedDescription)"
                    },
                    onURLCommit: {
                        // The commit boundary endpoint-keyed views watch. Bumped
                        // here rather than from `llmBaseURLString`'s setter, which
                        // fires on every keystroke.
                        config.noteLLMEndpointCommitted()
                        Task { await testConnection() }
                        // Reconcile from the COMMIT boundary, never from the
                        // live binding: the URL field writes on every
                        // keystroke, so a fingerprint-driven reconcile would
                        // compare a half-typed URL against the owned
                        // instance's base and unload a resident model because
                        // the user was editing a port number.
                        Task { await store.reconcileAndReportResidency() }
                    }
                )

                LLMModelDetailsCard(config: config)

                LLMRoleConcurrencyCard(config: config)

                DownloadedModelsCard()

                LLMErrorHandlingCard(config: config)
            }
            .padding(Spacing.medium)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Colors.surfacePrimary)
        // NOTE: the model-switch (unload old / load new) hook is NOT here — it
        // lives in MainLayoutView so the status-bar quick picker is covered too.
        .task(id: config.llmProvider) {
            // Load on first appear and when switching provider. URL edits do NOT
            // re-trigger here — that would ping the server on every keystroke. The
            // URL field's onCommit (focus loss / Enter) runs Test Connection
            // which refreshes and auto-selects on success; the Refresh button
            // forces a re-fetch independently.
            await loadModelsForCurrentProvider()
        }
    }

    private var providerRequirementNote: String {
        switch config.llmProvider {
        case .lmStudio: "Requires LM Studio 0.4.0 or later."
        case .ollama: "Requires Ollama 0.9 or later."
        // The one release this was read and measured against.
        case .splash: "Requires Splash 1.7.4 or later."
        }
    }

    // MARK: - Actions

    private func loadModelsForCurrentProvider() async {
        let url = config.llmBaseURLString
        let provider = config.llmProvider
        await modelCatalog.loadIfNeeded(url: url, provider: provider)
        guard provider.modelChosenByServer else { return }
        if let statusMonitor {
            _ = await statusMonitor.checkNow()
            if let served = statusMonitor.servedModel(baseURL: url, provider: provider) {
                config.adoptServedModel(served, baseURL: url, provider: provider)
            }
        } else if let served = await modelCatalog.loadServedModel(url: url, provider: provider) {
            config.adoptServedModel(served, baseURL: url, provider: provider)
        }
    }

    private func refreshModels() async {
        let url = config.llmBaseURLString
        let provider = config.llmProvider
        let served = await modelCatalog.refreshModelField(url: url, provider: provider)
        if provider.modelChosenByServer {
            statusMonitor?.noteServed(served, baseURL: url, provider: provider)
        }
        if let served {
            config.adoptServedModel(served, baseURL: url, provider: provider)
        }
    }

    private func testConnection() async {
        connectionStatus = .checking
        statusMessage = ""
        let url = config.llmBaseURLString
        let provider = config.llmProvider

        let result = await LLMConnectionChecker.checkWithMessage(
            baseURL: url,
            provider: provider,
            bearerToken: apiToken)
        connectionStatus = result.isReachable ? .success : .failure
        statusMessage = result.message
        // Feed the shared monitor so the status strip agrees with what this card
        // just reported, instead of holding the stale verdict until the next poll
        // tick. Success publishes directly; failure triggers the monitor's own
        // probe rather than publishing red — this probe's token may differ from
        // the Keychain-resolved one the monitor uses, so a failure here is
        // evidence, not a verdict.
        await statusMonitor?.noteProbeOutcome(reachable: result.isReachable)
        if result.isReachable {
            // Publish and immediately adopt the model a server-chosen provider (Splash) serves,
            // even when the monitor already saw that same model earlier (e.g. after clearing the field).
            statusMonitor?.noteServed(result.served, baseURL: url, provider: provider)
            if let served = result.served {
                config.adoptServedModel(served, baseURL: url, provider: provider)
            }
            await modelCatalog.refresh(url: url, provider: provider)
        }
    }
}

#Preview {
    @Previewable @State var store = PreviewStore.make()
    @Previewable @State var catalog = PreviewStore.catalog()
    LLMSettingsView()
        .environment(store)
        .environment(store.configuration)
        .environment(catalog)
}

/// Settings → LLM on Splash: the requirement note, the three-segment provider picker, the
/// auto-selected served model, Model Details and Downloaded Models in their Splash states.
/// 669 pt: the Settings detail at the window's minimum. No server is reached — the settings
/// are in memory, the catalog answers a fixed served model.
#Preview("LLM — Splash") {
    @Previewable @State var store = PreviewStore.make(downloadedModelStore: SplashDownloadedModelStore())
    @Previewable @State var config = PreviewStore.configuration([
        StoreConfiguration.Keys.llmProvider: LLMProvider.splash.rawValue,
        StoreConfiguration.Keys.llmBaseURL: "http://127.0.0.1:8000",
        StoreConfiguration.Keys.llmModel: PreviewStore.servedSplashModel.suggestedName,
    ])
    @Previewable @State var catalog = PreviewStore.catalog(serving: PreviewStore.servedSplashModel)
    LLMSettingsView()
        .environment(store)
        .environment(config)
        .environment(catalog)
        .frame(width: 669, height: 1100)
}
