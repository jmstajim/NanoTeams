import Foundation
@testable import NanoTeams

/// Configuration for headless NanoTeams runs. Loaded from a JSON file.
struct HeadlessConfig: Codable {
    // MARK: - Task

    /// Absolute path to the project folder the team will work on.
    var projectPath: String

    /// Human-readable task title.
    var taskTitle: String

    /// Supervisor task — the brief for the team.
    var supervisorTask: String

    // MARK: - LLM

    /// LLM provider, by `LLMProvider` raw value: `"lmStudio"`, `"ollama"` or `"splash"`.
    /// Omitted ⇒ `.lmStudio`.
    ///
    /// Typed rather than a raw `String?` so a typo fails at config load instead
    /// of silently degrading to LM Studio and pointing a 10-minute Ollama run at
    /// the wrong server (same reasoning as `CreateTeamTrainerConfig.provider`).
    var provider: LLMProvider?

    /// Base URL override. Omitted ⇒ the provider's default (`http://127.0.0.1:1234` for LM
    /// Studio, `:11434` for Ollama, `:8000` for Splash).
    var baseURL: String?

    /// Model name override (e.g. "openai/gpt-oss-20b"). Omitted ⇒ the provider's default
    /// model; on Splash (no fixed default), the runner queries `/v1/models` and automatically
    /// selects the currently served model (an explicit matching alias is kept verbatim).
    var model: String?

    // MARK: - Execution

    /// Team template ID: "assistant", "codingAssistant", "faang", "engineering", "startup", "questParty", "discussionClub".
    var teamTemplate: String?

    /// Timeout in seconds before the run is aborted. Default: 600 (10 min).
    var timeoutSeconds: Int?

    /// Max LLM retries on server errors. Default: 3.
    var maxLLMRetries: Int?

    /// Optional work-folder context to inject into prompts. Backed by the
    /// renamed `ProjectSettings.context` field; the legacy JSON key
    /// `projectDescription` is still accepted for old configs on disk.
    var workFolderContext: String?

    /// Vision model name. When set, enables the analyze_image tool.
    /// Uses the same server as the main model unless visionBaseURL is specified.
    var visionModel: String?

    /// Vision model base URL override. Defaults to the main baseURL if empty.
    var visionBaseURL: String?

    /// Xcode scheme name. Used for both run_xcodebuild and run_xcodetests tools.
    var selectedScheme: String?

    /// The bash execution mode for the run, by RAW value: `off`, `alwaysConfirm` (Manual),
    /// `manual` (Semi-automatic — the legacy spelling), `auto`. Omitted ⇒ the fresh-install
    /// default (`BashConstants.defaultMode`, Manual) BY CONSTRUCTION: the runner builds its
    /// configuration on an in-memory storage, never on the app's `UserDefaults`, so the
    /// developer's own setting cannot leak in (the 2026-09-07 audit ran under the
    /// developer's Semi-automatic and recorded it as the default). Typed like `provider`:
    /// a typo fails at config load, not 15 minutes into the run.
    var bashMode: BashExecutionMode?

    /// Whether the Bash LLM judge is enabled. Omitted ⇒ the fresh-install default
    /// (`BashConstants.defaultJudgeEnabled`, `true`). Independent of `bashSandboxEnabled`.
    var bashJudgeEnabled: Bool?

    /// Strictness fed to the Bash LLM judge, by RAW value: `permissive`, `standard`, `strict`
    /// (`BashRestrictionLevel`). Omitted ⇒ the fresh-install default
    /// (`BashConstants.defaultRestrictionLevel`, `.standard`). Typed like `provider` and
    /// `bashMode`: an unrecognised or legacy value (including `"off"`) fails at config load.
    var bashRestrictionLevel: BashRestrictionLevel?

    /// Whether the macOS Seatbelt sandbox confines Bash commands. Omitted ⇒ the
    /// fresh-install default (`BashConstants.defaultSandboxEnabled`, `true`). Independent of
    /// `bashJudgeEnabled`.
    var bashSandboxEnabled: Bool?

