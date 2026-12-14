import Foundation

// UserDefaults persistence-key registry for StoreConfiguration. A distinct
// concern from the live observable settings + their mutators (which stay
// co-located in the main type per Information Expert).
extension StoreConfiguration {

    enum Keys {
        static let llmProvider = "llmProvider"
        static let llmBaseURL = UserDefaultsKeys.llmBaseURL
        static let llmModel = UserDefaultsKeys.llmModel
        static let debugModeEnabled = UserDefaultsKeys.debugModeEnabled
        static let maxLLMRetries = UserDefaultsKeys.maxLLMRetries
        static let toolCallingPreference = UserDefaultsKeys.toolCallingPreference
        static let autoCompactEnabled = UserDefaultsKeys.autoCompactEnabled
        static let autoCompactBudgetPercent = UserDefaultsKeys.autoCompactBudgetPercent
        static let benchmarkRepeats = UserDefaultsKeys.benchmarkRepeats
        static let benchmarkTarget = UserDefaultsKeys.benchmarkTarget
        static let benchmarkExcludedProviders = UserDefaultsKeys.benchmarkExcludedProviders
        static let benchmarkSweepEndpoints = UserDefaultsKeys.benchmarkSweepEndpoints
        static let llmRequestTimeoutSeconds = UserDefaultsKeys.llmRequestTimeoutSeconds
        static let ollamaKeepAliveSeconds = UserDefaultsKeys.ollamaKeepAliveSeconds
        static let timelineClearedUpToDate = UserDefaultsKeys.timelineClearedUpToDate
        static let visionEnabled = UserDefaultsKeys.visionEnabled
        static let visionModelName = UserDefaultsKeys.visionModelName
        static let visionBaseURL = UserDefaultsKeys.visionBaseURL
        static let visionProvider = UserDefaultsKeys.visionProvider
        static let llmProviderEndpoints = UserDefaultsKeys.llmProviderEndpoints
        static let dismissedNotificationIDs = UserDefaultsKeys.dismissedNotificationIDs
        static let legacyDismissedNotificationIDsV1 = UserDefaultsKeys.legacyDismissedNotificationIDsV1
        static let dismissedFeatureTipIDs = UserDefaultsKeys.dismissedFeatureTipIDs
        static let seenSupervisorInputKeys = UserDefaultsKeys.seenSupervisorInputKeys
        static let enterSendsMessage = UserDefaultsKeys.enterSendsMessage
        static let embedFilesInPrompt = UserDefaultsKeys.quickCaptureEmbedFiles
        static let loggingEnabled = UserDefaultsKeys.loggingEnabled
        static let sidebarTaskFilter = UserDefaultsKeys.sidebarTaskFilter
        static let teamGenLLMOverride = UserDefaultsKeys.teamGenLLMOverride
        static let chatModelLedger = UserDefaultsKeys.chatModelLedger
        static let teamGenSystemPrompt = UserDefaultsKeys.teamGenSystemPrompt
        static let teamGenForcedSupervisorMode = UserDefaultsKeys.teamGenForcedSupervisorMode
        static let teamGenForcedAcceptanceMode = UserDefaultsKeys.teamGenForcedAcceptanceMode
        static let lastAppUpdateCheckAt = UserDefaultsKeys.lastAppUpdateCheckAt
        static let skippedAppUpdateTags = UserDefaultsKeys.skippedAppUpdateTags
        static let cachedAppUpdateRelease = UserDefaultsKeys.cachedAppUpdateRelease
        static let appUpdateCheckInterval = UserDefaultsKeys.appUpdateCheckInterval
        static let dictationLocales = UserDefaultsKeys.dictationLocales
        static let exploratorySearchEnabled = UserDefaultsKeys.exploratorySearchEnabled
        static let exploratorySearchEmbeddingConfig = UserDefaultsKeys.exploratorySearchEmbeddingConfig
        static let exploratorySearchPerTokenThreshold = UserDefaultsKeys.exploratorySearchPerTokenThreshold
        static let exploratorySearchPhraseThreshold = UserDefaultsKeys.exploratorySearchPhraseThreshold
        static let searchExploratoryByDefault = UserDefaultsKeys.searchExploratoryByDefault
        static let readFileMaxLines = UserDefaultsKeys.readFileMaxLines
        static let searchMaxResults = UserDefaultsKeys.searchMaxResults
        static let searchIndexWatcherDebounceSeconds = UserDefaultsKeys.searchIndexWatcherDebounceSeconds
        static let searchContextBefore = UserDefaultsKeys.searchContextBefore
        static let searchContextAfter = UserDefaultsKeys.searchContextAfter
        static let globalContext = UserDefaultsKeys.globalContext
        static let roleConcurrencyMode = UserDefaultsKeys.roleConcurrencyMode
        static let bashMode = UserDefaultsKeys.bashMode
        static let bashJudgeEnabled = UserDefaultsKeys.bashJudgeEnabled
        static let bashRestrictionLevel = UserDefaultsKeys.bashRestrictionLevel
        static let bashAllowRules = UserDefaultsKeys.bashAllowRules
        static let bashAskRules = UserDefaultsKeys.bashAskRules
        static let bashDenyRules = UserDefaultsKeys.bashDenyRules
        static let bashSandboxEnabled = UserDefaultsKeys.bashSandboxEnabled
        static let bashSandboxPermissions = UserDefaultsKeys.bashSandboxPermissions
        static let bashAllowUnsandboxedFallback = UserDefaultsKeys.bashAllowUnsandboxedFallback
        static let bashJudgeModel = UserDefaultsKeys.bashJudgeModel
        static let bashJudgeLLMOverride = UserDefaultsKeys.bashJudgeLLMOverride
        static let computerUseMode = UserDefaultsKeys.computerUseMode
        static let computerUseJudgeEnabled = UserDefaultsKeys.computerUseJudgeEnabled
        static let computerUseRestrictionLevel = UserDefaultsKeys.computerUseRestrictionLevel
        static let computerUseTargetAppAllowlist = UserDefaultsKeys.computerUseTargetAppAllowlist
        static let computerUseBlockedTypingPatterns = UserDefaultsKeys.computerUseBlockedTypingPatterns
        static let computerUseBlockedKeyCombos = UserDefaultsKeys.computerUseBlockedKeyCombos
        static let computerUseRaiseTargetWindowBeforeClick = UserDefaultsKeys.computerUseRaiseTargetWindowBeforeClick
        static let computerUseGateFirstCaptureOnly = UserDefaultsKeys.computerUseGateFirstCaptureOnly
        static let computerUseJudgeLLMOverride = UserDefaultsKeys.computerUseJudgeLLMOverride
        static let mcpJudgeLLMOverride = UserDefaultsKeys.mcpJudgeLLMOverride
        static let macOSIntegrationsPolicy = UserDefaultsKeys.macOSIntegrationsPolicy
        static let macOSJudgeLLMOverride = UserDefaultsKeys.macOSJudgeLLMOverride
        static let externalAgentsEnabled = UserDefaultsKeys.externalAgentsEnabled
        static let externalAgentsPort = UserDefaultsKeys.externalAgentsPort
        static let acknowledgedBetaFeatures = UserDefaultsKeys.acknowledgedBetaFeatures
        static let llmNewerProviderSlot = UserDefaultsKeys.llmNewerProviderSlot
        static let visionNewerProviderSlot = UserDefaultsKeys.visionNewerProviderSlot
        static let benchmarkTargetNewerProvider = UserDefaultsKeys.benchmarkTargetNewerProvider
        static let benchmarkExcludedNewerProviders = UserDefaultsKeys.benchmarkExcludedNewerProviders
        static let teamGenLLMOverrideNewerProvider = UserDefaultsKeys.teamGenLLMOverrideNewerProvider
        static let bashJudgeLLMOverrideNewerProvider = UserDefaultsKeys.bashJudgeLLMOverrideNewerProvider
        static let computerUseJudgeLLMOverrideNewerProvider = UserDefaultsKeys.computerUseJudgeLLMOverrideNewerProvider
        static let mcpJudgeLLMOverrideNewerProvider = UserDefaultsKeys.mcpJudgeLLMOverrideNewerProvider
        static let macOSJudgeLLMOverrideNewerProvider = UserDefaultsKeys.macOSJudgeLLMOverrideNewerProvider
    }

