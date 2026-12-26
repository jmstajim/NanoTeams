import Foundation

// MARK: - LLMProvider

nonisolated enum LLMProvider: String, Codable, Hashable, CaseIterable, Identifiable {
    case lmStudio
    case ollama
    /// Splash (https://github.com/incoai/splash) — a local inference engine for Apple silicon
    /// with an HTTP server of its own, speaking the OpenAI chat-completions shape. One model
    /// per server process, chosen where the server is started (`modelChosenByServer`).
    case splash

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .lmStudio: "LM Studio"
        case .ollama: "Ollama"
        case .splash: "Splash"
        }
    }

    var defaultBaseURL: String {
        // `127.0.0.1` over `localhost` because the UI placeholder + the
        // Keychain key normalization both treat them as distinct hosts —
        // keeping a single canonical form avoids drift between what the
        // user sees, what Reset restores, and what the bearer token is
        // saved under.
        switch self {
        case .lmStudio: "http://127.0.0.1:1234"
        case .ollama: "http://127.0.0.1:11434"
        case .splash: "http://127.0.0.1:8000"
        }
    }

    var defaultModel: String {
        switch self {
        case .lmStudio: "openai/gpt-oss-20b"
        case .ollama: "gpt-oss:20b"
        // No fixed default: the server serves whatever it was started with. Starts blank until
        // the server is queried, then NanoTeams automatically selects the currently served model.
        case .splash: ""
        }
    }

    /// Whether the SERVER, not this app, decides which model answers — one model per process,
    /// changed by restarting the server with another. Splash; never LM Studio or Ollama, where
    /// the request's `model` names one of many and the server loads it.
    ///
    /// It makes a stale model name the ROUTINE state rather than a misconfiguration: the person
    /// switches models in the server, and every slot here still names the old one. Read by the
    /// benchmark's residency preparation (`BenchmarkResidencyPreparer`: a one-model server has
    /// no "other models" to clear from itself, and its one eviction would release the target).
    var modelChosenByServer: Bool {
        switch self {
        case .lmStudio, .ollama: false
        case .splash: true
        }
    }

    /// Whether the app manages model residency (explicit load/unload, the
    /// `ChatModelEnsurer` ledger, reconcile sweeps) on this provider's server.
    /// LM Studio requires it: explicit loads opt out of Auto-Evict, so the
    /// app owns eviction. Ollama manages its own residency (`keep_alive`,
    /// `OLLAMA_MAX_LOADED_MODELS`) and exposes no load/unload REST surface —
    /// `switchChatModel` must not attempt an explicit load there (the 404
    /// would surface as a spurious "couldn't load model" banner).
    var managesModelResidency: Bool {
        switch self {
        case .lmStudio: true
        // Ollama and Splash keep their own residency. Splash offers a release
        // (`POST /v1/memory/release`, which `unloadModel` uses for the benchmark) and no load:
        // the next request restores the weights.
        case .ollama, .splash: false
        }
    }

    /// Whether this provider's server REFUSES a prompt longer than its context — always, by
    /// its documented contract — instead of dropping the head and answering anyway.
    ///
    /// True for Splash (`400 context_length_exceeded`; "Overflow is refused, never truncated").
    /// False for the other two, where it depends on the runner: Ollama's GGUF runner truncates
    /// from the start with HTTP 200, and that silent case is what the after-the-fact truncation
    /// detector exists for. A provider that never truncates must never be told it did: a prompt
    /// count that fails to grow there has another cause, and the banner names a failure the
    /// server cannot have.
    var refusesOversizedPrompt: Bool {
        switch self {
        case .lmStudio, .ollama: false
        case .splash: true
        }
    }

    /// Relative path probed by reachability checks (Test Connection, the
    /// status-bar pill, per-role override preflight). A cheap GET that any
    /// healthy server of this provider answers 2xx.
    var reachabilityProbePath: String {
        switch self {
        case .lmStudio: "api/v1/models"
        case .ollama: "api/tags"
        // The OpenAI-shaped listing — a path LM Studio and Ollama also answer, which is why
        // a 2xx alone proves nothing and the BODY is judged (`isOwnReachabilityAnswer`).
        case .splash: "v1/models"
        }
    }

    /// What a person reads when a server answered at `baseURL` and is not this provider's.
    func notThisServerMessage(baseURL: String) -> String {
        "A server answered at \(baseURL), but not as \(displayName). Check the address and the provider."
    }

    /// Every provider's name as one English list in declaration order — "LM Studio, Ollama or
    /// Splash" — for copy that tells a person which servers the app connects to. Read off
    /// `allCases`, so a provider added later cannot be left out of that sentence.
    static var displayNameList: String {
        let names = allCases.map(\.displayName)
        guard let last = names.last else { return "" }
        let rest = names.dropLast()
        return rest.isEmpty ? last : rest.joined(separator: ", ") + " or " + last
    }
}

// MARK: - LLMConfig

