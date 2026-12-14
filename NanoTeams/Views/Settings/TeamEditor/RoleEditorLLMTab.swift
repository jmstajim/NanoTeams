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
        LLMOverrideEditor.emptyModelLabel(
            effectiveProvider: effectiveFetchProvider,
            effectiveURL: effectiveFetchURL,
            globalProvider: llmProvider,
            globalURL: config.llmBaseURLString,
            globalModel: config.llmModelName,
            availableModels: modelCatalog.models(for: effectiveFetchURL, provider: effectiveFetchProvider))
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

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Spacing.s) {
                HStack(spacing: Spacing.xs) {
                    MonoLabel(text: "LLM Override")
                    InfoTip(
                        "Override the global LLM settings for this specific role. Empty fields fall back to the global configuration.",
                        accessibilityLabel: "About role LLM override"
                    )
                    Spacer(minLength: 0)
                }
                .infoTipHoverScope()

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
            .padding(Spacing.m)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Colors.surfacePrimary)
        .task {
            // Passive first-appear load only: must NOT mutate `editorState.llmModelName` here,
            // otherwise merely opening a role and pressing Cancel triggers the unsaved-changes
            // dialog (and runtime resolves Splash's served model automatically anyway).
            await modelCatalog.loadIfNeeded(url: effectiveFetchURL, provider: effectiveFetchProvider)
        }
        .onChange(of: editorState.llmProviderOverride) { _, _ in
            Task { await syncModels(refresh: false) }
        }
    }

    private func syncModels(refresh: Bool) async {
        let url = effectiveFetchURL
        let provider = effectiveFetchProvider
        let served = refresh
            ? await modelCatalog.refreshModelField(url: url, provider: provider)
            : await modelCatalog.loadModelField(url: url, provider: provider)
        guard let served else { return }
        config.adoptServedModel(served, baseURL: url, provider: provider)
        editorState.adoptServedModel(
            served,
            baseURL: url,
            provider: provider,
            globalProvider: llmProvider,
            globalBaseURL: config.llmBaseURLString,
            globalModel: config.llmModelName)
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
