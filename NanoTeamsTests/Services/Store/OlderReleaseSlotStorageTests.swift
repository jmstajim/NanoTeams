import XCTest

@testable import NanoTeams

/// The two places of a provider-naming settings slot, read and written directly (DEBTS Q-20).
/// The round trips through 2.0.0 live in `OlderReleaseRoundTripTests`; these pin the rule itself
/// and its edges.
final class OlderReleaseSlotStorageTests: XCTestCase {

    private var storage: InMemoryConfigurationStorage!

    override func setUp() {
        super.setUp()
        storage = InMemoryConfigurationStorage()
    }

    override func tearDown() {
        storage = nil
        super.tearDown()
    }

    private let keys = OlderReleaseSlotStorage.ProviderSlotKeys(
        provider: "p", baseURL: "u", model: "m", side: "side")
    private let blob = OlderReleaseSlotStorage.BlobSlotKeys(shared: "shared", side: "side")

    // MARK: - The list

    /// The set is 2.0.0's, frozen: a provider this build adds is outside it, and so is one this
    /// build does not know. "No provider" — a slot that inherits — is what 2.0.0 reads as none.
    func testTheListIsWhat200Decodes() {
        XCTAssertEqual(OlderReleaseProviders.decodable, [.lmStudio, .ollama])
        XCTAssertTrue(OlderReleaseProviders.decodes(providerRawValue: nil))
        XCTAssertTrue(OlderReleaseProviders.decodes(providerRawValue: "lmStudio"))
        XCTAssertTrue(OlderReleaseProviders.decodes(providerRawValue: "ollama"))
        XCTAssertFalse(OlderReleaseProviders.decodes(providerRawValue: "splash"))
        XCTAssertFalse(OlderReleaseProviders.decodes(providerRawValue: "warpdrive"))
        XCTAssertFalse(OlderReleaseProviders.decodes(providerRawValue: ""))
        XCTAssertFalse(OlderReleaseProviders.decodes(providerRawValue: "LMStudio"), "2.0.0 decodes raw values exactly")
        for provider in LLMProvider.allCases where !OlderReleaseProviders.decodable.contains(provider) {
            XCTAssertFalse(OlderReleaseProviders.decodes(providerRawValue: provider.rawValue), provider.rawValue)
        }
    }

    /// The provider 2.0.0 RUNS its global slot on: the stored one when it decodes it, else LM
    /// Studio (`52e4397a:StoreConfiguration.swift:1083-1085`) — no key, an empty string, a
    /// provider it does not know, a raw value spelled in another case.
    func testTheGlobalSlotProvider_is200sFallbackForEverythingItDoesNotDecode() {
        XCTAssertEqual(OlderReleaseProviders.globalSlotFallback, .lmStudio)
        XCTAssertEqual(OlderReleaseProviders.globalSlotProvider(storedRawValue: "ollama"), .ollama)
        XCTAssertEqual(OlderReleaseProviders.globalSlotProvider(storedRawValue: "lmStudio"), .lmStudio)
        for stored in [nil, "", "splash", "warpdrive", "Ollama"] as [String?] {
            XCTAssertEqual(
                OlderReleaseProviders.globalSlotProvider(storedRawValue: stored), .lmStudio, stored ?? "nil")
        }
    }

    /// 2.0.0's slot beside a side value is read as 2.0.0 runs it: the provider filled in, the
    /// address and model left as stored (a missing one restores as that provider's default).
    @MainActor
    func testTheOlderReleaseGlobalSlot_fillsTheProviderOnly() async {
        let read = StoreConfiguration.loadGlobalSlot(
            .init(side: .init(provider: "splash", baseURLString: "http://127.0.0.1:8000", modelName: "m"),
                  shared: .init(provider: nil, baseURLString: nil, modelName: "qwen/qwen3-8b")),
            memory: [:])
        XCTAssertEqual(read.provider, .splash)
        XCTAssertEqual(read.olderRelease, .init(provider: "lmStudio", baseURLString: nil, modelName: "qwen/qwen3-8b"))
        XCTAssertEqual(
            StoreConfiguration.olderReleaseGlobalSlot(asStored: .init(provider: "ollama", baseURLString: "u", modelName: "m")),
            .init(provider: "ollama", baseURLString: "u", modelName: "m"))
    }