    /// The computer-use execution mode for the run, by RAW value: `off`, `manual`,
    /// `semiAutomatic`, `auto`. Omitted ⇒ the fresh-install default (`ComputerUseConstants.defaultMode`,
    /// Manual). Typed like `bashMode`: a typo fails at config load.
    var computerUseMode: ComputerUseMode?

    /// Whether the Computer Use LLM judge is enabled in Auto mode. Omitted ⇒ the fresh-install
    /// default (`ComputerUsePolicy.defaultJudgeEnabled`, `true`). Independent of restrictions.
    var computerUseJudgeEnabled: Bool?

    /// Strictness fed to the Computer Use Auto judge, by RAW value: `permissive`, `standard`,
    /// `strict` (`ComputerUseRestrictionLevel`). Omitted ⇒ the fresh-install default
    /// (`ComputerUseConstants.defaultRestrictionLevel`, `.standard`). Typed like
    /// `bashRestrictionLevel`: an unrecognised or legacy value (including `"off"`) fails at
    /// config load.
    var computerUseRestrictionLevel: ComputerUseRestrictionLevel?

    /// How tools reach the model for the run, by RAW value: `auto`, `native`, `promptTaught`
    /// (`ToolCallingPreference`). Omitted ⇒ the fresh-install default (`auto`), which follows
    /// the provider's capability report. Stated per config rather than inherited because a
    /// headless run is a MEASUREMENT and the protocol is the axis a before/after compares.
    /// Typed like `provider` and `bashMode`: a typo fails at config load.
    var toolCallingPreference: ToolCallingPreference?

    // MARK: - Native macOS Integrations (Autovisor only)

    /// Master switch for native macOS integrations. Omitted ⇒ fresh-install default (`false`).
    var macOSIntegrationsEnabled: Bool?

    /// Whether the macOS integration LLM judge is enabled. Omitted ⇒ fresh-install default (`true`).
    var macOSJudgeEnabled: Bool?

    /// Strictness fed to `MacOSJudgeService`: `permissive`, `standard`, `strict`.
    /// Omitted ⇒ fresh-install default (`.standard`).
    var macOSJudgeRestrictionLevel: MacOSJudgeRestrictionLevel?

    // MARK: - MCP

    /// External MCP servers this run may use. Omitted ⇒ none, and the orchestrator stays on
    /// `MCPEnvironment.inert`, which cannot open a socket — so a config that says nothing
    /// about MCP produces a run byte-identical to one from before the feature existed.
    ///
    /// Carries no credential by construction (`HeadlessMCPServer`): a headless config is a
    /// file on disk, usually a generated one.
    var mcpServers: [HeadlessMCPServer]?

    // MARK: - Resolved Helpers

    var resolvedProvider: LLMProvider {
        provider ?? .lmStudio
    }

    var resolvedBaseURL: String {
        baseURL ?? resolvedProvider.defaultBaseURL
    }

    var resolvedModel: String {
        model ?? resolvedProvider.defaultModel
    }

    var resolvedTimeout: TimeInterval {
        TimeInterval(timeoutSeconds ?? 600)
    }

    // MARK: - Codable (legacy field migration)

