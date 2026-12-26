import Foundation

/// A concrete model some settings slot resolves to, in comparison form.
/// `normalizedBase` is folded through `String.normalizedBaseURL` so
/// `http://X:1234/` and `http://x:1234` are one server.
///
/// `provider` is the provider the slot SPEAKS to that server — the same resolution its requests
/// use (an override's own provider, else the global one). It is what lets a caller that acts on a
/// provider's own API — LM Studio's residency listing — ask only the servers a slot treats as that
/// provider's, instead of every address a slot names (until 2026-11-30 the reconcile asked Ollama
/// and Splash servers for LM Studio's `/api/v0/models`).
nonisolated struct ModelSlotReference: Hashable {
    let modelName: String
    let normalizedBase: String
    let provider: LLMProvider
}

/// How persisted settings slots resolve to a concrete (model, server) pair,
/// and which of them still point at a given model.
///
/// This lives on `StoreConfiguration` (GRASP Information Expert) because it
/// owns every slot. A caller-side copy of the enumeration silently rots each
/// time a slot is added — which is exactly how the team-generation, bash-judge
/// and computer-use-judge overrides came to be missed by the model-unload
/// guard while the global/Vision/embedding slots were covered.
extension StoreConfiguration {

    // MARK: - Vision fallback

    /// The server a Vision request actually goes to: the Vision override when
    /// set, otherwise the global server. Trimmed on BOTH branches — the
    /// asymmetric version of this let `"   "` behave as a real value on one
    /// side and as "inherit" on the other (see the I3 note on
    /// `isVisionConfigured`).
    var resolvedVisionBaseURL: String {
        let override = visionBaseURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard override.isEmpty else { return override }
        return llmBaseURLString.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The provider the Vision slot speaks — its own when pinned, else the
    /// global one. Single source of truth shared by `visionLLMConfig`
    /// (request time), the Vision card's model-list fetches, and the
    /// model-switch residency hook.
    var resolvedVisionProvider: LLMProvider {
        visionProvider ?? llmProvider
    }

    /// Resolves a raw Vision model-name field through the empty→global
    /// fallback. Takes the value as a parameter rather than reading
    /// `visionModelName` so the model-switch hook can resolve the OLD value
    /// (which is no longer in the configuration) through the identical chain.
    func resolvedVisionModel(for raw: String) -> String {
        let override = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard override.isEmpty else { return override }
        if resolvedVisionProvider.modelChosenByServer,
           resolvedVisionProvider != llmProvider
           || resolvedVisionBaseURL.normalizedBaseURL != llmBaseURLString.normalizedBaseURL
        {
            return ""
        }
        return llmModelName.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Auto-selecting a server-chosen model

    /// Updates every persisted settings slot pointing at `(provider, baseURL)` whose configured
    /// model is not answered by `served` to `served.suggestedName`, when `provider` chooses its
    /// own model (`LLMProvider.modelChosenByServer`).
    ///
    /// Preserves:
    /// - valid aliases (`served.answers(to: current) == true`),
    /// - kept settings from a newer build (`unreadableGlobalSlot`, `unreadableVisionSlot`,
    ///   `LLMOverride.unreadable`, `unreadableStoredBenchmarkTarget`),
    /// - inheritance (a Vision slot or override that overrides nothing stays blank/`nil` and
    ///   follows the global or calling role's slot automatically; an endpoint-only override on
    ///   a different server than global fills its own model so it never displays the other
    ///   server's name after a restart).
    func adoptServedModel(_ served: ServedModel, baseURL: String, provider: LLMProvider) {
        let normalized = baseURL.normalizedBaseURL
        guard provider.modelChosenByServer, !normalized.isEmpty else { return }
        noteServedModelVision(served, baseURL: baseURL, provider: provider)
        onServedModelAdopted?(served, baseURL, provider)

        let globalMatches = unreadableGlobalSlot == nil
            && llmProvider == provider
            && llmBaseURLString.normalizedBaseURL == normalized
        if globalMatches, !served.answers(to: llmModelName) {
            llmModelName = served.suggestedName
        }

        adoptVisionServedModelIfEligible(
            served, normalizedBase: normalized, provider: provider, globalMatches: globalMatches
        )

        let overrideKeyPaths: [ReferenceWritableKeyPath<StoreConfiguration, LLMOverride?>] = [
            \.teamGenLLMOverride,
            \.bashJudgeLLMOverride,
            \.computerUseJudgeLLMOverride,
            \.mcpJudgeLLMOverride,
            \.macOSJudgeLLMOverride,
        ]
        for keyPath in overrideKeyPaths {
            adoptServedModel(
                served,
                normalizedBaseURL: normalized,
                provider: provider,
                globalMatches: globalMatches,
                inOverride: keyPath)
        }

        adoptBenchmarkServedModel(served, baseURL: baseURL, provider: provider)
    }

    private func adoptVisionServedModelIfEligible(
        _ served: ServedModel,
        normalizedBase: String,
        provider: LLMProvider,
        globalMatches: Bool
    ) {
        guard visionEnabled,
              served.vision == true,
              unreadableVisionSlot == nil,
              resolvedVisionProvider == provider,
              resolvedVisionBaseURL.normalizedBaseURL == normalizedBase else { return }
        let namesModel = !visionModelName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if namesModel {
            if !served.answers(to: visionModelName) {
                visionModelName = served.suggestedName
            }
            return
        }
        let namesEndpoint = visionProvider != nil
            || !visionBaseURLString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if namesEndpoint, !globalMatches {
            visionModelName = served.suggestedName
        }
    }

    /// Updates only `benchmarkTarget` when it points at `(provider, baseURL)` and is not answered
    /// by `served`, leaving unreadable newer-build targets and active app LLM settings untouched.
    func adoptBenchmarkServedModel(_ served: ServedModel, baseURL: String, provider: LLMProvider) {
        let normalized = baseURL.normalizedBaseURL
        guard provider.modelChosenByServer,
              !normalized.isEmpty,
              unreadableStoredBenchmarkTarget == nil,
              var target = benchmarkTarget,
              target.provider == provider,
              target.baseURLString.normalizedBaseURL == normalized,
              !served.answers(to: target.modelName)
        else { return }
        target.modelName = served.suggestedName
        benchmarkTarget = target
    }

    private func adoptServedModel(
        _ served: ServedModel,
        normalizedBaseURL normalized: String,
        provider: LLMProvider,
        globalMatches: Bool,
        inOverride keyPath: ReferenceWritableKeyPath<StoreConfiguration, LLMOverride?>
    ) {
        guard let override = self[keyPath: keyPath], !override.overridesNothing else { return }
        let effectiveProvider = override.provider ?? llmProvider
        let effectiveURL = (Self.nonBlank(override.baseURLString) ?? llmBaseURLString).normalizedBaseURL
        guard effectiveProvider == provider, effectiveURL == normalized else { return }

        if let model = override.modelName {
            guard !served.answers(to: model) else { return }
            writeOverride(keyPath, \.modelName, Optional(served.suggestedName))
        } else if !globalMatches {
            writeOverride(keyPath, \.modelName, Optional(served.suggestedName))
        }
    }

    // MARK: - Servers the app may dial

    /// Every LLM server base URL a setting NAMES — switched on or not, since switching one on
    /// dials it at once. What the `bash` sandbox reserves the local ports of
    /// (`NTMSOrchestrator.seatbeltLLMServerPorts`, which adds the roles' own overrides from
    /// teams.json); a blank override inherits the global URL, which is already in the list.
    ///
    /// Named means a setting holds it: the global slot's EFFECTIVE address — a fresh install's
    /// included, whose address is its provider's default and which the app talks to from the
    /// first poll; every address the provider memory holds (each provider the person switched
    /// away from) and every address confirmed on the benchmark sweep; the benchmark target's;
    /// the Vision, judge and team-generation overrides'; the embedding server while a setting
    /// names one (`namedEmbeddingConfig`); a slot a newer build wrote with a provider this
    /// one does not know; and NanoTeams 2.0.0's own value of every slot whose value here names a
    /// provider 2.0.0 does not know (`olderReleaseBaseURLStrings`, DEBTS Q-20). NOT a provider's default that none of these holds: a default is a
    /// proposal until a setting names it (rule #411) — until 2026-11-30 every provider's was
    /// appended, so adding Splash closed `127.0.0.1:8000` to every role's `bash` on every
    /// install. The accepted cost, stated to the owner: a role can reach an Ollama or Splash
    /// installed on this Mac that no setting names. The set never drops an address the app
    /// sends prompts to — and a request still reserves its port as it is sent
    /// (`LoopbackPortReservations.reserve(forRequestTo:)`).
    var llmServerBaseURLStrings: [String] {
        var urls = [llmBaseURLString] + rememberedLLMEndpointURLs
        urls += [benchmarkTarget?.baseURLString, visionBaseURLString, namedEmbeddingConfig?.baseURLString]
            .compactMap { $0 }
        urls += [bashJudgeLLMOverride, computerUseJudgeLLMOverride, mcpJudgeLLMOverride, macOSJudgeLLMOverride, teamGenLLMOverride]
            .compactMap { $0?.namedBaseURLString }
        urls += [
            unreadableGlobalSlot?.baseURLString, unreadableVisionSlot?.baseURLString,
            unreadableBenchmarkTargetBaseURLString,
        ].compactMap { $0 }
        urls += olderReleaseBaseURLStrings
        return urls.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    /// The embedding server a setting names: the one the person chose, or — while exploratory
    /// search, the one feature that sends it requests, is on — the built-in default it then
    /// talks to. `nil` when neither holds: an install that never turned the feature on names no
    /// embedding server, and the default is LM Studio's own address, which must be neither
    /// reserved nor dialled for a person who runs another provider (rule #411).
    var namedEmbeddingConfig: EmbeddingConfig? {
        if let exploratorySearchEmbeddingConfig { return exploratorySearchEmbeddingConfig }
        return exploratorySearchEnabled ? effectiveEmbeddingConfig : nil
    }

    // MARK: - Slot references

    /// Every (model, server) pair a chat request could target from persisted
    /// settings. Order is irrelevant — callers only ever test membership.
    ///
    /// Deliberately excludes per-role overrides: those live in `teams.json`,
    /// not in settings, so the orchestrator contributes them separately from
    /// the work-folder snapshot.
    func referencedModelSlots(mcpJudgeIsActive: Bool) -> Set<ModelSlotReference> {
        var slots = chatModelSlots(mcpJudgeIsActive: mcpJudgeIsActive)
        slots.insert(Self.embeddingSlot(effectiveEmbeddingConfig))
        return slots
    }

    /// The slots whose servers the residency reconcile may LIST: every chat slot, and the
    /// embedding slot only while a setting names it (`namedEmbeddingConfig`). Narrower than
    /// `referencedModelSlots` on purpose — that set guards unloads and deletions, where an extra
    /// slot only ever keeps a model, while a listing is a request: the default embedding slot is
    /// LM Studio's default address, and until 2026-11-30 every reconcile asked it for
    /// `/api/v0/models` on an install that runs Ollama or Splash, reserving its port for the
    /// whole process as it did (rule #411).
    func residencyListingSlots(mcpJudgeIsActive: Bool) -> Set<ModelSlotReference> {
        var slots = chatModelSlots(mcpJudgeIsActive: mcpJudgeIsActive)
        if let named = namedEmbeddingConfig { slots.insert(Self.embeddingSlot(named)) }
        return slots
    }

    /// The embedding slot carries no provider because it has one: embeddings are requested
    /// through LM Studio's client and loaded through LM Studio's lifecycle
    /// (`LMStudioEmbeddingClient`, `EmbeddingModelLifecycleService`), whatever the address.
    private static func embeddingSlot(_ embedding: EmbeddingConfig) -> ModelSlotReference {
        ModelSlotReference(
            modelName: embedding.modelName,
            normalizedBase: embedding.baseURLString.normalizedBaseURL,
            provider: .lmStudio)
    }

    /// Every slot but the embedding one.
    private func chatModelSlots(mcpJudgeIsActive: Bool) -> Set<ModelSlotReference> {
        var slots: Set<ModelSlotReference> = [
            ModelSlotReference(
                modelName: llmModelName.trimmingCharacters(in: .whitespacesAndNewlines),
                normalizedBase: llmBaseURLString.normalizedBaseURL,
                provider: llmProvider
            )
        ]

        if let vision = visionLLMConfig, !vision.modelName.isEmpty {
            slots.insert(ModelSlotReference(
                modelName: vision.modelName,
                normalizedBase: vision.baseURLString.normalizedBaseURL,
                provider: vision.provider
            ))
        }

        // Judge overrides count only while their judge would actually be
        // consulted. A disabled feature's model is not "referenced" — keeping
        // it resident is the accumulation this reconciler exists to stop, and
        // it is the same rule Vision already gets for free via
        // `visionLLMConfig`'s `isVisionConfigured` gate.
        if bashJudgeIsActive { insertOverrideSlot(bashJudgeLLMOverride, into: &slots) }
        if computerUseJudgeIsActive { insertOverrideSlot(computerUseJudgeLLMOverride, into: &slots) }
        if mcpJudgeIsActive { insertOverrideSlot(mcpJudgeLLMOverride, into: &slots) }
        if macOSJudgeIsActive { insertOverrideSlot(macOSJudgeLLMOverride, into: &slots) }
        // Team generation has no on/off toggle — a configured override is
        // always a live slot.
        insertOverrideSlot(teamGenLLMOverride, into: &slots)

        // The benchmark's target model. Added 2026-08-25: it carries its own model name and
        // base URL and belonged to NO slot list, so deleting a model the benchmark targets
        // produced no warning at all — in either namespace, and even on an exact match. This
        // enumeration is the SSOT precisely so that omission is impossible to repeat.
        if let benchmarkTarget, !benchmarkTarget.modelName.isEmpty {
            slots.insert(ModelSlotReference(
                modelName: benchmarkTarget.modelName,
                normalizedBase: benchmarkTarget.baseURLString.normalizedBaseURL,
                provider: benchmarkTarget.provider
            ))
        }

        return slots
    }

    /// The bash judge model is used by the Auto approval path AND by the
    /// "Ask AI" advisory on the MANUAL approval card
    /// (`BashAdviceService.advise`), so gating on `.auto` alone would unload a
    /// model Manual and Semi-automatic actively use. Only two things really
    /// retire it: bash off entirely, or the LLM judge switched off
    /// (`!bashJudgeEnabled`).
    private var bashJudgeIsActive: Bool {
        bashMode != .off && bashJudgeEnabled
    }

    /// Same shape for the computer-use judge.
    private var computerUseJudgeIsActive: Bool {
        computerUseMode == .auto && computerUseJudgeEnabled
    }

    /// The macOS integration judge serves both Auto Judge axes and "Ask AI" on held cards.
    private var macOSJudgeIsActive: Bool {
        macOSIntegrationsPolicy.isJudgeActive
    }

    private func insertOverrideSlot(
        _ override: LLMOverride?, into slots: inout Set<ModelSlotReference>
    ) {
        if let slot = resolvedOverrideSlot(override) { slots.insert(slot) }
    }

    /// True when some settings slot still resolves to this (base, model) pair.
    /// Such a model must survive a sibling slot's switch — unloading it would
    /// break the slot that still points at it.
    func referencesModel(_ model: String, base: String, mcpJudgeIsActive: Bool = false) -> Bool {
        let normalizedBase = base.normalizedBaseURL
        return referencedModelSlots(mcpJudgeIsActive: mcpJudgeIsActive).contains { slot in
            slot.normalizedBase == normalizedBase
                && ChatModelEnsurer.sameModel(slot.modelName, model)
        }
    }

    /// Resolves an `LLMOverride` slot against the global config. An unset (or
    /// blank) field means "inherit the global value".
    ///
    /// Note the blank-field handling is deliberately WIDER than
    /// `LLMExecutionService.buildEffectiveConfig`, which nil-coalesces and so
    /// would send a literal empty model name. Treating blank as "inherit" here
    /// can only ever add a slot, i.e. skip an unload — the safe direction for
    /// a guard whose failure mode is killing a live request.
    private func resolvedOverrideSlot(_ override: LLMOverride?) -> ModelSlotReference? {
        guard let override, !override.overridesNothing else { return nil }
        let provider = override.provider ?? llmProvider
        let base = Self.inherited(override.baseURLString, fallback: llmBaseURLString)
        let trimmedModel = override.modelName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let model: String
        if trimmedModel.isEmpty,
           provider.modelChosenByServer,
           provider != llmProvider || base.normalizedBaseURL != llmBaseURLString.normalizedBaseURL
        {
            model = ""
        } else {
            model = trimmedModel.isEmpty ? llmModelName.trimmingCharacters(in: .whitespacesAndNewlines) : trimmedModel
        }
        guard !model.isEmpty else { return nil }
        return ModelSlotReference(
            modelName: model, normalizedBase: base.normalizedBaseURL,
            provider: provider)
    }

    private static func inherited(_ value: String?, fallback: String) -> String {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty
            ? fallback.trimmingCharacters(in: .whitespacesAndNewlines)
            : trimmed
    }
}
