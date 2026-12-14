import Foundation

// MARK: - ServedModel

/// What a server that CHOOSES its own model (`LLMProvider.modelChosenByServer`) says it serves
/// right now, read off its own listing — one model, under every name a request may give it.
///
/// One type for the two readers of that listing, so they cannot disagree about which names
/// count: runtime resolution asks the provider client (`LLMClient.servedModel(config:)`) before a
/// step pins a tool-calling mode or a one-shot call streams, and the status monitor reads the same
/// listing out of its reachability probe's body (`LLMProvider.servedModel(fromProbeBody:)`) to
/// auto-select the served model and update budget caches. Both are built by
/// `SplashClient.ModelsResponse.servedModel`.
nonisolated struct ServedModel: Equatable, Hashable, Sendable {
    /// Every name the served model answers to: its own names first, in the server's listing
    /// order, then its aliases in the same order. Never empty.
    let names: [String]
    /// The context window the server serves the model with, when its listing says.
    let contextLength: Int?
    /// Whether the served model supports vision inputs, when the server's listing says.
    let vision: Bool?

    /// `nil` for an empty name list: a server that lists nothing serves nothing, and "it serves
    /// nothing" is not a served model.
    init?(names: [String], contextLength: Int?, vision: Bool? = nil) {
        let kept = names.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard !kept.isEmpty else { return nil }
        self.names = kept
        self.contextLength = contextLength.flatMap { $0 > 0 ? $0 : nil }
        self.vision = vision
    }

    /// The name to select when auto-following the server. The tie rule, when several names are
    /// listed and none is the configured one: the FIRST of the model's own names in the
    /// server's listing order — an alias only when the listing carries no own name at all.
    /// `names` is already in that order, so this is its head.
    var suggestedName: String { names[0] }

    /// The model name a request or slot should carry for this server: `configured` when this model
    /// already answers to it (its own name or an alias, exact bytes), otherwise `suggestedName`.
    func resolvedModelName(for configured: String) -> String {
        answers(to: configured) ? configured : suggestedName
    }

    /// Whether a request naming `name` is answered by this model — one of its names, exactly as
    /// the request will send it. The wire carries the configured name untrimmed
    /// (`OpenAIChatWire` builds `model` from `config.modelName`), and Splash matches it exactly:
    /// `' local '` is `404 model_not_found` (measured on 1.7.4, 2026-11-30), so a check that
    /// trimmed passed a name the server then refused instead of replacing it. A blank name is
    /// answered by none: the server would accept it as "the served model", so a blank slot
    /// resolves to `suggestedName` rather than sending an empty label.
    func answers(to name: String) -> Bool {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        return names.contains(name)
    }

    /// The refusal a request on `config` meets when this model does not answer to its name, or
    /// `nil` when it does. Read by `BenchmarkResidencyPreparer` so a planned benchmark entry never
    /// measures a different model under the old name.
    func mismatch(for config: LLMConfig) -> ModelNotServed? {
        guard !answers(to: config.modelName) else { return nil }
        return ModelNotServed(
            provider: config.provider, baseURLString: config.baseURLString,
            requested: config.modelName, served: names)
    }
}

// MARK: - What the server said

/// What a server that chooses its model said when asked what it serves — three answers, because
/// "it serves another model", "another server answered" and "nothing was learned" call for three
/// different things.
nonisolated enum ServedModelReading: Equatable, Sendable {
    /// The server's own listing: this is what it serves.
    case served(ServedModel)
    /// A 2xx on the listing route that is not this provider's own listing
    /// (`LLMProvider.isOwnReachabilityAnswer`) — another server on the address. Definitive, unlike
    /// `.unknown`: LM Studio and Ollama both serve that route, and a request sent anyway would run
    /// on them under this provider's name.
    case foreignServer
    /// Nothing learned: no answer, a refusal (the request then meets the same one), or a provider
    /// whose request names the model.
    case unknown

    var model: ServedModel? {
        if case .served(let model) = self { return model }
        return nil
    }

    /// The refusal a request on `config` would meet, judged against this reading — `nil` when it
    /// may be sent. `.unknown` is never a refusal: a transient on the listing must not become a
    /// permanent failure claiming a fact nobody observed, and the server then judges the request
    /// itself.
    func refusal(for config: LLMConfig) -> ServedModelRefusal? {
        switch self {
        case .served(let model):
            return model.mismatch(for: config).map(ServedModelRefusal.notServed)
        case .foreignServer:
            return .foreignServer(provider: config.provider, baseURLString: config.baseURLString)
        case .unknown:
            return nil
        }
    }
}

/// Why a benchmark target on a server that chooses its model is rejected before running
/// (`ServedModelReading.refusal(for:)`).
nonisolated enum ServedModelRefusal: Equatable, Sendable {
    /// The server serves another model.
    case notServed(ModelNotServed)
    /// The address answers, but not as `provider`.
    case foreignServer(provider: LLMProvider, baseURLString: String)

    /// What the person reads, without a slot.
    var userDescription: String {
        switch self {
        case .notServed(let mismatch): mismatch.userDescription
        case .foreignServer(let provider, let baseURLString): provider.notThisServerMessage(baseURL: baseURLString)
        }
    }
}

// MARK: - Auto-resolving for a request

nonisolated extension LLMClient {

    /// On a provider whose server chooses the model (`LLMProvider.modelChosenByServer`), replaces
    /// `config.modelName` with what the server currently serves unless `config.modelName` already
    /// matches one of its names or aliases (exact bytes). Rejects another server answering on the
    /// address; leaves `config` unchanged when the listing cannot be read (`.unknown`) or when the
    /// provider's request names the model.
    func resolvingServedModel(for config: LLMConfig) async throws -> LLMConfig {
        guard config.provider.modelChosenByServer else { return config }
        switch await servedModel(config: config) {
        case .served(let model):
            var resolved = config
            resolved.modelName = model.resolvedModelName(for: config.modelName)
            return resolved
        case .foreignServer:
            throw LLMClientError.providerError(
                config.provider.notThisServerMessage(baseURL: config.baseURLString))
        case .unknown:
            return config
        }
    }
}

// MARK: - Reading it out of a probe

nonisolated extension LLMProvider {

    /// What a 2xx body on `reachabilityProbePath` says about the model this provider's server
    /// CHOSE, or `nil` — for a provider whose request names the model (LM Studio, Ollama: their
    /// listings are catalogues, not a statement of what answers), and for a body that is not this
    /// provider's own (`isOwnReachabilityAnswer`).
    ///
    /// The probe already fetched this body to judge reachability; reading it again here is what
    /// lets the status monitor publish the served model without a second request.
    func servedModel(fromProbeBody body: Data) -> ServedModel? {
        switch self {
        case .lmStudio, .ollama: return nil
        case .splash: return SplashClient.splashListing(from: body)?.servedModel
        }
    }
}
