import Foundation

/// Per-role LLM configuration override within a team.
/// If a field is nil, the global default is used for that field.
///
/// Deliberately carries NO generation parameters (maxTokens / temperature /
/// samplers): the server's per-model config is the single source of truth for
/// sampling. Legacy `teams.json` files that still contain those keys decode
/// fine — unknown keys are ignored (pinned by `LLMOverrideTests`).
nonisolated struct LLMOverride: Codable, Hashable {
    /// Writing any of the three fields is a change the person made, so it drops what a newer
    /// build stored here (`unreadable`) — the one place that rule lives, whatever edits it.
    var baseURLString: String? {
        didSet { unreadable = nil }
    }
    var modelName: String? {
        didSet { unreadable = nil }
    }
    /// Which API family the override server speaks. `nil` = inherit the
    /// global provider. Set this when the override URL points at a different
    /// provider than the global one (e.g. global chat on LM Studio, one role
    /// on an Ollama server) — without it the client would speak the wrong
    /// wire format to the override server.
    var provider: LLMProvider? {
        didSet { unreadable = nil }
    }

    /// An override a newer build wrote with a provider this build does not know, as it was
    /// stored. Its address and model are THAT provider's, so the three fields above read `nil`
    /// — the slot runs on the global config whole, never the global provider spoken to the
    /// unknown one's server — and encoding writes this back unchanged, so saving teams.json or a
    /// judge setting here loses nothing the newer build needs. Gone the moment the person sets a
    /// field.
    private(set) var unreadable: Unreadable?

    nonisolated struct Unreadable: Hashable {
        let provider: String
        let baseURLString: String?
        let modelName: String?
    }

    /// True when there is nothing to persist — the slot holds no override. An override kept for
    /// a newer build is not empty: dropping it as "no override" would lose it on the next save.
    var isEmpty: Bool {
        overridesNothing && unreadable == nil
    }

    /// True when a request resolves exactly as with no override: no field is set. What the
    /// resolvers read (`LLMExecutionService.resolveEffectiveConfig`, the residency and deletion
    /// guards) — an override kept for a newer build overrides nothing here, so a step of its role
    /// runs on, and is attributed to, the global slot.
    var overridesNothing: Bool {
        baseURLString == nil && modelName == nil && provider == nil
    }

    /// The address this override names, for a caller that reserves rather than dials it — the
    /// one a newer build stored included, since that build sends prompts there
    /// (`StoreConfiguration.llmServerBaseURLStrings`).
    var namedBaseURLString: String? {
        baseURLString ?? unreadable?.baseURLString
    }

    /// True when the URL field is non-nil and non-empty after trimming. Used
    /// by the override-card UIs to seed the "Override server URL & API token"
    /// sub-toggle from persisted state.
    var hasServerOverride: Bool {
        baseURLString.nonEmptyTrimmed != nil
    }

    /// True when the model field is non-nil and non-empty after trimming.
    /// Used by the override-card UIs to seed the "Override model" sub-toggle
    /// from persisted state.
    var hasModelOverride: Bool {
        modelName.nonEmptyTrimmed != nil
    }

    private enum CodingKeys: String, CodingKey {
        case baseURLString, modelName, provider
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let baseURLString = try container.decodeIfPresent(String.self, forKey: .baseURLString)
        let modelName = try container.decodeIfPresent(String.self, forKey: .modelName)
        // Type garbage (hand-edited teams.json putting a number here) decodes as nil = inherit
        // global: failing the whole team decode would be far too harsh — the three-file store
        // treats any decode failure as corruption and wipes + re-bootstraps.
        let rawProvider = (try? container.decodeIfPresent(String.self, forKey: .provider)) ?? nil
        if let rawProvider, LLMProvider(rawValue: rawProvider) == nil {
            // A provider value this build does not know — a newer build's. Until 2026-11-30 this
            // decoded as nil and kept the address and model, so the role spoke the GLOBAL
            // provider's wire to the unknown provider's server, and the next teams.json write
            // dropped the provider for good.
            self.unreadable = Unreadable(
                provider: rawProvider, baseURLString: baseURLString, modelName: modelName)
            return
        }
        self.baseURLString = baseURLString
        self.modelName = modelName
        self.provider = rawProvider.flatMap(LLMProvider.init(rawValue:))
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        if let unreadable {
            try container.encodeIfPresent(unreadable.baseURLString, forKey: .baseURLString)
            try container.encodeIfPresent(unreadable.modelName, forKey: .modelName)
            try container.encode(unreadable.provider, forKey: .provider)
            return
        }
        try container.encodeIfPresent(baseURLString, forKey: .baseURLString)
        try container.encodeIfPresent(modelName, forKey: .modelName)
        try container.encodeIfPresent(provider, forKey: .provider)
    }

    init(
        baseURLString: String? = nil,
        modelName: String? = nil,
        provider: LLMProvider? = nil
    ) {
        self.baseURLString = baseURLString
        self.modelName = modelName
        self.provider = provider
    }
}

nonisolated extension Optional where Wrapped == String {
    /// Trimmed value when present and non-blank, otherwise `nil`.
    /// Shared by Domain types that normalize optional text fields.
    var nonEmptyTrimmed: String? {
        guard let trimmed = self?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}
