import Foundation

/// Two places for every settings slot that stores an LLM provider: the SHARED key NanoTeams 2.0.0
/// reads, and a SIDE key it never names (DEBTS Q-20, 2026-11-30).
///
/// A value 2.0.0 decodes (`OlderReleaseProviders`) is written to the shared key and empties the
/// side one — both builds read it. Any other value is written to the side key, and the shared key
/// keeps what it holds: 2.0.0's own last value, which 2.0.0 runs on. Reading takes the side key
/// when it holds a value. So while a slot names a provider 2.0.0 does not know, each build keeps
/// its own value for it: what 2.0.0 writes to its key never reaches this build's value, and this
/// build never writes 2.0.0's key — until the person sets the slot here to something 2.0.0
/// decodes, which both builds then read.
///
/// One exception to "keeps what it holds": a shared key holding a value 2.0.0 cannot decode —
/// written by a build of this wave from before the split — is cleared when the side key is
/// written, so 2.0.0 reads its default there instead of sending its wire to that value's server.
///
/// Stateless: the storage is the whole truth, so a slot is never "split" in memory and not on
/// disk. Each slot shape has a reader and a writer — the global and Vision slots (three strings),
/// the JSON-blob slots (role-less overrides, the benchmark target) and the one set (the
/// benchmark sweep's exclusions).
nonisolated enum OlderReleaseSlotStorage {

    // MARK: - Provider slots: three string keys

    /// A provider, address and model as stored — raw strings, so a provider this build does not
    /// know is carried rather than dropped.
    struct ProviderSlot: Codable, Equatable, Sendable {
        var provider: String?
        var baseURLString: String?
        var modelName: String?
    }

    struct ProviderSlotKeys: Sendable {
        let provider: String
        let baseURL: String
        let model: String
        let side: String
    }

    struct ProviderSlotReading: Equatable, Sendable {
        /// The side key's slot, when it holds one that names a provider.
        let side: ProviderSlot?
        /// The shared keys as stored.
        let shared: ProviderSlot
    }

    static func read(_ keys: ProviderSlotKeys, from storage: any ConfigurationStorage) -> ProviderSlotReading {
        let side = storage.data(forKey: keys.side)
            .flatMap { try? JSONDecoder().decode(ProviderSlot.self, from: $0) }
            .flatMap { $0.provider == nil ? nil : $0 }
        return ProviderSlotReading(side: side, shared: shared(keys, in: storage))
    }

    /// Writes `slot` to its place, by the provider it names. Returns the shared slot it CLEARED —
    /// the exception above — so a caller that keeps a memory of slots can keep that one.
    @discardableResult
    static func write(
        _ slot: ProviderSlot, _ keys: ProviderSlotKeys, to storage: any ConfigurationStorage
    ) -> ProviderSlot? {
        if OlderReleaseProviders.decodes(providerRawValue: slot.provider) {
            set(slot.provider, forKey: keys.provider, in: storage)
            set(slot.baseURLString, forKey: keys.baseURL, in: storage)
            set(slot.modelName, forKey: keys.model, in: storage)
            storage.removeObject(forKey: keys.side)
            return nil
        }
        storage.set(try? JSONEncoder().encode(slot), forKey: keys.side)
        let current = shared(keys, in: storage)
        guard !OlderReleaseProviders.decodes(providerRawValue: current.provider) else { return nil }
        for key in [keys.provider, keys.baseURL, keys.model] { storage.removeObject(forKey: key) }
        return current
    }

    /// The address 2.0.0's own value holds while the side key holds this build's.
    static func sharedBaseURLBesideASideValue(
        _ keys: ProviderSlotKeys, in storage: any ConfigurationStorage
    ) -> String? {
        guard storage.data(forKey: keys.side) != nil else { return nil }
        return storage.string(forKey: keys.baseURL)
    }

    private static func shared(_ keys: ProviderSlotKeys, in storage: any ConfigurationStorage) -> ProviderSlot {
        ProviderSlot(
            provider: storage.string(forKey: keys.provider),
            baseURLString: storage.string(forKey: keys.baseURL),
            modelName: storage.string(forKey: keys.model))
    }

    private static func set(_ value: String?, forKey key: String, in storage: any ConfigurationStorage) {
        if let value { storage.set(value, forKey: key) } else { storage.removeObject(forKey: key) }
    }

    // MARK: - Blob slots: one JSON object with a `provider` field

    struct BlobSlotKeys: Sendable {
        let shared: String
        let side: String
    }

    struct BlobSlotReading: Equatable, Sendable {
        let side: Data?
        let shared: Data?

        /// What this build reads, in order: its own value first, then 2.0.0's.
        var candidates: [Data] { [side, shared].compactMap { $0 } }
    }

    static func read(_ keys: BlobSlotKeys, from storage: any ConfigurationStorage) -> BlobSlotReading {
        BlobSlotReading(side: storage.data(forKey: keys.side), shared: storage.data(forKey: keys.shared))
    }

    /// Writes `value` — `nil` clears the slot — to its place, by the provider it names: the
    /// object's `provider` field, which every slot of this shape stores under that name
    /// (`LLMOverride`, `BenchmarkTarget`). A cleared slot is shared: 2.0.0 reads "none" as none.
    static func write(_ value: Data?, _ keys: BlobSlotKeys, to storage: any ConfigurationStorage) {
        guard let value, !OlderReleaseProviders.decodes(providerRawValue: fields(of: value)?.provider) else {
            if let value { storage.set(value, forKey: keys.shared) } else { storage.removeObject(forKey: keys.shared) }
            storage.removeObject(forKey: keys.side)
            return
        }
        storage.set(value, forKey: keys.side)
        if let shared = storage.data(forKey: keys.shared),
           !OlderReleaseProviders.decodes(providerRawValue: fields(of: shared)?.provider) {
            storage.removeObject(forKey: keys.shared)
        }
    }

    /// The address 2.0.0's own value holds while the side key holds this build's.
    static func sharedBaseURLBesideASideValue(
        _ keys: BlobSlotKeys, in storage: any ConfigurationStorage
    ) -> String? {
        guard storage.data(forKey: keys.side) != nil, let shared = storage.data(forKey: keys.shared) else { return nil }
        return fields(of: shared)?.baseURLString
    }

    /// The two fields this type reads in a blob, each on its own: one of the wrong type does not
    /// cost the other.
    private struct Fields: Decodable {
        let provider: String?
        let baseURLString: String?
        enum CodingKeys: String, CodingKey { case provider, baseURLString }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            provider = (try? c.decodeIfPresent(String.self, forKey: .provider)) ?? nil
            baseURLString = (try? c.decodeIfPresent(String.self, forKey: .baseURLString)) ?? nil
        }
    }

    private static func fields(of data: Data) -> Fields? {
        try? JSONDecoder().decode(Fields.self, from: data)
    }

    // MARK: - Set slots: provider raw values

    /// The members stored in either place — raw values, a provider this build does not know
    /// included — once each.
    static func readSet(_ keys: BlobSlotKeys, from storage: any ConfigurationStorage) -> [String] {
        let all = (storage.object(forKey: keys.shared) as? [String] ?? [])
            + (storage.object(forKey: keys.side) as? [String] ?? [])
        var seen: Set<String> = []
        return all.filter { seen.insert($0).inserted }
    }

    /// Each member to its place: the providers 2.0.0 decodes to the shared key (written always,
    /// as 2.0.0 writes it — sorted, possibly empty), the rest to the side key (removed when none).
    static func writeSet(_ members: [String], _ keys: BlobSlotKeys, to storage: any ConfigurationStorage) {
        let unique = Set(members)
        storage.set(
            unique.filter { OlderReleaseProviders.decodes(providerRawValue: $0) }.sorted(),
            forKey: keys.shared)
        let side = unique.filter { !OlderReleaseProviders.decodes(providerRawValue: $0) }.sorted()
        if side.isEmpty { storage.removeObject(forKey: keys.side) } else { storage.set(side, forKey: keys.side) }
    }
}
