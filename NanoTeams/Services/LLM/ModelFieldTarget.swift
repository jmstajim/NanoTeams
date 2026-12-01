import Foundation

/// Where a model field's requests go and the model name they send — what the field's mismatch
/// row compares with what a server that chooses its own model serves (`ServedModelMismatch`,
/// `ServedModelMismatchRow`).
///
/// One type for every field the row sits under — Settings → LLM, Vision, a role's LLM tab, the
/// Autovisor manager's model, team generation and the judges — because the row's question is the
/// same for each: does this server answer to the name this slot SENDS? Each constructor below is
/// the slot's own runtime resolution, so the row compares the bytes the server will see rather
/// than a second, hand-written guess at them.
///
/// `nil` from a constructor means the field names nothing of its own: its requests run on
/// another slot, whose own row already speaks for it — and a "Use" here would CREATE an
/// override the person never made, pinning the field to one model.
nonisolated struct ModelFieldTarget: Equatable, Sendable {
    let provider: LLMProvider
    /// The address, trimmed — the row and the catalog look the server up by it.
    let baseURL: String
    /// The name as the request sends it. Not trimmed where the request does not trim it: Splash
    /// matches the name exactly, so `' local '` must read as a mismatch (`ServedModel.answers`).
    let model: String

    init(provider: LLMProvider, baseURL: String, model: String) {
        self.provider = provider
        self.baseURL = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        self.model = model
    }

    init(_ config: LLMConfig) {
        self.init(provider: config.provider, baseURL: config.baseURLString, model: config.modelName)
    }

    /// An override whose empty fields inherit the GLOBAL slot — a role's, the Autovisor manager's,
    /// team generation's — resolved exactly as a step resolves it
    /// (`LLMExecutionService.resolveEffectiveConfig`). `nil` when it overrides nothing: one a
    /// newer build wrote with a provider this build does not know included, since its requests
    /// run on the global slot here.
    static func inheritingGlobal(_ override: LLMOverride?, global: LLMConfig) -> ModelFieldTarget? {
        guard let override, !override.overridesNothing else { return nil }
        return ModelFieldTarget(
            LLMExecutionService.buildEffectiveConfig(globalConfig: global, roleOverride: override))
    }

    /// A judge's override (`bash`, computer use, MCP). Its empty fields inherit the config of the
    /// role whose call is being judged (`JudgeConfig.applying`), which a settings screen cannot
    /// know — so a judge has a target only when it names its OWN model, and its server is then
    /// the one the judge's model list reads: its own address, else the global one.
    static func judge(_ override: LLMOverride?, global: LLMConfig) -> ModelFieldTarget? {
        guard let model = override?.modelName?.trimmingCharacters(in: .whitespacesAndNewlines),
              !model.isEmpty
        else { return nil }
        return ModelFieldTarget(JudgeConfig.applying(override, to: global))
    }
}

/// How an override slot's empty fields resolve at request time — which `ModelFieldTarget`
/// constructor speaks for it. Stated by each surface that edits one (`LLMOverrideEditor`), with no
/// default: the two resolve differently, and a slot that picked the wrong one would compare its
/// model with a server its requests never reach.
nonisolated enum LLMOverrideInheritance: Equatable, Sendable {
    /// Empty fields take the global slot's value — team generation.
    case global
    /// Empty fields take the calling role's — the `bash`, computer-use and MCP judges.
    case callingRole

    func target(of override: LLMOverride?, global: LLMConfig) -> ModelFieldTarget? {
        switch self {
        case .global: ModelFieldTarget.inheritingGlobal(override, global: global)
        case .callingRole: ModelFieldTarget.judge(override, global: global)
        }
    }
}
