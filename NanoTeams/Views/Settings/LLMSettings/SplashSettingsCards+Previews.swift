import SwiftUI

// Settings → LLM's two read-only cards on a Splash server, at the Settings detail's width
// (669 pt at the window's minimum). Neither canvas reaches a server: the Downloaded Models card
// gets the store the app uses for Splash, which makes no request, and Model Details gets the
// fields `SplashClient.modelLoadDetails` builds from the listing and `/status` recorded from a
// live Splash 1.7.4 (`SplashClientSurfaceTests.recordedModels` / `status(…)`).

// periphery:ignore - used in #Preview macros
@MainActor
private func splashCardsPreviewConfiguration() -> StoreConfiguration {
    PreviewStore.configuration([
        StoreConfiguration.Keys.llmProvider: LLMProvider.splash.rawValue,
        StoreConfiguration.Keys.llmBaseURL: "http://127.0.0.1:8000",
        StoreConfiguration.Keys.llmModel: "unsloth/Qwen3.6-35B-A3B-GGUF:UD-Q4_K_M",
    ])
}

#Preview("Downloaded Models — Splash") {
    @Previewable @State var store = PreviewStore.make(downloadedModelStore: SplashDownloadedModelStore())
    @Previewable @State var configuration = splashCardsPreviewConfiguration()
    @Previewable @State var catalog = PreviewStore.catalog()
    ScrollView {
        DownloadedModelsCard()
            .padding(Spacing.xl)
    }
    .environment(store)
    .environment(configuration)
    .environment(catalog)
    .frame(width: 669, height: 260)
    .background(Colors.surfacePrimary)
}

#Preview("Model Details — a Splash model") {
    @Previewable @State var configuration = splashCardsPreviewConfiguration()
    @Previewable @State var catalog = PreviewStore.catalog(
        serving: PreviewStore.servedSplashModel,
        details: ModelLoadDetails(fields: [
            .init(label: "State", value: "Loaded"),
            .init(label: "Context length", value: "131072"),
            .init(label: "Vision", value: "Yes"),
            .init(label: "Concurrent requests", value: "4"),
        ]))
    ScrollView {
        LLMModelDetailsCard(config: configuration)
            .padding(Spacing.xl)
    }
    .environment(catalog)
    .frame(width: 669, height: 320)
    .background(Colors.surfacePrimary)
}

/// The earlier model on the same server: released weights, and named reasoning efforts.
#Preview("Model Details — a released Splash model with reasoning efforts") {
    @Previewable @State var configuration = splashCardsPreviewConfiguration()
    @Previewable @State var catalog = PreviewStore.catalog(
        serving: nil,
        details: ModelLoadDetails(fields: [
            .init(label: "State", value: "Released"),
            .init(label: "Context length", value: "131072"),
            .init(label: "Vision", value: "No"),
            .init(label: "Reasoning efforts", value: "low, medium, xhigh"),
            .init(label: "Concurrent requests", value: "4"),
        ]))
    ScrollView {
        LLMModelDetailsCard(config: configuration)
            .padding(Spacing.xl)
    }
    .environment(catalog)
    .frame(width: 669, height: 340)
    .background(Colors.surfacePrimary)
}
