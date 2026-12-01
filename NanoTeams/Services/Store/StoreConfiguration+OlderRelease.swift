import Foundation

/// How each settings slot that stores an LLM provider LOADS from its two places — the key
/// NanoTeams 2.0.0 reads and the side key beside it (`OlderReleaseSlotStorage`, DEBTS Q-20).
/// Pure functions of what was read, so the rule is testable without a launch.
///
/// The order is the same for every slot: this build's own value in the side key first; then the
/// shared key. A side value naming a provider THIS build does not know is a still newer build's:
/// it is kept unread (`UnreadableProviderSlot`, `LLMOverride.unreadable`) and the slot runs on what
/// this build can read.
extension StoreConfiguration {

    struct LoadedGlobalSlot: Equatable {
        let provider: LLMProvider
        let baseURLString: String
        let modelName: String
        let unreadable: UnreadableProviderSlot?
        /// 2.0.0's own slot while this build's is in the side key (`olderReleaseGlobalSlot`).
        let olderRelease: OlderReleaseSlotStorage.ProviderSlot?
    }

    /// The global slot. A newer build's value in the side key falls back to the shared keys — the
    /// last slot an older build could read — and a shared provider this build does not know falls
    /// back to the default provider on ITS remembered endpoint, never on the stored address.
    static func loadGlobalSlot(
        _ reading: OlderReleaseSlotStorage.ProviderSlotReading, memory: [String: ProviderEndpoint]
    ) -> LoadedGlobalSlot {
        if let side = reading.side, let provider = side.provider.flatMap(LLMProvider.init(rawValue:)) {
            return LoadedGlobalSlot(
                provider: provider,
                baseURLString: side.baseURLString ?? provider.defaultBaseURL,
                modelName: side.modelName ?? provider.defaultModel,
                unreadable: nil,
                olderRelease: olderReleaseGlobalSlot(asStored: reading.shared))
        }
        let keptFromSide = reading.side.flatMap(unreadable(_:))
        let shared = reading.shared
        if let raw = shared.provider, LLMProvider(rawValue: raw) == nil {
            let fallback = defaultLLMProvider
            let remembered = memory[fallback.rawValue]
            return LoadedGlobalSlot(
                provider: fallback,
                baseURLString: nonBlank(remembered?.url) ?? fallback.defaultBaseURL,
                modelName: nonBlank(remembered?.model) ?? fallback.defaultModel,
                unreadable: keptFromSide ?? unreadable(shared),
                olderRelease: nil)
        }
        let provider = shared.provider.flatMap(LLMProvider.init(rawValue:)) ?? defaultLLMProvider
        return LoadedGlobalSlot(
            provider: provider,
            baseURLString: shared.baseURLString ?? provider.defaultBaseURL,
            modelName: shared.modelName ?? provider.defaultModel,
            unreadable: keptFromSide,
            olderRelease: nil)
    }

    /// 2.0.0's global slot as 2.0.0 RUNS it: the provider it falls back to when the key stores
    /// none (`OlderReleaseProviders.globalSlotProvider`), the address and model as stored — a
    /// missing one is that provider's default, which the flip's blank-is-default rule restores.
    /// Compared and kept by provider (`rememberedEndpoint`, `keepInMemory`), so a slot read as
    /// stored — provider `nil` — matched no provider and was never kept (2.1.0 audit, 2026-11-30).
    static func olderReleaseGlobalSlot(
        asStored shared: OlderReleaseSlotStorage.ProviderSlot
    ) -> OlderReleaseSlotStorage.ProviderSlot {
        var slot = shared
        slot.provider = OlderReleaseProviders.globalSlotProvider(storedRawValue: shared.provider).rawValue
        return slot
    }

    struct LoadedVisionSlot: Equatable {
        let provider: LLMProvider?
        let baseURLString: String
        let modelName: String
        let unreadable: UnreadableProviderSlot?
    }

    /// The Vision slot. A shared provider this build does not know inherits the global slot
    /// WHOLE — its address and model are that provider's — never the global provider spoken to
    /// the unknown one's server.
    static func loadVisionSlot(_ reading: OlderReleaseSlotStorage.ProviderSlotReading) -> LoadedVisionSlot {
        if let side = reading.side, let provider = side.provider.flatMap(LLMProvider.init(rawValue:)) {
            return LoadedVisionSlot(
                provider: provider, baseURLString: side.baseURLString ?? "", modelName: side.modelName ?? "",
                unreadable: nil)
        }
        let keptFromSide = reading.side.flatMap(unreadable(_:))
        let shared = reading.shared
        if let raw = shared.provider, LLMProvider(rawValue: raw) == nil {
            return LoadedVisionSlot(
                provider: nil, baseURLString: "", modelName: "", unreadable: keptFromSide ?? unreadable(shared))
        }
        return LoadedVisionSlot(
            provider: shared.provider.flatMap(LLMProvider.init(rawValue:)),
            baseURLString: shared.baseURLString ?? "",
            modelName: shared.modelName ?? "",
            unreadable: keptFromSide)
    }

    /// A settings override (team generation, the three judges): the side key's, else the shared
    /// key's — the first that decodes to an override. A newer build's override in the side key
    /// decodes as kept-unread (`LLMOverride.unreadable`): the slot then overrides nothing and the
    /// override is written back whole, as an unreadable override in the shared key always was.
    static func loadOverride(_ reading: OlderReleaseSlotStorage.BlobSlotReading) -> LLMOverride? {
        for data in reading.candidates {
            if let decoded = try? JSONCoderFactory.makeDateDecoder().decode(LLMOverride.self, from: data),
               !decoded.isEmpty {
                return decoded
            }
        }
        return nil
    }

    /// The benchmark target, and the stored target this build cannot read, if one is kept: the
    /// side key's first (a newer build's), else an undecodable shared one. The target falls back
    /// to the shared key's when the side key's does not decode.
    static func loadBenchmarkTarget(
        _ reading: OlderReleaseSlotStorage.BlobSlotReading
    ) -> (target: BenchmarkTarget?, unreadable: Data?) {
        func decode(_ data: Data) -> BenchmarkTarget? {
            try? JSONCoderFactory.makeDateDecoder().decode(BenchmarkTarget.self, from: data)
        }
        if let side = reading.side, let target = decode(side) { return (target, nil) }
        let shared = reading.shared.flatMap(decode)
        return (shared, reading.side ?? (shared == nil ? reading.shared : nil))
    }

    private static func unreadable(_ slot: OlderReleaseSlotStorage.ProviderSlot) -> UnreadableProviderSlot? {
        slot.provider.map {
            UnreadableProviderSlot(providerRawValue: $0, baseURLString: slot.baseURLString, modelName: slot.modelName)
        }
    }
}