nonisolated struct LLMConfig: Hashable {
    var provider: LLMProvider
    var baseURLString: String
    var modelName: String
    /// Sampling temperature. `nil` = server decides (the model's own LM Studio
    /// config governs). The ONLY production writer is the security-judge
    /// verdict pin (`JudgeConfig.forVerdict` → 0 for deterministic verdicts);
    /// user-facing generation settings were removed — LM Studio is the single
    /// source of truth for sampling.
    var temperature: Double?
    /// Hard ceiling on generated tokens. `nil` = don't send the key at all, which is the setting
    /// for every role step: an agent turn cut off mid-thought produces a truncated tool call and a
    /// step that can never complete.
    ///
    /// The ONLY production writer is the generation benchmark — its measured samples
    /// (`BenchmarkPrompt.outputCeiling`) and its warm-up (`BenchmarkWarmUpPolicy.outputCeiling`)
    /// — same shape as `temperature`, and for the same reason: a measurement is allowed to demand
    /// determinism that real work is not. There it replaces an UNCONTROLLED variable with a
    /// controlled one. No other request sends one, the one-shot calls included (DEBTS Q-21: a
    /// cut reply is refused as no answer instead, `ModelReplyEnding`; until 2026-11-30 this
    /// comment named a Supervisor auto-answer ceiling that was never built). Measured on LM
    /// Studio 0.4.21 / qwen3.5-9b: one uncapped sample of this
    /// benchmark's prompt produced 12 040 tokens, 96 % of them reasoning, over 233 s — while
    /// another model on another day might answer the same prompt in 400. Comparing two rates
    /// measured over sequences that differ by an order of magnitude compares two different things,
    /// because per-token decode cost grows with the sequence being attended to.
    var maxOutputTokens: Int?
    /// Streaming HTTP request timeout in seconds. `0` = no timeout (wait indefinitely).
    /// Minimum effective value is 1s; values below 1 other than 0 are clamped up.
    var requestTimeoutSeconds: Int
    /// How long a stateless provider should keep the model — and therefore its KV
    /// prefix cache — resident after a request. `nil` = don't send the key, let the
    /// server decide.
    ///
    /// Only Ollama consumes this (`managesModelResidency == false`, so nothing in the
    /// app loads or pins its models). Its default is 5 minutes of idle, after which the
    /// model AND the cache are dropped — but a human answering an `ask_supervisor`
    /// question routinely takes longer, and that is precisely when the replayed
    /// conversation needs the cache to still be warm. Measured cost of a miss on this
    /// project's models: ~7 s instead of ~80 ms at 13k tokens.
    ///
    /// LM Studio ignores it: the app manages that residency explicitly through
    /// `ChatModelEnsurer` and its ownership ledger.
    var keepAliveSeconds: Int?
    /// How this request advertises its tools and reads the calls back — see `ToolCallingMode`.
    ///
    /// Defaults to `.promptTaught`, the protocol every existing caller and test double was
    /// written against. Written ONLY by `LLMExecutionService.resolveToolCallingMode` (through
    /// `NTMSOrchestrator.resolveToolCallingMode(for:)` for the callers that hold no service):
    /// the value depends on an async capability probe, and `buildEffectiveConfig` — the pure,
    /// synchronous config resolver — therefore copies it through rather than deciding it.
    /// Both request builders and `LLMClientRouter` read it; nothing else should.
    var toolCallingMode: ToolCallingMode
    /// Whether a server-chosen provider (`LLMProvider.modelChosenByServer`) may transparently
    /// resolve a blank `modelName` or retry once on HTTP `404 model_not_found` using the model
    /// currently listed at `/v1/models`. `true` for normal work; `false` for benchmark requests
    /// (`BenchmarkTarget.llmConfig`), so a restart mid-measurement never mixes samples from two
    /// different models under one row.
    var allowsServedModelFallback: Bool

    init(
        provider: LLMProvider = .lmStudio,
        baseURLString: String? = nil,
        modelName: String? = nil,
        temperature: Double? = nil,
        maxOutputTokens: Int? = nil,
        requestTimeoutSeconds: Int? = nil,
        keepAliveSeconds: Int? = nil,
        toolCallingMode: ToolCallingMode = .promptTaught,
        allowsServedModelFallback: Bool = true
    ) {
        self.provider = provider
        self.baseURLString = baseURLString ?? provider.defaultBaseURL
        self.modelName = modelName ?? provider.defaultModel
        self.temperature = temperature
        self.maxOutputTokens = maxOutputTokens
        self.requestTimeoutSeconds = requestTimeoutSeconds ?? LLMConstants.defaultLLMRequestTimeoutSeconds
        self.keepAliveSeconds = keepAliveSeconds
        self.toolCallingMode = toolCallingMode
        self.allowsServedModelFallback = allowsServedModelFallback
    }
}

// MARK: - ToolSchema

nonisolated struct ToolSchema: Hashable, Codable {
    var name: String
    var description: String
    var parameters: JSONSchema

    init(name: String, description: String, parameters: JSONSchema) {
        self.name = name
        self.description = description
        self.parameters = parameters
    }
}

// MARK: - TokenUsage

nonisolated struct TokenUsage: Codable, Hashable {
    var inputTokens: Int
    var outputTokens: Int

    init(inputTokens: Int = 0, outputTokens: Int = 0) {
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
    }

    /// Accumulate usage from another instance (for multi-iteration tool loops).
    mutating func accumulate(_ other: TokenUsage) {
        inputTokens += other.inputTokens
        outputTokens += other.outputTokens
    }
}