    /// Corner: a side value that names its provider and nothing else loads that provider's
    /// defaults (global) or "use the global address and model" (Vision) — never the shared
    /// slot's address beside it.
    @MainActor
    func testASideSlotNamingOnlyItsProvider_loadsDefaults_neverTheSharedAddress() async {
        let side = OlderReleaseSlotStorage.ProviderSlot(provider: "splash", baseURLString: nil, modelName: nil)
        let shared = OlderReleaseSlotStorage.ProviderSlot(
            provider: "lmStudio", baseURLString: "http://10.0.0.4:1234", modelName: "qwen/qwen3-8b")

        let global = StoreConfiguration.loadGlobalSlot(.init(side: side, shared: shared), memory: [:])
        XCTAssertEqual(global.provider, .splash)
        XCTAssertEqual(global.baseURLString, LLMProvider.splash.defaultBaseURL)
        XCTAssertEqual(global.modelName, LLMProvider.splash.defaultModel)

        let vision = StoreConfiguration.loadVisionSlot(.init(side: side, shared: shared))
        XCTAssertEqual(vision.provider, .splash)
        XCTAssertEqual(vision.baseURLString, "")
        XCTAssertEqual(vision.modelName, "")
    }

    /// Corner: an override slot whose candidates do not decode, or decode to an empty override,
    /// overrides nothing; a damaged side value falls back to the shared one.
    @MainActor
    func testAnOverrideSlot_skipsDamagedAndEmptyCandidates() async throws {
        let damaged = Data("not json".utf8)
        let empty = Data("{}".utf8)
        let shared = try JSONEncoder().encode(LLMOverride(baseURLString: nil, modelName: "judge:7b", provider: .ollama))

        XCTAssertNil(StoreConfiguration.loadOverride(.init(side: damaged, shared: empty)))
        XCTAssertNil(StoreConfiguration.loadOverride(.init(side: nil, shared: nil)))
        XCTAssertEqual(
            StoreConfiguration.loadOverride(.init(side: damaged, shared: shared))?.modelName, "judge:7b")
    }

    // MARK: - Provider slots

