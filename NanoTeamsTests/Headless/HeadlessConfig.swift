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
    /// model — and on Splash there is none: the server serves the one model it was started
    /// with, a blank name is refused before anything is sent, and the refusal names what the
    /// server serves. So a Splash config names its model, the served name verbatim.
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

    /// How tools reach the model for the run, by RAW value: `auto`, `native`, `promptTaught`
    /// (`ToolCallingPreference`). Omitted ⇒ the fresh-install default (`auto`), which follows
    /// the provider's capability report. Stated per config rather than inherited because a
    /// headless run is a MEASUREMENT and the protocol is the axis a before/after compares.
    /// Typed like `provider` and `bashMode`: a typo fails at config load.
    var toolCallingPreference: ToolCallingPreference?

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
        case toolCallingPreference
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
        try c.encodeIfPresent(toolCallingPreference, forKey: .toolCallingPreference)
        try c.encodeIfPresent(mcpServers, forKey: .mcpServers)
        // Intentionally NOT writing `legacyProjectDescription` — re-encoding a
        // legacy file completes the migration in-place.
    }
}
