import Foundation

/// Centralized UserDefaults keys.
/// New keys use the `NanoTeams.<area>.<name>.v1` convention. Legacy keys below
/// (without the prefix/suffix) were introduced before the convention and are
/// kept verbatim so existing installs keep reading their stored values.
nonisolated enum UserDefaultsKeys {
    static let llmBaseURL = "NanoTeams.llm.baseURL.v1"
    static let llmModel = "NanoTeams.llm.model.v1"
    static let debugModeEnabled = "NanoTeams.ui.debugModeEnabled.v1"
    static let maxLLMRetries = "NanoTeams.llm.maxRetries.v1"
    /// Whether a step compacts its own conversation when it crosses the budget below.
    static let autoCompactEnabled = "NanoTeams.llm.autoCompactEnabled.v1"
    /// Share of the model's context window one step may occupy, as a percentage.
    static let autoCompactBudgetPercent = "NanoTeams.llm.autoCompactBudgetPercent.v1"
    /// How many measured samples one benchmark run takes, on top of its warm-up.
    static let benchmarkRepeats = "NanoTeams.benchmark.repeats.v1"
    /// The benchmark screen's OWN provider/endpoint/model, deliberately separate from the
    /// app's active LLM settings.
    static let benchmarkTarget = "NanoTeams.benchmark.target.v1"
    /// Providers the user has switched off for the sweep, as raw values.
    ///
    /// Persisted because switching one off is a SAFETY statement — "measure what you like, but do
    /// not unload my Ollama" — and a safety statement that evaporates on relaunch silently re-arms
    /// the thing it was made about.
    static let benchmarkExcludedProviders = "NanoTeams.benchmark.excludedProviders.v1"
    /// The address the person accepted for each provider's row on the benchmark sweep ("Use this
    /// address"), as `[provider raw value: URL]` — the sweep's own memory, apart from Settings →
    /// LLM's per-provider endpoint memory.
    static let benchmarkSweepEndpoints = "NanoTeams.benchmark.sweepEndpoints.v1"
    static let llmRequestTimeoutSeconds = "NanoTeams.llm.requestTimeoutSeconds.v1"
    /// Auto / Native / Prompt-taught — how tools reach the model (`ToolCallingPreference`).
    static let toolCallingPreference = "NanoTeams.llm.toolCallingPreference.v1"
    static let ollamaKeepAliveSeconds = "NanoTeams.llm.ollamaKeepAliveSeconds.v1"
    static let lastOpenedWorkFolderPath = "LastOpenedProjectPath"
    static let appAppearance = "appAppearance"
    /// Selected dark-mode theme — one of `Theme.allCases.rawValue`. Applied only
    /// when the effective color scheme resolves to dark; light always uses the
    /// shared paper palette regardless of this value.
    static let activeTheme = "NanoTeams.ui.activeTheme.v1"
    /// Whether the `NTMSLoader` spinner fires its decorative glitch bursts
    /// (character scramble + RGB-split + jitter). `false` keeps the spinner
    /// rotating but suppresses the glitch flourish. Default on (absent ⇒ on).
    static let spinnerGlitchEnabled = "NanoTeams.ui.spinnerGlitchEnabled.v1"
    static let selectedSettingsTab = "selectedSettingsTab"
    static let timelineClearedUpToDate = "NanoTeams.ui.timelineClearedUpToDate.v1"
    static let visionEnabled = "NanoTeams.vision.enabled.v1"
    static let visionModelName = "NanoTeams.vision.model.v1"
    static let visionBaseURL = "NanoTeams.vision.baseURL.v1"
    static let visionProvider = "NanoTeams.vision.provider.v1"
    static let llmProviderEndpoints = "NanoTeams.llm.providerEndpoints.v1"
    /// The side keys of the settings that name an LLM provider: where a value naming a provider
    /// NanoTeams 2.0.0 does not know is stored, beside the key 2.0.0 reads, which keeps 2.0.0's own
    /// value (`OlderReleaseSlotStorage`, DEBTS Q-20). One per slot; each holds what its slot's
    /// shared key would — the global and Vision slots as one JSON object, the overrides and the
    /// benchmark target as their own JSON, the sweep exclusions as provider raw values.
    static let llmNewerProviderSlot = "NanoTeams.llm.newerProviderSlot.v1"
    static let visionNewerProviderSlot = "NanoTeams.vision.newerProviderSlot.v1"
    static let benchmarkTargetNewerProvider = "NanoTeams.benchmark.target.newerProvider.v1"
    static let benchmarkExcludedNewerProviders = "NanoTeams.benchmark.excludedNewerProviders.v1"
    static let teamGenLLMOverrideNewerProvider = "NanoTeams.teamgen.llmOverride.newerProvider.v1"
    static let bashJudgeLLMOverrideNewerProvider = "NanoTeams.bash.judgeLLMOverride.newerProvider.v1"
    static let computerUseJudgeLLMOverrideNewerProvider = "NanoTeams.computerUse.judgeLLMOverride.newerProvider.v1"
    static let mcpJudgeLLMOverrideNewerProvider = "NanoTeams.mcp.judgeLLMOverride.newerProvider.v1"
    static let macOSJudgeLLMOverrideNewerProvider = "NanoTeams.macOSIntegrations.judgeLLMOverride.newerProvider.v1"
    static let quickCapturePanelFrame = "NanoTeams.QuickCapturePanel"
    /// Persisted Watchtower inbox dismissals, as `"<workFolderUUID>:<WatchtowerDismissKey.storageKey>"`.
    /// Namespaced by work folder for the same reason as `seenSupervisorInputKeys`:
    /// task IDs are per-folder sequential `Int`s, so a global set let one folder's
    /// dismissals suppress another folder's banners.
    ///
    /// `.v2` because the entry format changed — `.v1` held bare, task-less
    /// `WatchtowerNotificationType.dismissID` strings that cannot be attributed to a
    /// task and therefore could never be expired. `StoreConfiguration` removes the
    /// old key once at init rather than leaving it as permanent garbage.
    static let dismissedNotificationIDs = "NanoTeams.ui.dismissedNotificationKeys.v2"
    /// Read once at init, only to delete it. See `dismissedNotificationIDs`.
    static let legacyDismissedNotificationIDsV1 = "NanoTeams.ui.dismissedNotificationIDs.v1"
    static let dismissedFeatureTipIDs = "NanoTeams.ui.dismissedFeatureTipIDs.v1"
    /// Persisted sidebar "read" markers for chat tasks awaiting Supervisor input.
    /// Stored as `Set<String>` of `"<workFolderUUID>:<taskID>"`. Namespacing by
    /// work folder is required because task IDs are per-folder sequential `Int`s
    /// starting at 1 — without it, opening a different folder would mis-attribute
    /// seen state to unrelated tasks.
    static let seenSupervisorInputKeys = "NanoTeams.ui.seenSupervisorInputKeys.v1"
    static let graphPanelVisible = "NanoTeams.ui.graphPanelVisible.v1"
    static let watchtowerAutovisorExpanded = "NanoTeams.ui.watchtowerAutovisorExpanded.v1"
    static let watchtowerSetupExpanded = "NanoTeams.ui.watchtowerSetupExpanded.v1"
    static let watchtowerTimelineExpanded = "NanoTeams.ui.watchtowerTimelineExpanded.v1"
    static let quickCaptureKeepOpenInChat = "NanoTeams.ui.quickCaptureKeepOpenInChat.v1"
    static let quickCaptureSelectedTarget = "NanoTeams.ui.quickCaptureSelectedTarget.v1"
    static let enterSendsMessage = "NanoTeams.ui.enterSendsMessage.v1"
    static let loggingEnabled = "NanoTeams.debug.loggingEnabled.v1"
    static let sidebarTaskFilter = "NanoTeams.ui.sidebarTaskFilter.v1"
    static let quickCaptureEmbedFiles = "NanoTeams.ui.quickCaptureEmbedFiles.v1"
    static let teamGenLLMOverride = "NanoTeams.teamgen.llmOverride.v1"
    static let chatModelLedger = "NanoTeams.llm.chatModelLedger.v1"
    static let teamGenSystemPrompt = "NanoTeams.teamgen.systemPrompt.v1"
    static let teamGenForcedSupervisorMode = "NanoTeams.teamgen.forcedSupervisorMode.v1"
    static let teamGenForcedAcceptanceMode = "NanoTeams.teamgen.forcedAcceptanceMode.v1"
    static let lastAppUpdateCheckAt = "NanoTeams.appUpdate.lastCheckAt.v1"
    static let skippedAppUpdateTags = "NanoTeams.appUpdate.skippedTags.v1"
    static let cachedAppUpdateRelease = "NanoTeams.appUpdate.cachedRelease.v1"
    static let appUpdateCheckInterval = "NanoTeams.appUpdate.checkInterval.v1"
    /// Locale identifiers the user opted into for dictation (array of strings).
    /// Empty = no dictation language selected; the mic button routes the user
    /// to Settings → Dictation. There is no `preferredLanguages` fallback.
    static let dictationLocales = "NanoTeams.dictation.locales.v1"
    static let exploratorySearchEnabled = "NanoTeams.search.exploratorySearchEnabled.v1"
    static let exploratorySearchEmbeddingConfig = "NanoTeams.search.exploratorySearchEmbeddingConfig.v1"
    static let exploratorySearchPerTokenThreshold = "NanoTeams.search.exploratorySearchPerTokenThreshold.v1"
    static let exploratorySearchPhraseThreshold = "NanoTeams.search.exploratorySearchPhraseThreshold.v1"
    static let searchIndexWatcherDebounceSeconds = "NanoTeams.search.watcherDebounceSeconds.v1"
    static let searchExploratoryByDefault = "NanoTeams.search.exploratoryByDefault.v1"
    static let readFileMaxLines = "NanoTeams.read_file.maxLines.v1"
    static let searchMaxResults = "NanoTeams.search.maxResults.v1"
    static let searchContextBefore = "NanoTeams.search.contextBefore.v1"
    static let searchContextAfter = "NanoTeams.search.contextAfter.v1"
    static let globalContext = "NanoTeams.llm.globalContext.v1"
    /// How many of a task's roles may run at once (`RoleConcurrencyMode`).
    static let roleConcurrencyMode = "NanoTeams.llm.roleConcurrencyMode.v1"
    // Bash (shell command execution) policy.
    static let bashMode = "NanoTeams.bash.mode.v1"
    static let bashJudgeEnabled = "NanoTeams.bash.judgeEnabled.v1"
    static let bashRestrictionLevel = "NanoTeams.bash.restrictionLevel.v1"
    static let bashAllowRules = "NanoTeams.bash.allowRules.v1"
    static let bashAskRules = "NanoTeams.bash.askRules.v1"
    static let bashDenyRules = "NanoTeams.bash.denyRules.v1"
    static let bashSandboxEnabled = "NanoTeams.bash.sandboxEnabled.v1"
    static let bashSandboxPermissions = "NanoTeams.bash.sandboxPermissions.v1"
    static let bashAllowUnsandboxedFallback = "NanoTeams.bash.allowUnsandboxedFallback.v1"
    /// Legacy plain judge-model key; migrated into `bashJudgeLLMOverride` on read.
    static let bashJudgeModel = "NanoTeams.bash.judgeModel.v1"
    static let bashJudgeLLMOverride = "NanoTeams.bash.judgeLLMOverride.v1"
    // Computer Use (screen control) policy. Declared here (not as inline literals) so the
    // token-leak guard's `UserDefaultsKeys` scan covers them, matching every other setting.
    static let computerUseMode = "NanoTeams.computerUse.mode.v1"
    static let computerUseJudgeEnabled = "NanoTeams.computerUse.judgeEnabled.v1"
    static let computerUseRestrictionLevel = "NanoTeams.computerUse.restrictionLevel.v1"
    static let computerUseTargetAppAllowlist = "NanoTeams.computerUse.targetAppAllowlist.v1"
    static let computerUseBlockedTypingPatterns = "NanoTeams.computerUse.blockedTypingPatterns.v1"
    static let computerUseBlockedKeyCombos = "NanoTeams.computerUse.blockedKeyCombos.v1"
    static let computerUseRaiseTargetWindowBeforeClick = "NanoTeams.computerUse.raiseTargetWindow.v1"
    static let computerUseGateFirstCaptureOnly = "NanoTeams.computerUse.gateFirstCapture.v1"
    static let computerUseJudgeLLMOverride = "NanoTeams.computerUse.judgeLLMOverride.v1"
    // MCP Auto-mode judge override (model + endpoint URL; bearer token lives in Keychain by URL).
    static let mcpJudgeLLMOverride = "NanoTeams.mcp.judgeLLMOverride.v1"
    // Native macOS integrations policy (Autovisor only; judge override uses its own Q-20 slot).
    static let macOSIntegrationsPolicy = "NanoTeams.macOSIntegrations.policy.v1"
    static let macOSJudgeLLMOverride = "NanoTeams.macOSIntegrations.judgeLLMOverride.v1"
    // External Agents server settings (agent tokens live in Keychain + Application Support).
    // Spelled with the tab's pre-2026-11-08 name, Agent Access: a stored name is not renamed,
    // or every install would read its switch as off and its port as the default.
    static let externalAgentsEnabled = "NanoTeams.agentAccess.enabled.v1"
    static let externalAgentsPort = "NanoTeams.agentAccess.port.v1"
    // Which beta features the person has acknowledged (`BetaFeature.rawValue`). One key, because
    // the set grows as features are marked beta and shrinks as they stop being so.
    static let acknowledgedBetaFeatures = "NanoTeams.beta.acknowledgedFeatures.v1"
}
