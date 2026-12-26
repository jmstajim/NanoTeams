import SwiftUI

/// Server-address card: URL input, API token, Test Connection button, status pill, model picker.
struct LLMServerConfigCard: View {
    @Bindable var config: StoreConfiguration
    @Binding var apiToken: String
    let connectionStatus: LLMConnectionStatus
    let statusMessage: String
    let availableModels: [String]
    let isFetchingModels: Bool
    let modelFetchError: String?
    var onTestConnection: () -> Void
    var onRefreshModels: () -> Void
    var onTokenSaveError: ((Error) -> Void)? = nil
    var onTokenLoadError: ((Error) -> Void)? = nil
    /// Auto-fired when the URL field loses focus or the user presses
    /// Return — same effect as clicking Test Connection but without the
    /// extra click. Wired by the parent settings view.
    var onURLCommit: (() -> Void)? = nil

    var body: some View {
        SettingsCard(
            header: "Server",
            info: "Requires a running \(config.llmProvider.displayName) server."
        ) {
            VStack(alignment: .leading, spacing: Spacing.small) {
                // A newer build's server setup kept on this slot: said before the first change —
                // to the provider, the address or the model — replaces it.
                UnreadableSettingNoticeRow(keptProvider: config.unreadableGlobalSlot?.providerRawValue)

                // Provider selection. Switching resets URL + model to the new
                // provider's defaults (StoreConfiguration.llmProvider.didSet),
                // which also drives the residency hook: the orphaned LM Studio
                // instance is reconciled away, and no explicit load is
                // attempted against a provider that manages its own residency.
                HStack(spacing: Spacing.small) {
                    Text("Provider")
                        .font(Typography.caption)
                        .foregroundStyle(Colors.textSecondary)
                    TerminalSegmentedPicker(
                        selection: $config.llmProvider,
                        options: LLMProvider.allCases.map { ($0, $0.displayName) },
                        fillsWidth: false
                    )
                    Spacer(minLength: 0)
                }

                // How tools reach the model. `Auto` asks the server whether the model was
                // trained for tool use and sends the schemas on its own `tools` field when it
                // was; the two explicit values override the report in either direction. Takes
                // effect on the next step that starts — the mode is pinned per step with its
                // transcript, so a running role never switches protocol mid-conversation.
                HStack(spacing: Spacing.small) {
                    HStack(spacing: Spacing.xs) {
                        Text("Tool calling")
                            .font(Typography.caption)
                            .foregroundStyle(Colors.textSecondary)
                        InfoTip(
                            config.toolCallingPreference.explanation,
                            accessibilityLabel: "About tool calling"
                        )
                    }
                    TerminalSegmentedPicker(
                        selection: $config.toolCallingPreference,
                        options: ToolCallingPreference.allCases.map { ($0, $0.displayName) },
                        fillsWidth: false
                    )
                    Spacer(minLength: 0)
                }
                .infoTipHoverScope()

                LLMEndpointEditor(
                    baseURL: $config.llmBaseURLString,
                    modelName: $config.llmModelName,
                    apiToken: $apiToken,
                    urlPrompt: config.llmProvider.defaultBaseURL,
                    urlDefaultValue: config.llmProvider.defaultBaseURL,
                    emptyModelLabel: "Choose a model",
                    allowsClear: !config.llmProvider.modelChosenByServer,
                    tokenInheritedHint: "Set a server address to enable the token field",
                    onTokenSaveError: onTokenSaveError,
                    onTokenLoadError: onTokenLoadError,
                    onURLCommit: onURLCommit,
                    availableModels: availableModels,
                    isFetchingModels: isFetchingModels,
                    status: nil,
                    onRefreshModels: onRefreshModels
                ) {
                    testConnectionRow
                }
            }
        }
    }

    /// When the user hasn't run Test Connection yet but the auto-fetch already
    /// failed (server unreachable on appear), surface that as a synthetic
    /// `.failure` pill in the test row — same vertical slot as a real Test
    /// Connection result. Avoids a second warning showing above the picker.
    private var effectiveStatus: LLMConnectionStatus {
        if connectionStatus == .idle, modelFetchError != nil {
            return .failure
        }
        return connectionStatus
    }

    private var effectiveMessage: String {
        if connectionStatus == .idle, let error = modelFetchError {
            return error
        }
        return statusMessage
    }

    /// The button, the pill and the result message: on one line while the message fits beside
    /// them, else the message on its own line below, at the card's full width. Inline only, the
    /// message had what the two controls left — about 40 characters a line at the Settings
    /// window's minimum width — and `lineLimit(2)` cut "A server answered at
    /// http://127.0.0.1:8000, but not as Splash. Check the address and the provider." to "…the
    /// provide…" (rendered 2026-11-30): the half that says what to do.
    private var testConnectionRow: some View {
        ViewThatFits(in: .horizontal) {
            HStack {
                testConnectionControls
                if !effectiveMessage.isEmpty {
                    testConnectionMessage.fixedSize()
                }
                Spacer(minLength: 0)
            }
            VStack(alignment: .leading, spacing: Spacing.xs) {
                HStack {
                    testConnectionControls
                    Spacer(minLength: 0)
                }
                if !effectiveMessage.isEmpty {
                    testConnectionMessage
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    @ViewBuilder
    private var testConnectionControls: some View {
        SettingsPillButton(
            title: "Test Connection",
            icon: "bolt",
            isLoading: connectionStatus == .checking,
            action: onTestConnection
        )
        .disabled(connectionStatus == .checking)

        LLMConnectionStatusPill(status: effectiveStatus)
    }

    private var testConnectionMessage: some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.xs) {
            StatusGlyph(
                glyph: effectiveStatus == .failure ? TerminalGlyph.failed : TerminalGlyph.bullet,
                color: effectiveStatus == .failure ? Colors.error : Colors.textSecondary,
                font: Typography.caption
            )
            Text(effectiveMessage)
                .font(Typography.caption)
        }
        .foregroundStyle(effectiveStatus == .failure
            ? Colors.error
            : Colors.textSecondary)
    }
}