    private enum CodingKeys: String, CodingKey {
        case projectPath, taskTitle, supervisorTask
        case provider, baseURL, model
        case teamTemplate, timeoutSeconds, maxLLMRetries
        case workFolderContext
        case visionModel, visionBaseURL, selectedScheme
        case bashMode
        case bashJudgeEnabled
        case bashRestrictionLevel
        case bashSandboxEnabled
        case computerUseMode
        case computerUseJudgeEnabled
        case computerUseRestrictionLevel
        case toolCallingPreference
        case macOSIntegrationsEnabled
        case macOSJudgeEnabled
        case macOSJudgeRestrictionLevel
        case mcpServers
        // Legacy: pre-rename configs used `projectDescription` for the same payload.
        case legacyProjectDescription = "projectDescription"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.projectPath = try c.decode(String.self, forKey: .projectPath)
        self.taskTitle = try c.decode(String.self, forKey: .taskTitle)
        self.supervisorTask = try c.decode(String.self, forKey: .supervisorTask)
        // Decoded through the raw string so the error names the offending value
        // and the legal set, instead of Foundation's generic `dataCorrupted`.
        if let raw = try c.decodeIfPresent(String.self, forKey: .provider) {
            guard let parsed = LLMProvider(rawValue: raw) else {
                throw DecodingError.dataCorruptedError(
                    forKey: .provider, in: c,
                    debugDescription: "Unknown provider \"\(raw)\". Valid values: "
                        + LLMProvider.allCases.map(\.rawValue).joined(separator: ", "))
            }
            self.provider = parsed
        } else {
            self.provider = nil
        }
        self.baseURL = try c.decodeIfPresent(String.self, forKey: .baseURL)
        self.model = try c.decodeIfPresent(String.self, forKey: .model)
        self.teamTemplate = try c.decodeIfPresent(String.self, forKey: .teamTemplate)
        self.timeoutSeconds = try c.decodeIfPresent(Int.self, forKey: .timeoutSeconds)
        self.maxLLMRetries = try c.decodeIfPresent(Int.self, forKey: .maxLLMRetries)
        self.workFolderContext = try c.decodeIfPresent(String.self, forKey: .workFolderContext)
            ?? c.decodeIfPresent(String.self, forKey: .legacyProjectDescription)
        self.visionModel = try c.decodeIfPresent(String.self, forKey: .visionModel)
        self.visionBaseURL = try c.decodeIfPresent(String.self, forKey: .visionBaseURL)
        self.selectedScheme = try c.decodeIfPresent(String.self, forKey: .selectedScheme)
        if let raw = try c.decodeIfPresent(String.self, forKey: .bashMode) {
            guard let parsed = BashExecutionMode(rawValue: raw) else {
                throw DecodingError.dataCorruptedError(
                    forKey: .bashMode, in: c,
                    debugDescription: "Unknown bashMode \"\(raw)\". Valid values: "
                        + BashExecutionMode.allCases.map(\.rawValue).joined(separator: ", "))
            }
            self.bashMode = parsed
        } else {
            self.bashMode = nil
        }
        self.bashJudgeEnabled = try c.decodeIfPresent(Bool.self, forKey: .bashJudgeEnabled)
        if let raw = try c.decodeIfPresent(String.self, forKey: .bashRestrictionLevel) {
            guard let parsed = BashRestrictionLevel(rawValue: raw) else {
                throw DecodingError.dataCorruptedError(
                    forKey: .bashRestrictionLevel, in: c,
                    debugDescription: "Unknown bashRestrictionLevel \"\(raw)\". Valid values: "
                        + BashRestrictionLevel.allCases.map(\.rawValue).joined(separator: ", "))
            }
            self.bashRestrictionLevel = parsed
        } else {
            self.bashRestrictionLevel = nil
        }
        self.bashSandboxEnabled = try c.decodeIfPresent(Bool.self, forKey: .bashSandboxEnabled)
        if let raw = try c.decodeIfPresent(String.self, forKey: .computerUseMode) {
            guard let parsed = ComputerUseMode(rawValue: raw) else {
                throw DecodingError.dataCorruptedError(
                    forKey: .computerUseMode, in: c,
                    debugDescription: "Unknown computerUseMode \"\(raw)\". Valid values: "
                        + ComputerUseMode.allCases.map(\.rawValue).joined(separator: ", "))
            }
            self.computerUseMode = parsed
        } else {
            self.computerUseMode = nil
        }
        self.computerUseJudgeEnabled = try c.decodeIfPresent(Bool.self, forKey: .computerUseJudgeEnabled)
        if let raw = try c.decodeIfPresent(String.self, forKey: .computerUseRestrictionLevel) {
            guard let parsed = ComputerUseRestrictionLevel(rawValue: raw) else {
                throw DecodingError.dataCorruptedError(
                    forKey: .computerUseRestrictionLevel, in: c,
                    debugDescription: "Unknown computerUseRestrictionLevel \"\(raw)\". Valid values: "
                        + ComputerUseRestrictionLevel.allCases.map(\.rawValue).joined(separator: ", "))
            }
            self.computerUseRestrictionLevel = parsed
        } else {
            self.computerUseRestrictionLevel = nil
        }
        if let raw = try c.decodeIfPresent(String.self, forKey: .toolCallingPreference) {
            guard let parsed = ToolCallingPreference(rawValue: raw) else {
                throw DecodingError.dataCorruptedError(
                    forKey: .toolCallingPreference, in: c,
                    debugDescription: "Unknown toolCallingPreference \"\(raw)\". Valid values: "
                        + ToolCallingPreference.allCases.map(\.rawValue).joined(separator: ", "))
            }
            self.toolCallingPreference = parsed
        } else {
            self.toolCallingPreference = nil
        }
        self.macOSIntegrationsEnabled = try c.decodeIfPresent(Bool.self, forKey: .macOSIntegrationsEnabled)
        self.macOSJudgeEnabled = try c.decodeIfPresent(Bool.self, forKey: .macOSJudgeEnabled)
        if let raw = try c.decodeIfPresent(String.self, forKey: .macOSJudgeRestrictionLevel) {
            guard let parsed = MacOSJudgeRestrictionLevel(rawValue: raw) else {
                throw DecodingError.dataCorruptedError(
                    forKey: .macOSJudgeRestrictionLevel, in: c,
                    debugDescription: "Unknown macOSJudgeRestrictionLevel \"\(raw)\". Valid values: "
                        + MacOSJudgeRestrictionLevel.allCases.map(\.rawValue).joined(separator: ", "))
            }
            self.macOSJudgeRestrictionLevel = parsed
        } else {
            self.macOSJudgeRestrictionLevel = nil
        }
        self.mcpServers = try c.decodeIfPresent([HeadlessMCPServer].self, forKey: .mcpServers)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(projectPath, forKey: .projectPath)
        try c.encode(taskTitle, forKey: .taskTitle)
        try c.encode(supervisorTask, forKey: .supervisorTask)
        try c.encodeIfPresent(provider, forKey: .provider)
        try c.encodeIfPresent(baseURL, forKey: .baseURL)
        try c.encodeIfPresent(model, forKey: .model)
        try c.encodeIfPresent(teamTemplate, forKey: .teamTemplate)
        try c.encodeIfPresent(timeoutSeconds, forKey: .timeoutSeconds)
        try c.encodeIfPresent(maxLLMRetries, forKey: .maxLLMRetries)
        try c.encodeIfPresent(workFolderContext, forKey: .workFolderContext)
        try c.encodeIfPresent(visionModel, forKey: .visionModel)
        try c.encodeIfPresent(visionBaseURL, forKey: .visionBaseURL)
        try c.encodeIfPresent(selectedScheme, forKey: .selectedScheme)
        try c.encodeIfPresent(bashMode, forKey: .bashMode)
        try c.encodeIfPresent(bashJudgeEnabled, forKey: .bashJudgeEnabled)
        try c.encodeIfPresent(bashRestrictionLevel, forKey: .bashRestrictionLevel)
        try c.encodeIfPresent(bashSandboxEnabled, forKey: .bashSandboxEnabled)
        try c.encodeIfPresent(computerUseMode, forKey: .computerUseMode)
        try c.encodeIfPresent(computerUseJudgeEnabled, forKey: .computerUseJudgeEnabled)
        try c.encodeIfPresent(computerUseRestrictionLevel, forKey: .computerUseRestrictionLevel)
        try c.encodeIfPresent(toolCallingPreference, forKey: .toolCallingPreference)
        try c.encodeIfPresent(macOSIntegrationsEnabled, forKey: .macOSIntegrationsEnabled)
        try c.encodeIfPresent(macOSJudgeEnabled, forKey: .macOSJudgeEnabled)
        try c.encodeIfPresent(macOSJudgeRestrictionLevel, forKey: .macOSJudgeRestrictionLevel)
        try c.encodeIfPresent(mcpServers, forKey: .mcpServers)
        // Intentionally NOT writing `legacyProjectDescription` — re-encoding a
        // legacy file completes the migration in-place.
    }
}
