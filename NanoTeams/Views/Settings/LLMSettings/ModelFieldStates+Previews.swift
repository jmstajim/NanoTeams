import SwiftUI

// The states the Splash wave added to the model fields of Settings, each on its own canvas at the
// width it ships at: the Settings detail is 669 pt at the window's minimum (900 − 231 sidebar), and
// its cards sit in 24 pt of padding.
//
// - "kept newer setting" — the line a slot shows while it keeps a setting a newer build wrote with
//   a provider this one does not know (`UnreadableSettingNoticeRow`, DEBTS D-B41), from an in-memory
//   store seeded with such a provider;
// - "not as Splash" — Test Connection's answer when another server answers on Splash's address.

/// A slot as a newer build stored it: a provider this build does not know.
// periphery:ignore - used in #Preview macros
private let modelFieldPreviewNewerProvider = "mlx-server"

/// An override as a newer build stores it — decoded, so the canvas shows what storage keeps.
// periphery:ignore - used in #Preview macros
private let modelFieldPreviewKeptOverride: LLMOverride? = try? JSONDecoder().decode(
    LLMOverride.self,
    from: Data(#"{"provider":"mlx-server","baseURLString":"http://127.0.0.1:8080","modelName":"m"}"#.utf8))

// MARK: - Settings → LLM, Server card

#Preview("Server — kept newer setting") {
    @Previewable @State var configuration = PreviewStore.configuration([
        StoreConfiguration.Keys.llmProvider: modelFieldPreviewNewerProvider,
        StoreConfiguration.Keys.llmBaseURL: "http://127.0.0.1:8080",
        StoreConfiguration.Keys.llmModel: "m",
    ])
    @Previewable @State var catalog = PreviewStore.catalog()
    ScrollView {
        LLMServerConfigCard(
            config: configuration, apiToken: .constant(""),
            connectionStatus: .idle, statusMessage: "",
            availableModels: [], isFetchingModels: false, modelFetchError: nil,
            onTestConnection: {}, onRefreshModels: {})
            .padding(Spacing.xl)
    }
    .environment(catalog)
    .frame(width: 669, height: 520)
    .background(Colors.surfacePrimary)
}

/// Another server answers on Splash's address (LM Studio or Ollama serve `/v1/models` too).
#Preview("Server — a server answered, but not as Splash") {
    @Previewable @State var configuration = PreviewStore.configuration([
        StoreConfiguration.Keys.llmProvider: LLMProvider.splash.rawValue,
        StoreConfiguration.Keys.llmBaseURL: "http://127.0.0.1:8000",
        StoreConfiguration.Keys.llmModel: PreviewStore.servedSplashModel.suggestedName,
    ])
    @Previewable @State var catalog = PreviewStore.catalog()
    ScrollView {
        LLMServerConfigCard(
            config: configuration, apiToken: .constant(""),
            connectionStatus: .failure,
            statusMessage: LLMProvider.splash.notThisServerMessage(baseURL: "http://127.0.0.1:8000"),
            availableModels: [], isFetchingModels: false, modelFetchError: nil,
            onTestConnection: {}, onRefreshModels: {})
            .padding(Spacing.xl)
    }
    .environment(catalog)
    .frame(width: 669, height: 520)
    .background(Colors.surfacePrimary)
}

// MARK: - Vision

#Preview("Vision — kept newer setting") {
    @Previewable @State var configuration = PreviewStore.configuration([
        StoreConfiguration.Keys.visionProvider: modelFieldPreviewNewerProvider,
        StoreConfiguration.Keys.visionBaseURL: "http://127.0.0.1:8080",
        StoreConfiguration.Keys.visionModelName: "m",
    ])
    @Previewable @State var catalog = PreviewStore.catalog()
    ScrollView {
        LLMVisionCard(config: configuration, apiToken: .constant(""))
            .padding(Spacing.xl)
    }
    .environment(catalog)
    .frame(width: 669, height: 400)
    .background(Colors.surfacePrimary)
}

// MARK: - Override slots (team generation, the judges)

#Preview("Override — kept newer setting") {
    @Previewable @State var configuration: StoreConfiguration = {
        let configuration = PreviewStore.configuration()
        configuration.mcpJudgeLLMOverride = modelFieldPreviewKeptOverride
        return configuration
    }()
    @Previewable @State var catalog = PreviewStore.catalog()
    ScrollView {
        MCPAutoJudgeModelCard(config: configuration)
            .padding(Spacing.xl)
    }
    .environment(catalog)
    .frame(width: 669, height: 420)
    .background(Colors.surfacePrimary)
}