    // MARK: - Slots split for NanoTeams 2.0.0 (`OlderReleaseSlotStorage`, DEBTS Q-20)

    /// Every settings slot that stores an LLM provider, with the key 2.0.0 reads and the side key
    /// beside it. Listed once, here: the reader, the writer, the reset and the port reservation
    /// all iterate these, so a slot added to one of them cannot be missed by another.
    enum Slots {
        static let global = OlderReleaseSlotStorage.ProviderSlotKeys(
            provider: Keys.llmProvider, baseURL: Keys.llmBaseURL, model: Keys.llmModel,
            side: Keys.llmNewerProviderSlot)
        static let vision = OlderReleaseSlotStorage.ProviderSlotKeys(
            provider: Keys.visionProvider, baseURL: Keys.visionBaseURL, model: Keys.visionModelName,
            side: Keys.visionNewerProviderSlot)
        static let benchmarkTarget = OlderReleaseSlotStorage.BlobSlotKeys(
            shared: Keys.benchmarkTarget, side: Keys.benchmarkTargetNewerProvider)
        static let benchmarkExclusions = OlderReleaseSlotStorage.BlobSlotKeys(
            shared: Keys.benchmarkExcludedProviders, side: Keys.benchmarkExcludedNewerProviders)
        static let teamGenOverride = OlderReleaseSlotStorage.BlobSlotKeys(
            shared: Keys.teamGenLLMOverride, side: Keys.teamGenLLMOverrideNewerProvider)
        static let bashJudgeOverride = OlderReleaseSlotStorage.BlobSlotKeys(
            shared: Keys.bashJudgeLLMOverride, side: Keys.bashJudgeLLMOverrideNewerProvider)
        static let computerUseJudgeOverride = OlderReleaseSlotStorage.BlobSlotKeys(
            shared: Keys.computerUseJudgeLLMOverride, side: Keys.computerUseJudgeLLMOverrideNewerProvider)
        static let mcpJudgeOverride = OlderReleaseSlotStorage.BlobSlotKeys(
            shared: Keys.mcpJudgeLLMOverride, side: Keys.mcpJudgeLLMOverrideNewerProvider)
        static let macOSJudgeOverride = OlderReleaseSlotStorage.BlobSlotKeys(
            shared: Keys.macOSJudgeLLMOverride, side: Keys.macOSJudgeLLMOverrideNewerProvider)

        static let providerSlots = [global, vision]
        /// The blob slots that hold one value — not the exclusion set, whose places hold members.
        static let blobSlots = [
            benchmarkTarget, teamGenOverride, bashJudgeOverride, computerUseJudgeOverride,
            mcpJudgeOverride, macOSJudgeOverride,
        ]
        static let sideKeys = providerSlots.map(\.side) + (blobSlots + [benchmarkExclusions]).map(\.side)
    }
}
