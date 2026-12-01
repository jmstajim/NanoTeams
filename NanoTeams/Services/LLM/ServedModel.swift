import Foundation

// MARK: - ServedModel

/// What a server that CHOOSES its own model (`LLMProvider.modelChosenByServer`) says it serves
/// right now, read off its own listing — one model, under every name a request may give it.
///
/// One type for the two readers of that listing, so they cannot disagree about which names
/// count: the step loop asks the provider client (`LLMClient.servedModel(config:)`) before it
/// pins a tool-calling mode, and the status monitor reads the same listing out of its
/// reachability probe's body (`LLMProvider.servedModel(fromProbeBody:)`) for the mismatch row
/// and the budget surfaces. Both are built by `SplashClient.ModelsResponse.servedModel`.
nonisolated struct ServedModel: Equatable, Hashable, Sendable {
    /// Every name the served model answers to: its own names first, in the server's listing
    /// order, then its aliases in the same order. Never empty.
    let names: [String]
    /// The context window the server serves the model with, when its listing says.
    let contextLength: Int?

    /// `nil` for an empty name list: a server that lists nothing serves nothing, and "it serves
    /// nothing" is not a served model.
    init?(names: [String], contextLength: Int?) {
        let kept = names.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard !kept.isEmpty else { return nil }
        self.names = kept
        self.contextLength = contextLength.flatMap { $0 > 0 ? $0 : nil }
    }

    /// The name to offer a person who must pick one. The tie rule, when several names are
    /// listed and none is the configured one: the FIRST of the model's own names in the
    /// server's listing order — an alias only when the listing carries no own name at all.
    /// `names` is already in that order, so this is its head.
    var suggestedName: String { names[0] }

    /// Whether a request naming `name` is answered by this model — one of its names, exactly as
    /// the request will send it. The wire carries the configured name untrimmed
    /// (`OpenAIChatWire` builds `model` from `config.modelName`), and Splash matches it exactly:
    /// `' local '` is `404 model_not_found` (measured on 1.7.4, 2026-11-30), so a check that
    /// trimmed passed a name the server then refused, and no row offered the fix. A blank name is
    /// answered by none: the server would accept it as "the served model", which is a label this
    /// app never chose.
    func answers(to name: String) -> Bool {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        return names.contains(name)
    }

    /// The refusal a request on `config` meets when this model does not answer to its name, or
    /// `nil` when it does. The ONE place the check is spelled: the step loop, the benchmark
    /// preparer and the mismatch row all read it.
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

/// Why a request on a server that chooses its model is not sent — the step's check and the
/// benchmark preparer read it (`ServedModelReading.refusal(for:)`).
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

    /// What a step's failure records: a model the server does not serve names the slot where it
    /// is changed (`ModelNotServed.remedy(slot:)`). Another server on the address is the
    /// provider-and-address sentence Test Connection shows — that check is reached only on the
    /// global slot's address, since a role override on another server is the pre-flight's.
    func userDescription(slot: ModelNotServed.Slot) -> String {
        switch self {
        case .notServed(let mismatch): mismatch.userDescription(slot: slot)
        case .foreignServer: userDescription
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
