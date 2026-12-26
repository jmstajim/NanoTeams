import SwiftUI

/// Vision (image analysis) configuration as a top-level Settings tab.
///
/// Owns the `LLMVisionCard`. The card binds its enable toggle directly to
/// `StoreConfiguration.visionEnabled` (persisted), so the state survives
/// tab switches and app restarts. The card itself owns its model-fetch
/// loop so it can gate fetches on the override fields.
struct VisionSettingsView: View {
    @Environment(StoreConfiguration.self) var config
    @Environment(NTMSOrchestrator.self) var store

    /// Per-vision-server bearer token. `LLMTokenField` (inside
    /// `LLMEndpointEditor`) owns the load/save lifecycle keyed by the live
    /// vision URL — when the vision URL is empty the field lookup falls back
    /// to the main LLM URL via inheritance handled at the resolver layer.
    @State private var apiToken: String = ""

    var body: some View {
        @Bindable var config = config

        ScrollView {
            VStack(spacing: Spacing.small) {
                LLMVisionCard(
                    config: config,
                    apiToken: $apiToken,
                    onTokenSaveError: { error in
                        store.lastErrorMessage = "Could not save API token: \(error.localizedDescription)"
                    },
                    onTokenLoadError: { error in
                        store.lastErrorMessage = "Could not read saved API token: \(error.localizedDescription)"
                    }
                )
            }
            .padding(Spacing.medium)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Colors.surfacePrimary)
        // NOTE: the vision-model switch hook lives in MainLayoutView — see the
        // comment there for why it can't live in this (not always mounted) view.
    }
}

#Preview {
    @Previewable @State var previewDefaults: UserDefaults = {
        let suiteName = "com.nanoteams.preview.vision"
        let storage = UserDefaults(suiteName: suiteName) ?? UserDefaults()
        storage.removePersistentDomain(forName: suiteName)
        return storage
    }()
    @Previewable @State var store = PreviewStore.make()
    @Previewable @State var config = PreviewStore.configuration([
        StoreConfiguration.Keys.llmProvider: LLMProvider.splash.rawValue,
        StoreConfiguration.Keys.llmBaseURL: "http://127.0.0.1:8000",
        StoreConfiguration.Keys.llmModel: PreviewStore.servedSplashModel.suggestedName,
        StoreConfiguration.Keys.visionEnabled: true,
    ])
    @Previewable @State var catalog = PreviewStore.catalog(serving: PreviewStore.servedSplashModel)
    VisionSettingsView()
        .defaultAppStorage(previewDefaults)
        .environment(store)
        .environment(config)
        .environment(catalog)
        .fontDesign(.monospaced)
        .background(Colors.surfacePrimary)
}
