import SwiftUI

// MARK: - LLM Tab

/// Per-role LLM override tab. Reads the model list from the shared
/// `ModelCatalog`, so opening the editor on the same server as the
/// global LLM card is a cache hit.
///
/// All fields are always visible. Empty fields fall back to the global
/// LLM config — placeholders surface the live default (URL / model
/// name) so the user sees what would be used. The role's stored
/// `llmOverride` is computed at save time from whatever the user typed:
/// non-empty fields → non-nil override, all empty → nil.
struct RoleEditorLLMTab: View {
    @Environment(StoreConfiguration.self) private var config
    @Environment(ModelCatalog.self) private var modelCatalog
    @Binding var editorState: RoleEditorState
    let llmProvider: LLMProvider
    /// Optional callback so the parent role-editor sheet can surface Keychain
    /// write failures via the app-wide error banner.
    var onTokenSaveError: ((Error) -> Void)? = nil
    /// Optional callback for Keychain READ failures (locked, ACL denied,
    /// corrupt entry).
    var onTokenLoadError: ((Error) -> Void)? = nil

    @State private var apiToken: String = ""

    private var inheritedURLPrompt: String {
        let global = config.llmBaseURLString.trimmingCharacters(in: .whitespaces)
        return global.isEmpty ? effectiveFetchProvider.defaultBaseURL : global
    }

    private var emptyModelLabel: String {
        let global = config.llmModelName.trimmingCharacters(in: .whitespacesAndNewlines)
        return global.isEmpty ? "Use global model" : "Use global: \(global)"
    }

    /// URL the picker reads from — override URL when typed, otherwise the
    /// global LLM URL (matches the runtime fallback in
    /// `buildEffectiveConfig`).
    private var effectiveFetchURL: String {
        let custom = editorState.llmBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if !custom.isEmpty { return custom }
        return config.llmBaseURLString.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Provider for the model-list fetch — the override's provider when set
    /// (matches `buildEffectiveConfig` resolution), else the global one.
    private var effectiveFetchProvider: LLMProvider {
        editorState.llmProviderOverride ?? llmProvider
    }

    private var overrideModelSlot: ModelFieldTarget? {
        editorState.overrideModelSlot(
            globalProvider: llmProvider,
            globalBaseURL: config.llmBaseURLString.trimmingCharacters(in: .whitespacesAndNewlines),
            globalModel: config.llmModelName)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Spacing.l) {
                // A newer build's override kept on this role: said before the first change
                // replaces it (`RoleEditorState.draftLLMOverride`).
                UnreadableSettingNoticeRow(keptProvider: editorState.draftLLMOverride?.unreadable?.provider)

                LLMProviderOverridePicker(selection: $editorState.llmProviderOverride)

                LLMEndpointEditor(
                    baseURL: $editorState.llmBaseURL,
                    modelName: $editorState.llmModelName,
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

                // The model the override's server CHOSE, when it is not the one this role sends.
                // Only for a role that HAS an override: without one it runs on Settings → LLM,
                // whose own row covers it (`overrideModelSlot` is then nil). The row is a leaf
                // observing the status monitor, and the reading `loadModelField` asked for when
                // the override's server is another one.
                ServedModelMismatchRow(
                    target: overrideModelSlot,
                    onUse: { notice in notice.apply(to: &editorState.llmModelName) })

                Text("Override the global LLM settings for this specific role. Empty fields fall back to the global configuration.")
                    .font(Typography.caption)
                    .foregroundStyle(Colors.textTertiary)
            }
            .padding(Spacing.l)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Colors.surfacePrimary)
        .task {
            // First-appear load only. URL edits don't re-trigger — the URL
            // field's onCommit fires the load when the user actually
            // commits a new URL (Enter or focus loss). Refresh button
            // forces a re-fetch. Each also asks a server that chooses its
            // model what it serves now, for the row above.
            await modelCatalog.loadModelField(url: effectiveFetchURL, provider: effectiveFetchProvider)
        }
    }
}

#Preview("LLM Override") {
    @Previewable @State var editorState: RoleEditorState = {
        var s = RoleEditorState()
        s.llmBaseURL = "http://127.0.0.1:1234"
        s.llmModelName = "qwen2.5-coder-32b"
        return s
    }()

    @Previewable @State var config = StoreConfiguration()
    @Previewable @State var catalog = PreviewStore.catalog()

    RoleEditorLLMTab(
        editorState: $editorState,
        llmProvider: .lmStudio
    )
    .environment(config)
    .environment(catalog)
    .frame(width: 500)
    .fixedSize(horizontal: false, vertical: true)
    .background(Colors.surfacePrimary)
}

/// The role on its own Splash, naming a model the server no longer serves — the served-model row
/// offers the one it does. 680 pt: the role editor's LLM tab at the sheet's minimum width.
#Preview("LLM Override — Splash serves another model") {
    @Previewable @State var editorState: RoleEditorState = {
        var s = RoleEditorState()
        s.llmProviderOverride = .splash
        s.llmBaseURL = "http://127.0.0.1:8000"
        s.llmModelName = "prism-ml/Ternary-Bonsai-2-27B-gguf:PQ2_0"
        return s
    }()
    @Previewable @State var config = PreviewStore.configuration()
    @Previewable @State var catalog = PreviewStore.catalog(serving: PreviewStore.servedSplashModel)

    RoleEditorLLMTab(editorState: $editorState, llmProvider: .lmStudio)
        .environment(config)
        .environment(catalog)
        .frame(width: 720, height: 420)
        .background(Colors.surfacePrimary)
}

/// The role's override as a newer build stored it, with a provider this one does not know: the
/// drafts load empty, and the line says what a change here replaces.
#Preview("LLM Override — kept newer setting") {
    @Previewable @State var editorState: RoleEditorState = {
        var role = TeamRoleDefinition(
            id: "r", name: "Engineer", prompt: "", toolIDs: [],
            usePlanningPhase: false, dependencies: RoleDependencies())
        role.llmOverride = try? JSONDecoder().decode(
            LLMOverride.self,
            from: Data(#"{"provider":"mlx-server","baseURLString":"http://127.0.0.1:8080","modelName":"m"}"#.utf8))
        return RoleEditorState.loaded(from: role)
    }()
    @Previewable @State var config = PreviewStore.configuration()
    @Previewable @State var catalog = PreviewStore.catalog()

    RoleEditorLLMTab(editorState: $editorState, llmProvider: .lmStudio)
        .environment(config)
        .environment(catalog)
        .frame(width: 720, height: 420)
        .background(Colors.surfacePrimary)
}
