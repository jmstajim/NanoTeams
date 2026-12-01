import SwiftUI

// The states the Splash wave added to the model fields of Settings, each on its own canvas at the
// width it ships at: the Settings detail is 669 pt at the window's minimum (900 − 231 sidebar), and
// its cards sit in 24 pt of padding.
//
// - "serves another model" — the served-model row (`ServedModelMismatchRow`, DEBTS D-B43), fed by a
//   catalog whose server answers `PreviewStore.servedSplashModel`;
// - "kept newer setting" — the line a slot shows while it keeps a setting a newer build wrote with
//   a provider this one does not know (`UnreadableSettingNoticeRow`, DEBTS D-B41), from an in-memory
//   store seeded with such a provider;
// - "not as Splash" — Test Connection's answer when another server answers on Splash's address.

private typealias Keys = StoreConfiguration.Keys

/// The settings a person on Splash had before restarting it with another model.
// periphery:ignore - used in #Preview macros
@MainActor
private func modelFieldPreviewSplashConfiguration(_ extra: [String: Any] = [:]) -> StoreConfiguration {
    PreviewStore.configuration([
        Keys.llmProvider: LLMProvider.splash.rawValue,
        Keys.llmBaseURL: "http://127.0.0.1:8000",
        Keys.llmModel: "prism-ml/Ternary-Bonsai-2-27B-gguf:PQ2_0",
    ].merging(extra) { _, new in new })
}

/// A slot as a newer build stored it: a provider this build does not know.
// periphery:ignore - used in #Preview macros
private let modelFieldPreviewNewerProvider = "mlx-server"

/// An override as a newer build stores it — decoded, so the canvas shows what storage keeps.
// periphery:ignore - used in #Preview macros
private let modelFieldPreviewKeptOverride: LLMOverride? = try? JSONDecoder().decode(
    LLMOverride.self,
    from: Data(#"{"provider":"mlx-server","baseURLString":"http://127.0.0.1:8080","modelName":"m"}"#.utf8))

// MARK: - Settings → LLM, Server card

#Preview("Server — Splash serves another model") {
    @Previewable @State var configuration = modelFieldPreviewSplashConfiguration()
    @Previewable @State var catalog = PreviewStore.catalog(serving: PreviewStore.servedSplashModel)
    ScrollView {
        LLMServerConfigCard(
            config: configuration, apiToken: .constant(""),
            connectionStatus: .success, statusMessage: "Connected to Splash",
            availableModels: ["unsloth/Qwen3.6-35B-A3B-GGUF:UD-Q4_K_M"],
            isFetchingModels: false, modelFetchError: nil,
            onTestConnection: {}, onRefreshModels: {})
            .padding(Spacing.xl)
    }
    .environment(catalog)
    .task { await catalog.loadServedModel(url: configuration.llmBaseURLString, provider: .splash) }
    .frame(width: 669, height: 520)
    .background(Colors.surfacePrimary)
}

#Preview("Server — kept newer setting") {
    @Previewable @State var configuration = PreviewStore.configuration([
        Keys.llmProvider: modelFieldPreviewNewerProvider,
        Keys.llmBaseURL: "http://127.0.0.1:8080",
        Keys.llmModel: "m",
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
    @Previewable @State var configuration = modelFieldPreviewSplashConfiguration()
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

#Preview("Vision — Splash serves another model") {
    @Previewable @State var configuration = modelFieldPreviewSplashConfiguration([
        Keys.visionEnabled: true,
        Keys.visionModelName: "prism-ml/Ternary-Bonsai-2-27B-gguf:PQ2_0",
    ])
    @Previewable @State var catalog = PreviewStore.catalog(serving: PreviewStore.servedSplashModel)
    ScrollView {
        LLMVisionCard(config: configuration, apiToken: .constant(""))
            .padding(Spacing.xl)
    }
    .environment(catalog)
    .frame(width: 669, height: 480)
    .background(Colors.surfacePrimary)
}

#Preview("Vision — kept newer setting") {
    @Previewable @State var configuration = PreviewStore.configuration([
        Keys.visionProvider: modelFieldPreviewNewerProvider,
        Keys.visionBaseURL: "http://127.0.0.1:8080",
        Keys.visionModelName: "m",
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

/// Team generation on its own Splash, naming a model the server no longer serves.
#Preview("Team generation override — Splash serves another model") {
    @Previewable @State var configuration: StoreConfiguration = {
        let configuration = modelFieldPreviewSplashConfiguration()
        configuration.teamGenLLMOverride = LLMOverride(
            baseURLString: "http://127.0.0.1:8000", modelName: "org/old-model:Q4", provider: .splash)
        return configuration
    }()
    @Previewable @State var catalog = PreviewStore.catalog(serving: PreviewStore.servedSplashModel)
    ScrollView {
        GenerateTeamLLMOverrideCard(config: configuration)
            .padding(Spacing.xl)
    }
    .environment(catalog)
    .frame(width: 669, height: 420)
    .background(Colors.surfacePrimary)
}

/// A judge names its own model: the row speaks for it. (A judge that names none inherits the
/// calling role's model, which this screen cannot know — no row; `LLMOverrideInheritance`.)
#Preview("Command judge override — Splash serves another model") {
    @Previewable @State var configuration: StoreConfiguration = {
        let configuration = modelFieldPreviewSplashConfiguration()
        configuration.bashJudgeLLMOverride = LLMOverride(modelName: "org/old-judge:Q4")
        return configuration
    }()
    @Previewable @State var catalog = PreviewStore.catalog(serving: PreviewStore.servedSplashModel)
    ScrollView {
        SettingsCard(header: "Judge model override") {
            LLMOverrideEditor(
                config: configuration, keyPath: \.bashJudgeLLMOverride, inheritance: .callingRole)
        }
        .padding(Spacing.xl)
    }
    .environment(catalog)
    .frame(width: 669, height: 400)
    .background(Colors.surfacePrimary)
}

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