    func testASlot200Decodes_isWrittenShared_andEmptiesTheSide() {
        storage.set(Data(#"{"provider":"splash"}"#.utf8), forKey: "side")

        let cleared = OlderReleaseSlotStorage.write(.init(provider: "ollama", baseURLString: "x", modelName: "y"), keys, to: storage)

        XCTAssertNil(cleared)
        XCTAssertEqual(storage.string(forKey: "p"), "ollama")
        XCTAssertEqual(storage.string(forKey: "u"), "x")
        XCTAssertEqual(storage.string(forKey: "m"), "y")
        XCTAssertNil(storage.data(forKey: "side"))
    }

    /// An inheriting slot (Vision's `nil` provider) removes the provider key, as 2.0.0 does.
    func testAnInheritingSlot_removesTheProviderKey() {
        storage.set("ollama", forKey: "p")
        OlderReleaseSlotStorage.write(.init(provider: nil, baseURLString: "", modelName: "llava"), keys, to: storage)

        XCTAssertNil(storage.string(forKey: "p"))
        XCTAssertEqual(storage.string(forKey: "u"), "")
        XCTAssertEqual(storage.string(forKey: "m"), "llava")
    }

    func testASlot200DoesNotDecode_goesToTheSide_andTheSharedKeysKeepTheirValue() {
        OlderReleaseSlotStorage.write(.init(provider: "lmStudio", baseURLString: "a", modelName: "b"), keys, to: storage)

        let cleared = OlderReleaseSlotStorage.write(.init(provider: "splash", baseURLString: "s", modelName: "t"), keys, to: storage)

        XCTAssertNil(cleared)
        let reading = OlderReleaseSlotStorage.read(keys, from: storage)
        XCTAssertEqual(reading.side, .init(provider: "splash", baseURLString: "s", modelName: "t"))
        XCTAssertEqual(reading.shared, .init(provider: "lmStudio", baseURLString: "a", modelName: "b"))
    }

    /// A shared slot 2.0.0 cannot decode — a build from before the split wrote it — is cleared
    /// by the side write and handed back, so its caller can keep it.
    func testASideWrite_clearsASharedSlot200CannotDecode_andReturnsIt() {
        storage.set("splash", forKey: "p")
        storage.set("old", forKey: "u")
        storage.set("o", forKey: "m")

        let cleared = OlderReleaseSlotStorage.write(.init(provider: "splash", baseURLString: "s", modelName: "t"), keys, to: storage)

        XCTAssertEqual(cleared, .init(provider: "splash", baseURLString: "old", modelName: "o"))
        XCTAssertEqual(OlderReleaseSlotStorage.read(keys, from: storage).shared, .init())
    }

    /// A side value without a provider is not a value (nothing writes one); a damaged one is not
    /// read either. Both leave the shared keys in charge.
    func testASideWithoutAProviderOrDamaged_isNotRead() {
        storage.set(Data(#"{"baseURLString":"s"}"#.utf8), forKey: "side")
        XCTAssertNil(OlderReleaseSlotStorage.read(keys, from: storage).side)
        storage.set(Data("not json".utf8), forKey: "side")
        XCTAssertNil(OlderReleaseSlotStorage.read(keys, from: storage).side)
    }

    func testTheSharedAddress_isNamedOnlyBesideASideValue() {
        storage.set("http://a", forKey: "u")
        XCTAssertNil(OlderReleaseSlotStorage.sharedBaseURLBesideASideValue(keys, in: storage))
        OlderReleaseSlotStorage.write(.init(provider: "splash", baseURLString: "http://s", modelName: ""), keys, to: storage)
        XCTAssertEqual(OlderReleaseSlotStorage.sharedBaseURLBesideASideValue(keys, in: storage), "http://a")
    }

    // MARK: - Blob slots

    func testABlob_goesWhereItsProviderFieldSays() throws {
        let ollama = Data(#"{"modelName":"j","provider":"ollama"}"#.utf8)
        let inherit = Data(#"{"modelName":"j"}"#.utf8)
        let splash = Data(#"{"modelName":"s","provider":"splash"}"#.utf8)

        OlderReleaseSlotStorage.write(ollama, blob, to: storage)
        XCTAssertEqual(storage.data(forKey: "shared"), ollama)

        OlderReleaseSlotStorage.write(splash, blob, to: storage)
        XCTAssertEqual(storage.data(forKey: "side"), splash)
        XCTAssertEqual(storage.data(forKey: "shared"), ollama, "2.0.0's own value stays")
        XCTAssertEqual(OlderReleaseSlotStorage.read(blob, from: storage).candidates, [splash, ollama])

        OlderReleaseSlotStorage.write(inherit, blob, to: storage)
        XCTAssertEqual(storage.data(forKey: "shared"), inherit, "an inheriting override is 2.0.0's to read")
        XCTAssertNil(storage.data(forKey: "side"))

        OlderReleaseSlotStorage.write(splash, blob, to: storage)
        OlderReleaseSlotStorage.write(nil, blob, to: storage)
        XCTAssertNil(storage.data(forKey: "shared"), "a cleared slot is cleared for both")
        XCTAssertNil(storage.data(forKey: "side"))
    }

    /// A shared blob 2.0.0 cannot decode is cleared by the side write; one it decodes is kept.
    func testASideBlobWrite_clearsOnlyASharedBlob200CannotDecode() {
        storage.set(Data(#"{"provider":"warpdrive"}"#.utf8), forKey: "shared")
        OlderReleaseSlotStorage.write(Data(#"{"provider":"splash"}"#.utf8), blob, to: storage)
        XCTAssertNil(storage.data(forKey: "shared"))

        storage.set(Data(#"{"provider":7,"baseURLString":"http://a"}"#.utf8), forKey: "shared")
        OlderReleaseSlotStorage.write(Data(#"{"provider":"splash"}"#.utf8), blob, to: storage)
        XCTAssertNotNil(storage.data(forKey: "shared"), "a provider of the wrong type is 2.0.0's tolerant nil, not a value it mis-reads")
        XCTAssertEqual(OlderReleaseSlotStorage.sharedBaseURLBesideASideValue(blob, in: storage), "http://a")
    }

    // MARK: - Set slots

    func testASet_splitsByProvider_deduplicated_andSorted() {
        OlderReleaseSlotStorage.writeSet(["splash", "ollama", "warpdrive", "lmStudio", "ollama"], blob, to: storage)

        XCTAssertEqual(storage.object(forKey: "shared") as? [String], ["lmStudio", "ollama"])
        XCTAssertEqual(storage.object(forKey: "side") as? [String], ["splash", "warpdrive"])
        XCTAssertEqual(Set(OlderReleaseSlotStorage.readSet(blob, from: storage)), ["splash", "ollama", "warpdrive", "lmStudio"])

        OlderReleaseSlotStorage.writeSet(["ollama"], blob, to: storage)
        XCTAssertEqual(storage.object(forKey: "shared") as? [String], ["ollama"])
        XCTAssertNil(storage.object(forKey: "side"), "no side member, no side key")

        OlderReleaseSlotStorage.writeSet([], blob, to: storage)
        XCTAssertEqual(storage.object(forKey: "shared") as? [String], [], "written as 2.0.0 writes an empty set")
    }

    /// A member read from either place is read once.
    func testASetMemberInBothPlaces_isReadOnce() {
        storage.set(["splash", "ollama"], forKey: "shared")
        storage.set(["splash"], forKey: "side")
        XCTAssertEqual(OlderReleaseSlotStorage.readSet(blob, from: storage), ["splash", "ollama"])
    }
}
