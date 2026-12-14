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

    /// Whether a 2xx body on `reachabilityProbePath` came from THIS provider's server — the
    /// judgement every reachability seam makes after the status (`LLMConnectionChecker`, the
    /// role-override preflight).
    ///
    /// Splash's path is the OpenAI listing route LM Studio and Ollama answer too, and a 200 there
    /// from LM Studio on the wrong port would read as "connected to Splash" while every request
    /// then went to LM Studio under Splash's name. So Splash's answer counts only when it is
    /// Splash's own listing (`SplashClient.splashListing` — every entry `owned_by: splash`),
    /// judged against bodies recorded from a live Splash 1.7.4.
    ///
    /// LM Studio's and Ollama's 2xx is accepted whatever its body — on evidence, not by omission.
    /// A body judgement needs real bodies to be judged against, and this repository holds no
    /// recorded LM Studio `api/v1/models` or Ollama `api/tags` answer while neither server was
    /// running when this was decided (2026-11-30); a judgement written against a guessed shape
    /// that misread a real one would turn away every existing user's server. What a real Splash
    /// sends on THOSE paths is recorded: `404 not_found`, so the cross case never reaches this
    /// predicate (`LLMConnectionCheckerTests`). DEBTS.md D-B40 holds the rest.
    func isOwnReachabilityAnswer(_ body: Data) -> Bool {
        switch self {
        case .lmStudio, .ollama: true
        case .splash: SplashClient.splashListing(from: body) != nil
        }
    }

    /// What a person reads when a server answered at `baseURL` and is not this provider's.
    func notThisServerMessage(baseURL: String) -> String {
        "A server answered at \(baseURL), but not as \(displayName). Check the address and the provider."
    }

    /// What a non-2xx answer on `reachabilityProbePath` MEANS, read by this provider's own rules
    /// — the second judgement every reachability seam makes (Test Connection, the role-override
    /// preflight), beside `isOwnReachabilityAnswer`.
    ///
    /// LM Studio's and Ollama's is the status: a 401 or 403 is a credential, anything else an
    /// HTTP failure. Splash's is its typed refusal (`SplashErrorMapper`), read the way its chat
    /// stream and its model surface read the same answer — and there a 403 is a Host or Origin
    /// the server was not started to accept, whose sentence names the flag that fixes it. Until
    /// 2026-11-30 both seams classified by status alone, so Test Connection asked for an API
    /// token a server with authentication off had never wanted, while Fetch Models, one tab
    /// over, named `--allowed-host`.
    func probeFailure(status: Int, body: String?) -> LLMClientError {
        switch self {
        case .lmStudio, .ollama:
            .badHTTPStatus(status, body)
        case .splash:
            SplashErrorMapper.error(status: status, body: body, retryAfterSeconds: nil)
        }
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

// MARK: - StreamEvent

nonisolated struct StreamEvent: Hashable {
    var contentDelta: String
    var thinkingDelta: String
    var toolCallDeltas: [ToolCallDelta]
    var tokenUsage: TokenUsage?
    /// Prompt processing progress (0.0–1.0). Non-nil during prompt_processing phase.
    var processingProgress: Double?
    /// What the server reported about how it processed this request's prompt. Same category as
    /// `tokenUsage` — a terminal, server-authoritative diagnostic riding the event stream — and
    /// emitted alongside it. Used to tell a prompt-prefix cache hit from a silent re-prefill.
    var serverPrefill: ServerPrefillReport?
    /// What THIS APP did to the model's residency for this request. The complement of
    /// `serverPrefill` — see `ClientResidencyFacts`.
    var clientResidency: ClientResidencyFacts?
    /// Nanoseconds the server says it spent GENERATING, decode only — Ollama `eval_duration`.
    /// Stays nil on LM Studio, which reports the same fact as a RATE rather than a window; see
    /// `serverGenerationTokensPerSecond`.
    ///
    /// Terminal, emitted alongside `tokenUsage`. Deliberately NOT folded into `serverPrefill`:
    /// that report describes what happened BEFORE the first token, and its `isEmpty` counts only
    /// `modelLoadMs` and `prefillNs` — a report carrying nothing but this would be dropped on the
    /// way out of the parser.
    ///
    /// A bare `Double?` rather than a new wrapper type, matching `processingProgress`: one
    /// number with one meaning does not earn a struct.
    var serverGenerationNs: Double?
    /// Tokens per second the server measured over its decode window — LM Studio
    /// `stats.tokens_per_second`, Splash `timings.predicted_per_second`, verbatim. Stays nil on
    /// Ollama, which reports the window. Splash reports its window too (`predicted_ms`), and it is
    /// deliberately not read: the stated rate is the fact, a division of our own is not.
    ///
    /// Kept as a RATE rather than converted into `serverGenerationNs`, and the reason is #80: a
    /// duration derived as `tokens / rate` fabricates a window whose endpoints the server never
    /// disclosed, and silently adopts whatever fence-post convention the server used. Measured
    /// on LM Studio 0.4.21 (2026-08-19), that convention is
    /// `completion_tokens / (generation_time − time_to_first_token)` to 0.00 % — decode only,
    /// numerator uncorrected, i.e. identical to Ollama's — but that is a fact about one build,
    /// and recording the rate as sent is what lets it be re-derived from a log instead of
    /// re-assumed.
    var serverGenerationTokensPerSecond: Double?
    /// How much of `tokenUsage.outputTokens` the server attributes to reasoning — LM Studio
    /// `stats.reasoning_output_tokens`. Nil on Ollama, which reports thinking as content without
    /// counting it separately.
    ///
    /// Not folded into `TokenUsage`: that type is accumulated across tool-loop iterations, and
    /// giving it an optional third term would introduce optional arithmetic on the app's hottest
    /// value type for the benefit of one reader.
    var serverReasoningOutputTokens: Int?
    /// Nanoseconds the server says the WHOLE request took, its own clock — Ollama
    /// `total_duration`. Nil on LM Studio, which reports no equivalent over the streaming API.
    ///
    /// The app measures the same span itself and always has, so this is not a replacement but the
    /// only second opinion that span has ever had. Where the two disagree, the difference is
    /// transport and scheduling — which is the difference between "the model is slow" and "this
    /// machine is busy", and neither number can say that alone.
    var serverTotalNs: Double?
    /// Why the server stopped generating — Ollama `done_reason` / the OpenAI shape's
    /// `finish_reason`: `"stop"` when the model finished on its own, `lengthDoneReason` when
    /// something bounded it. Nil on LM Studio's NATIVE route (`/api/v1/chat`), which reports no
    /// stop reason at all; its OpenAI-compat route (`/v1/chat/completions`, taken only for a
    /// native-tool-calling request) does report one.
    ///
    /// Recorded verbatim rather than mapped onto a Bool. `"stop"` and `"length"` are today's two
    /// values; a server that adds a third would be flattened into "not length" by a Bool, and the
    /// string costs nothing to keep.
    var serverDoneReason: String?
    /// Non-nil when the provider client resolved or replaced `config.modelName` before opening the
    /// 2xx stream (e.g. a blank Splash slot resolved via `/v1/models`, or a one-shot retry after
    /// HTTP `404 model_not_found` when `splash serve` restarted mid-step).
    var resolvedModelName: String?

    /// The `done_reason` / `finish_reason` both providers use for "something stopped this before
    /// the model was finished" — Ollama and the OpenAI shape agree on the word.
    ///
    /// Lives on the type that CARRIES the field rather than on a consumer of it: two unrelated
    /// readers act on this word — the step loop's truncation branch and the benchmark's void
    /// ladder — and a literal copied to the second one is how the two would drift apart.
    nonisolated static let lengthDoneReason = "length"

    init(
        contentDelta: String = "",
        thinkingDelta: String = "",
        toolCallDeltas: [ToolCallDelta] = [],
        tokenUsage: TokenUsage? = nil,
        processingProgress: Double? = nil,
        serverPrefill: ServerPrefillReport? = nil,
        clientResidency: ClientResidencyFacts? = nil,
        serverGenerationNs: Double? = nil,
        serverGenerationTokensPerSecond: Double? = nil,
        serverReasoningOutputTokens: Int? = nil,
        serverTotalNs: Double? = nil,
        serverDoneReason: String? = nil,
        resolvedModelName: String? = nil
    ) {
        self.contentDelta = contentDelta
        self.thinkingDelta = thinkingDelta
        self.toolCallDeltas = toolCallDeltas
        self.tokenUsage = tokenUsage
        self.processingProgress = processingProgress
        self.serverPrefill = serverPrefill
        self.clientResidency = clientResidency
        self.serverGenerationNs = serverGenerationNs
        self.serverGenerationTokensPerSecond = serverGenerationTokensPerSecond
        self.serverReasoningOutputTokens = serverReasoningOutputTokens
        self.serverTotalNs = serverTotalNs
        self.serverDoneReason = serverDoneReason
        self.resolvedModelName = resolvedModelName
    }

    var isEmpty: Bool {
        contentDelta.isEmpty && thinkingDelta.isEmpty && toolCallDeltas.isEmpty
            && tokenUsage == nil && processingProgress == nil && serverPrefill == nil
            && clientResidency == nil && serverGenerationNs == nil
            && serverGenerationTokensPerSecond == nil && serverReasoningOutputTokens == nil
            && serverTotalNs == nil && serverDoneReason == nil && resolvedModelName == nil
    }

    struct ToolCallDelta: Hashable {
        var index: Int?
        var id: String?
        var name: String?
        var argumentsDelta: String?
    }
}

// MARK: - ClientResidencyFacts

/// What this app did to the model's residency while serving a request.
///
/// The two providers are exactly complementary, which is why this exists alongside
/// `ServerPrefillReport` rather than inside it:
///
/// - **Ollama** manages its own residency and reports `load_duration`, so a reload is visible in
///   the server's own numbers.
/// - **LM Studio** reports `model_load_time_seconds` as exactly `0` on every measured row — all
///   27 in `bench_baseline` — while its residency is managed by THIS APP through
///   `ChatModelEnsurer` and the ownership ledger. The server cannot tell us it reloaded; we are
///   the ones who reloaded it.
///
/// So `Cause.modelReloaded` has two evidence channels selected by who owns residency, and the
/// one that was previously unreachable — a reload on the default provider, typically after a
/// parked step let the reconciler reclaim the model — becomes observable. The facts are PUSHED
/// per request rather than pulled from the ensurer: a pull would make `LLMExecutionService` hold
/// a `ChatModelEnsurer`, whose only sane default is the process-global `.shared`, i.e. exactly
/// the outward-resolving seam CLAUDE.md #49 forbids.
///
/// Known gap: an instance the app unloaded and a THIRD PARTY reloaded comes back as `.adopted`,
/// which sets nothing here. The cache is cold and this reports nothing — the same blindness as
/// before, not a regression.
nonisolated struct ClientResidencyFacts: Hashable, Sendable {
    /// The app performed an explicit load for this request (`EnsureOutcome.loaded`). Never true
    /// for `.adopted` (already resident, cache intact) or `.skipped`.
    var appLoadedModelForThisRequest: Bool
    /// Wall-clock milliseconds that load took, measured by the app. Diagnostic only — the verdict
    /// keys on the boolean, because "we loaded it" is categorical and needs no threshold, unlike
    /// the server figure it complements.
    var appModelLoadMs: Double?

    init(appLoadedModelForThisRequest: Bool, appModelLoadMs: Double? = nil) {
        self.appLoadedModelForThisRequest = appLoadedModelForThisRequest
        self.appModelLoadMs = appModelLoadMs
    }
}

// MARK: - ServerPrefillReport

/// What a server SAYS about its prompt cache on one request beyond the cached count, verbatim —
/// Splash's `usage.prompt_tokens_details` (`docs/api.md` in its repository).
///
/// - `lostState`: "true when a matched block past that state once held a state that is gone, or
///   when the request matched a state whose prefix memory could not hold and started without
///   it" — the server's own statement that it LOST reuse it had, which no count can say: a low
///   count alone cannot tell a prefix the server dropped from one it never held. `false` says
///   only that no state was lost; it is not a statement that the prefix was reused (KV the
///   server evicted ends the match as `prefix_end`, with `lostState` false).
/// - `reuseEnd`: why the reuse stopped where it did — `nothing_matched`, `prefix_end`,
///   `kv_without_state`, `disk_read_failed`. Recorded, not judged (`NetworkLogger`): on
///   2026-11-30 a warm continuation on Splash 1.7.4 ended `prefix_end` at 1,024 of a previous
///   1,037-token prompt, the block boundary below the point where the template's generation
///   prompt stops matching.
nonisolated struct ServerCacheStatement: Hashable, Sendable {
    var lostState: Bool?
    var reuseEnd: String?
}

/// The server's own account of how it processed a request's prompt.
///
/// Every field is optional because neither provider promises any of them, and absence is never
/// evidence of anything — a provider that reports nothing must produce no verdict rather than a
/// guess.
nonisolated struct ServerPrefillReport: Hashable {
    /// Milliseconds the server says it spent loading the model, VERBATIM — a transport fact, not
    /// a reload flag: `bench_baseline` records 20.6–25.1 ms on every warm Ollama request against
    /// 2236.6 ms for the one real load. `PrefixCachePolicy.minimumLoadMsForReload` owns the
    /// threshold, and keeping it out of here is what lets `NetworkLogger` record what the server
    /// actually said — which is how that threshold gets re-derived from a real run.
    /// LM Studio `model_load_time_seconds`, Ollama `load_duration`.
    var modelLoadMs: Double?
    /// Nanoseconds spent prefilling, decode excluded. Ollama `prompt_eval_duration` only.
    var prefillNs: Double?
    /// Tokens the server says it prefilled. Ollama `prompt_eval_count`, LM Studio `input_tokens`.
    var promptTokens: Int?
    /// Of those, the tokens the server served from its KV cache — Ollama `prompt_eval_cached_count`
    /// (≥ 0.12), Splash `usage.prompt_tokens_details.cached_tokens`. The DIRECT cache signal:
    /// `prefillNs` says how long the prefill took and has to be compared against a learned floor,
    /// this one says how much of the prompt was never re-processed. Nil on LM Studio and on older
    /// Ollama builds. Verbatim, like every field here; `PrefixCachePolicy` owns both thresholds
    /// (`cachedFractionForReuse`, and `cachedShareOfPreviousPromptForReuse` for a complete account).
    var cachedPromptTokens: Int?
    /// Whether `cachedPromptTokens` is the server's COMPLETE account of its cache for this
    /// request — reported on every request, with an explicit zero when nothing was reused — so
    /// that a low count is itself a statement that the prefix was not found.
    ///
    /// False for Ollama, whose count is one signal among several and is judged together with
    /// its prefill window (`docs/architecture/prefix-cache.md`: "a low count alone is never a
    /// miss" — it is absent on older builds, and present without a duration on some chunks).
    /// True only where the server's client vouches for it: Splash, whose API documents the
    /// field as "what the request resumed from and did not read again" and which reports no
    /// prefill window to judge by instead. `PrefixCachePolicy`'s direct-miss branch reads this
    /// and nothing else decides it — never the shape of the wire, on which a server that omits
    /// the accounting and one that reports no reuse look alike.
    var cacheAccountingIsComplete: Bool
    /// What the server SAYS about its cache beyond the count, verbatim — Splash's
    /// `prompt_tokens_details.lost_state` / `.reuse_end`. Nil where the server says nothing of
    /// the kind. `PrefixCachePolicy.statedReuse` reads `lostState`; `NetworkLogger` records both.
    var cacheStatement: ServerCacheStatement?

    init(
        modelLoadMs: Double? = nil, prefillNs: Double? = nil, promptTokens: Int? = nil,
        cachedPromptTokens: Int? = nil, cacheAccountingIsComplete: Bool = false,
        cacheStatement: ServerCacheStatement? = nil
    ) {
        self.modelLoadMs = modelLoadMs
        self.prefillNs = prefillNs
        self.promptTokens = promptTokens
        self.cachedPromptTokens = cachedPromptTokens
        self.cacheAccountingIsComplete = cacheAccountingIsComplete
        self.cacheStatement = cacheStatement
    }

    /// `cachedPromptTokens / promptTokens`, or `nil` unless both are present and the prompt
    /// is non-empty. Scale-free, like `nsPerToken`.
    var cachedFraction: Double? {
        guard let cachedPromptTokens, let promptTokens, promptTokens > 0 else { return nil }
        return Double(cachedPromptTokens) / Double(promptTokens)
    }

    /// Nanoseconds per prefilled token — the scale-free form that can be compared against a warm
    /// floor. `nil` unless BOTH halves are present and positive.
    var nsPerToken: Double? {
        guard let prefillNs, prefillNs > 0, let promptTokens, promptTokens > 0 else { return nil }
        return prefillNs / Double(promptTokens)
    }

    /// True when the report carries no signal worth acting on. `promptTokens` deliberately does
    /// NOT count: it is only the denominator for `nsPerToken`, it duplicates `TokenUsage`, and
    /// every provider always sends it — so counting it would make the report non-empty on every
    /// request while saying nothing about the cache.
    var isEmpty: Bool { modelLoadMs == nil && prefillNs == nil && cachedPromptTokens == nil }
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

// MARK: - LLMClientError

nonisolated enum LLMClientError: LocalizedError, Equatable {
    case invalidBaseURL(String)
    case badHTTPStatus(Int, String?)
    case missingResponse
    case rateLimited(retryAfter: Double?)
    case providerError(String)
    /// A `.native` request whose reply the SERVER could not parse as a call — Ollama's
    /// llama-server answers `{"error": "…"}` mid-stream when the model's call text does not
    /// match the grammar it was constrained to. The model's turn, not the server's health:
    /// `LLMRetryPolicy` does not retry it and the step treats it as a malformed-call turn
    /// (`NativeToolCallRejectionClassifier`).
    case nativeToolCallRejected(String)
    /// The server answered with a typed refusal. Everything the step loop needs to know about
    /// it — whether a resend can help, whether it is the prompt not fitting — was decided where
    /// the envelope was decoded and rides the payload (`LLMServerRefusal`).
    case serverRefused(LLMServerRefusal)
    /// The server does not serve the model the request names — or none was selected — and the
    /// payload says what it serves instead (`ModelNotServed`).
    case modelNotServed(ModelNotServed)

    /// The status, when this is an AUTHENTICATION failure — a 401 or 403 in the shape every
    /// provider's auth failure has. The one predicate the person-facing text, the model-facing
    /// text, Test Connection and the role-override preflight all read, so a status cannot mean
    /// "missing token" to one of them and something else to another. A provider whose 403 is
    /// not a credential (Splash: a refused Host) never builds this shape for it
    /// (`LLMProvider.probeFailure`, `SplashErrorMapper`).
    var authFailureStatus: Int? {
        guard case .badHTTPStatus(let code, _) = self, LLMAuthErrorClassifier.isAuthFailure(status: code)
        else { return nil }
        return code
    }

    /// Whether this refuses the CONFIGURATION a request was sent on rather than the request
    /// itself — a model the server does not serve, a credential, an address — so every later
    /// request on the same server, model and credentials meets it too. A prompt that did not fit
    /// is the request's own and is not one.
    ///
    /// Read by `SupervisorAutoAnswerService`: the auto-answer runs on its step's own config, and
    /// answering such a failure with a canned decision recorded one nobody made.
    var refusesTheConfiguration: Bool {
        switch self {
        case .modelNotServed, .invalidBaseURL: true
        default: authFailureStatus != nil
        }
    }

    /// What a MODEL reads when this error lands in its conversation — a consultation that
    /// failed, a judge that could not be reached, `analyze_image` (`ToolErrorHandler.classify`).
    ///
    /// A second renderer on the type that owns the question, like
    /// `LLMAuthErrorClassifier.modelFacingMessage`: the model cannot open a Settings pane or
    /// restart a server, so what it needs is the fact and whether trying again is worth a turn.
    /// Only this app's sentences: a server's body is written for its operator («try pulling it
    /// first», «restart the server with --allowed-host …») and is the person's to read.
    ///
    /// Every arm answers, and the switch has no `default`: an arm added later is asked by the
    /// compiler what a model reads. Until 2026-11-30 three arms answered `nil` and handed the
    /// model their person-facing `errorDescription` instead — which is how "Rate limited. Please
    /// retry later" came to be the one "Please" a model read. `.nativeToolCallRejected` is the
    /// one place a server's words reach a model, on purpose: its parse complaint is what the
    /// model needs to repair its own call, so the app's frame quotes it. `.providerError`
    /// answers with this app's sentence: its message is the server's whenever a stream ends on
    /// an `error` frame (LM Studio's native and OpenAI-compatible routes, Ollama), and until
    /// 2026-11-30 that sentence reached the model behind "LLM provider error:".
    /// runtime-prompt
    var modelFacingDescription: String {
        switch self {
        case .serverRefused(let refusal):
            return refusal.modelFacingDescription
        case .modelNotServed(let mismatch):
            return mismatch.modelFacingDescription
        case .invalidBaseURL(let s):
            return s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? "The LLM server address is not configured. "
                + "Only the supervisor can set it; this will not succeed on retry."
                : "The LLM server address is not a valid URL. "
                + "Only the supervisor can correct it; this will not succeed on retry."
        case .badHTTPStatus(let code, let body):
            if authFailureStatus == nil, let body, ModelLoadFailureClassifier.matches(body) {
                return "The LLM server could not load the model: it does not have enough free memory. "
                    + "Only the supervisor can free it; this will not succeed on retry."
            }
            return LLMAuthErrorClassifier.modelFacingMessage(forStatus: code)
        case .providerError(let message):
            if ModelLoadFailureClassifier.matches(message) {
                return "The LLM server could not load the model: it does not have enough free memory. "
                    + "Only the supervisor can free it; this will not succeed on retry."
            }
            return "The LLM server reported an error while answering. This may succeed on retry."
        case .missingResponse:
            return "The LLM server sent no response. This may succeed on retry."
        case .rateLimited:
            // The pause the server asked for is not stated: a model cannot choose when its next
            // turn runs, so a figure of seconds is nothing it can act on.
            return "The LLM server is limiting how many requests it accepts. A later attempt may succeed."
        case .nativeToolCallRejected(let message):
            return "The LLM server could not parse the model's tool call: \(message)"
        }
    }

    var errorDescription: String? {
        switch self {
        case .invalidBaseURL(let s):
            // Empty / whitespace URL means "not configured yet" rather than
            // "user typed something invalid" — surface a hint instead of the
            // raw empty string so onAppear-triggered preflights don't show
            // a useless `Invalid LLM base URL:` row.
            if s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                "Server address is empty. Enter the server URL in Settings → LLM."
            } else {
                "Invalid LLM base URL: \(s)"
            }
        case .badHTTPStatus(let code, let body):
            // 401 / 403: route through the auth classifier so every UI that
            // surfaces this error (settings cards, role editor, status banners)
            // shows the actionable "add your API token" message instead of
            // dumping the raw LM Studio JSON envelope.
            if authFailureStatus != nil {
                LLMAuthErrorClassifier.message(forStatus: code, body: body)
            } else if let body, ModelLoadFailureClassifier.matches(body) {
                // Same one-place-every-surface routing as the auth classifier:
                // replace the raw LM Studio envelope with something the user
                // can act on. Naming the model matters — the envelope buries it
                // mid-sentence.
                if let model = ModelLoadFailureClassifier.quotedModelName(in: body) {
                    "Couldn't load '\(model)' — LM Studio doesn't have enough free memory. "
                        + "Unload a model in LM Studio, or lower its context length "
                        + "(My Models → gear)."
                } else {
                    "Couldn't load the model — LM Studio doesn't have enough free memory. "
                        + "Unload a model in LM Studio, or lower its context length "
                        + "(My Models → gear)."
                }
            } else if let body {
                "LLM request failed with HTTP \(code): \(body)"
            } else {
                "LLM request failed with HTTP status \(code)"
            }
        case .missingResponse:
            "Missing HTTP response from LLM server"
        case .rateLimited(let retryAfter):
            if let seconds = retryAfter {
                "Rate limited. Retry after \(Int(seconds))s"
            } else {
                "Rate limited. Please retry later"
            }
        case .providerError(let message):
            "LLM provider error: \(message)"
        case .nativeToolCallRejected(let message):
            "The server could not parse the model's tool call: \(message)"
        case .serverRefused(let refusal):
            refusal.userDescription
        case .modelNotServed(let mismatch):
            mismatch.userDescription
        }
    }
}
