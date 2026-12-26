import XCTest

@testable import NanoTeams

/// Settings a NEWER build wrote with a provider this build does not know — `splash` read by a
/// build without it is the case that prompted this, and `warpdrive` stands in for it here, since
/// this build knows every real provider.
///
/// Two promises, for every slot that stores a provider: loading never mixes — the fallback runs
/// on its own address and model, never on the unknown provider's — and loading never writes, so
/// going back to the newer build restores the person's setup. A write happens when the person
/// changes the setting, and then the stored slot is made consistent.
@MainActor
final class StoreConfigurationUnknownProviderTests: XCTestCase {

    private var storage: InMemoryConfigurationStorage!

    override func setUp() async throws {
        try await super.setUp()
        storage = InMemoryConfigurationStorage()
    }

    override func tearDown() async throws {
        storage = nil
        try await super.tearDown()
    }

    private typealias Keys = StoreConfiguration.Keys

    private func storeNewerBuildsGlobalSlot() {
        storage.set("warpdrive", forKey: Keys.llmProvider)
        storage.set("http://127.0.0.1:9999", forKey: Keys.llmBaseURL)
        storage.set("warp/model:Q4", forKey: Keys.llmModel)
    }

    private func rememberedEndpoints() throws -> [String: StoreConfiguration.ProviderEndpoint] {
        let data = try XCTUnwrap(storage.data(forKey: Keys.llmProviderEndpoints))
        return try JSONDecoder().decode([String: StoreConfiguration.ProviderEndpoint].self, from: data)
    }

    // MARK: - The global slot

    /// RED: keep `llmBaseURLString = stored ?? provider.defaultBaseURL` for an unknown provider
    /// (the shape before 2026-11-30) → LM Studio's wire goes to the newer build's server, under
    /// that server's model name.
    func testAnUnknownProvider_fallsBackOnTheFallbacksOwnDefaults() {
        storeNewerBuildsGlobalSlot()
        let config = StoreConfiguration(storage: storage)

        XCTAssertEqual(config.llmProvider, StoreConfiguration.defaultLLMProvider)
        XCTAssertEqual(config.llmBaseURLString, StoreConfiguration.defaultLLMProvider.defaultBaseURL)
        XCTAssertEqual(config.llmModelName, StoreConfiguration.defaultLLMProvider.defaultModel)
        XCTAssertEqual(config.globalLLMConfig.baseURLString, StoreConfiguration.defaultLLMProvider.defaultBaseURL)
    }

    /// The fallback's own setup is what a flip to it would restore: its remembered endpoint.
    func testAnUnknownProvider_fallsBackOnTheFallbacksRememberedEndpoint() throws {
        storeNewerBuildsGlobalSlot()
        let memory = ["lmStudio": StoreConfiguration.ProviderEndpoint(url: "http://lm-box:1234", model: "qwen")]
        storage.set(try JSONEncoder().encode(memory), forKey: Keys.llmProviderEndpoints)
        let config = StoreConfiguration(storage: storage)

        XCTAssertEqual(config.llmBaseURLString, "http://lm-box:1234")
        XCTAssertEqual(config.llmModelName, "qwen")
    }

    /// RED: write the fallback through on load → the newer build reads LM Studio as the person's
    /// provider and its own setup is gone.
    func testLoadingWritesNothing() throws {
        storeNewerBuildsGlobalSlot()
        _ = StoreConfiguration(storage: storage)
        _ = StoreConfiguration(storage: storage)

        XCTAssertEqual(storage.string(forKey: Keys.llmProvider), "warpdrive")
        XCTAssertEqual(storage.string(forKey: Keys.llmBaseURL), "http://127.0.0.1:9999")
        XCTAssertEqual(storage.string(forKey: Keys.llmModel), "warp/model:Q4")
        XCTAssertNil(storage.data(forKey: Keys.llmProviderEndpoints))
    }

    /// The person changes the model while running on the fallback. The stored slot becomes the
    /// fallback's, whole — never the newer build's provider beside a model chosen for LM Studio —
    /// and the newer build's address and model move into the provider memory under its name.
    ///
    /// RED: write only the model key → the newer build reads `warpdrive` with an LM Studio model
    /// name; drop the stash → its address and model are lost for good.
    func testAChangeCommitsTheSlotWhole_andKeepsTheNewerBuildsSetupInMemory() throws {
        storeNewerBuildsGlobalSlot()
        let config = StoreConfiguration(storage: storage)

        config.llmModelName = "qwen3.6"

        XCTAssertEqual(storage.string(forKey: Keys.llmProvider), StoreConfiguration.defaultLLMProvider.rawValue)
        XCTAssertEqual(storage.string(forKey: Keys.llmBaseURL), StoreConfiguration.defaultLLMProvider.defaultBaseURL)
        XCTAssertEqual(storage.string(forKey: Keys.llmModel), "qwen3.6")
        XCTAssertEqual(
            try rememberedEndpoints()["warpdrive"],
            StoreConfiguration.ProviderEndpoint(url: "http://127.0.0.1:9999", model: "warp/model:Q4"))
        let reloaded = StoreConfiguration(storage: storage)
        XCTAssertEqual(reloaded.llmModelName, "qwen3.6", "this build now reads its own slot")
        XCTAssertNil(reloaded.unreadableGlobalSlot)
    }

    /// A provider flip is a change too, and lands on the flipped-to provider's own setup.
    func testAProviderFlipCommitsTheSlot_andRemembersBothSides() throws {
        storeNewerBuildsGlobalSlot()
        let config = StoreConfiguration(storage: storage)

        config.llmProvider = .ollama

        XCTAssertEqual(storage.string(forKey: Keys.llmProvider), "ollama")
        XCTAssertEqual(config.llmBaseURLString, LLMProvider.ollama.defaultBaseURL)
        let memory = try rememberedEndpoints()
        XCTAssertEqual(memory["warpdrive"]?.url, "http://127.0.0.1:9999")
        XCTAssertEqual(memory["lmStudio"]?.url, LLMProvider.lmStudio.defaultBaseURL, "the fallback it ran on")
        XCTAssertEqual(storage.string(forKey: Keys.llmBaseURL), LLMProvider.ollama.defaultBaseURL)
    }

    /// The commit happens once: a later edit writes only its own key, as any edit does.
    func testTheCommitHappensOnce() throws {
        storeNewerBuildsGlobalSlot()
        let config = StoreConfiguration(storage: storage)
        config.llmModelName = "first"
        storage.set(try JSONEncoder().encode(["other": StoreConfiguration.ProviderEndpoint(url: "x", model: "y")]),
                    forKey: Keys.llmProviderEndpoints)

        config.llmModelName = "second"

        XCTAssertEqual(try rememberedEndpoints().keys.sorted(), ["other"], "no second stash")
    }

    /// The URL setter commits the slot too — each of the three `didSet`s does, not only the two
    /// a model pick and a provider flip go through.
    /// RED: drop `commitUnreadableGlobalSlot()` from `llmBaseURLString.didSet` → the newer build
    /// reads `warpdrive` beside an address typed for the fallback.
    func testAnAddressChange_commitsTheSlotWholeToo() throws {
        storeNewerBuildsGlobalSlot()
        let config = StoreConfiguration(storage: storage)

        config.llmBaseURLString = "http://127.0.0.1:1300"

        XCTAssertEqual(storage.string(forKey: Keys.llmProvider), StoreConfiguration.defaultLLMProvider.rawValue)
        XCTAssertEqual(storage.string(forKey: Keys.llmModel), StoreConfiguration.defaultLLMProvider.defaultModel)
        XCTAssertEqual(storage.string(forKey: Keys.llmBaseURL), "http://127.0.0.1:1300")
        XCTAssertEqual(try rememberedEndpoints()["warpdrive"]?.url, "http://127.0.0.1:9999")
        XCTAssertNil(config.unreadableGlobalSlot)
    }

    /// A reset discards the newer build's slot with everything else.
    func testAResetDiscardsTheNewerBuildsSlot() throws {
        storeNewerBuildsGlobalSlot()
        let config = StoreConfiguration(storage: storage)

        config.resetToDefaults()
        config.llmModelName = "after-reset"

        XCTAssertNil(config.unreadableGlobalSlot)
        XCTAssertNil(storage.data(forKey: Keys.llmProviderEndpoints), "nothing was stashed")
    }

    func testCommitUnreadableGlobalSlot_withNilURLAndModel_stashesEmptyStrings() throws {
        storage.set("warpdrive", forKey: Keys.llmProvider)
        storage.removeObject(forKey: Keys.llmBaseURL)
        storage.removeObject(forKey: Keys.llmModel)
        let config = StoreConfiguration(storage: storage)

        config.llmModelName = "replacement"

        XCTAssertEqual(try rememberedEndpoints()["warpdrive"]?.url, "")
        XCTAssertEqual(try rememberedEndpoints()["warpdrive"]?.model, "")
        XCTAssertNil(config.unreadableGlobalSlot)
    }

    func testUnreadableBenchmarkTargetFields_nonStringBaseURL_decodesAsNil() throws {
        let json = #"{"provider":"warpdrive","baseURLString":123,"modelName":"m"}"#
        storage.set(Data(json.utf8), forKey: Keys.benchmarkTarget)
        let config = StoreConfiguration(storage: storage)
        let slot = try XCTUnwrap(config.unreadableBenchmarkTarget)
        XCTAssertEqual(slot.providerRawValue, "warpdrive")
        XCTAssertNil(slot.baseURLString)
        XCTAssertEqual(slot.modelName, "m")
    }

    // MARK: - The Vision slot

    /// RED: decode the unknown Vision provider as nil and keep its address → Vision speaks the
    /// GLOBAL provider's wire to the newer build's Vision server.
    func testAnUnknownVisionProvider_inheritsTheGlobalSlotWhole_andWritesNothing() throws {
        storage.set("warpdrive", forKey: Keys.visionProvider)
        storage.set("http://127.0.0.1:9998", forKey: Keys.visionBaseURL)
        storage.set("warp/vision", forKey: Keys.visionModelName)
        let config = StoreConfiguration(storage: storage)
        config.visionEnabled = true

        XCTAssertNil(config.visionProvider)
        XCTAssertEqual(config.visionBaseURLString, "")
        XCTAssertEqual(config.visionModelName, "")
        let vision = try XCTUnwrap(config.visionLLMConfig)
        XCTAssertEqual(vision.provider, config.llmProvider)
        XCTAssertEqual(vision.baseURLString, config.llmBaseURLString)
        XCTAssertEqual(vision.modelName, config.llmModelName)
        XCTAssertEqual(storage.string(forKey: Keys.visionProvider), "warpdrive", "loading wrote nothing")
        XCTAssertEqual(storage.string(forKey: Keys.visionBaseURL), "http://127.0.0.1:9998")
    }

    /// RED: write only the changed key → the newer build reads `warpdrive` beside a model chosen
    /// for the global server.
    func testAVisionChangeCommitsTheVisionSlotWhole() {
        storage.set("warpdrive", forKey: Keys.visionProvider)
        storage.set("http://127.0.0.1:9998", forKey: Keys.visionBaseURL)
        storage.set("warp/vision", forKey: Keys.visionModelName)
        let config = StoreConfiguration(storage: storage)

        config.visionModelName = "llava"

        XCTAssertNil(storage.string(forKey: Keys.visionProvider))
        XCTAssertEqual(storage.string(forKey: Keys.visionBaseURL), "")
        XCTAssertEqual(storage.string(forKey: Keys.visionModelName), "llava")
        XCTAssertNil(config.unreadableVisionSlot)
    }

    /// The Vision address and provider setters commit the slot too.
    /// RED: drop `commitUnreadableVisionSlot()` from `visionBaseURLString.didSet` (or from
    /// `visionProvider.didSet`) → the newer build reads `warpdrive` beside a model chosen for the
    /// global server.
    func testAVisionAddressOrProviderChange_commitsTheVisionSlotWholeToo() {
        storage.set("warpdrive", forKey: Keys.visionProvider)
        storage.set("http://127.0.0.1:9998", forKey: Keys.visionBaseURL)
        storage.set("warp/vision", forKey: Keys.visionModelName)
        let byAddress = StoreConfiguration(storage: storage)
        byAddress.visionBaseURLString = "http://127.0.0.1:2040"
        XCTAssertNil(storage.string(forKey: Keys.visionProvider))
        XCTAssertEqual(storage.string(forKey: Keys.visionModelName), "")
        XCTAssertEqual(storage.string(forKey: Keys.visionBaseURL), "http://127.0.0.1:2040")
        XCTAssertNil(byAddress.unreadableVisionSlot)

        storage.set("warpdrive", forKey: Keys.visionProvider)
        storage.set("http://127.0.0.1:9998", forKey: Keys.visionBaseURL)
        storage.set("warp/vision", forKey: Keys.visionModelName)
        let byProvider = StoreConfiguration(storage: storage)
        byProvider.visionProvider = .ollama
        XCTAssertEqual(storage.string(forKey: Keys.visionProvider), "ollama")
        XCTAssertEqual(storage.string(forKey: Keys.visionBaseURL), "")
        XCTAssertEqual(storage.string(forKey: Keys.visionModelName), "")
        XCTAssertNil(byProvider.unreadableVisionSlot)
    }

    /// A reset forgets the benchmark stashes too: a later toggle writes only what this build
    /// knows, and the screen's seed is persisted again.
    /// RED: leave `unreadableExcludedProviders` or `unreadableStoredBenchmarkTarget` set in
    /// `resetToDefaults` → the reset's own toggle writes `warpdrive` back, and the seed stays
    /// in memory only.
    func testAResetForgetsTheUnreadableBenchmarkStashes() throws {
        storage.set(["warpdrive", "ollama"], forKey: Keys.benchmarkExcludedProviders)
        storage.set(
            Data(#"{"provider":"warpdrive","baseURLString":"http://127.0.0.1:9997","modelName":"w"}"#.utf8),
            forKey: Keys.benchmarkTarget)
        let config = StoreConfiguration(storage: storage)

        config.resetToDefaults()
        config.benchmarkExcludedProviders.insert(.ollama)
        config.seedBenchmarkTargetIfNeeded()

        XCTAssertEqual(storage.object(forKey: Keys.benchmarkExcludedProviders) as? [String], ["ollama"])
        XCTAssertEqual(StoreConfiguration(storage: storage).benchmarkTarget, config.benchmarkTarget,
                       "the seed after a reset is persisted")
        XCTAssertNotNil(config.benchmarkTarget)
    }

    // MARK: - The benchmark settings

    /// "Do not unload my Splash" was set by a newer build. Toggling a provider here keeps it — in
    /// the side key, where every provider 2.0.0 does not know is written (`OlderReleaseSlotStorage`),
    /// wherever it was read from.
    ///
    /// RED: write `benchmarkExcludedProviders.map(\.rawValue)` alone (the shape before
    /// 2026-11-30) → the newer build's exclusion is gone, and its next sweep unloads that server.
    func testAnExcludedProviderThisBuildDoesNotKnow_survivesAToggle() throws {
        storage.set(["warpdrive", "ollama", "warpdrive"], forKey: Keys.benchmarkExcludedProviders)
        let config = StoreConfiguration(storage: storage)
        XCTAssertEqual(config.benchmarkExcludedProviders, [.ollama])

        config.benchmarkExcludedProviders.insert(.lmStudio)
        XCTAssertEqual(storage.object(forKey: Keys.benchmarkExcludedProviders) as? [String], ["lmStudio", "ollama"])
        XCTAssertEqual(storage.object(forKey: Keys.benchmarkExcludedNewerProviders) as? [String], ["warpdrive"])

        config.benchmarkExcludedProviders = []
        XCTAssertEqual(storage.object(forKey: Keys.benchmarkExcludedProviders) as? [String], [])
        XCTAssertEqual(storage.object(forKey: Keys.benchmarkExcludedNewerProviders) as? [String], ["warpdrive"])
        XCTAssertEqual(StoreConfiguration(storage: storage).benchmarkExcludedProviders, [], "and it is still not this build's")
    }

    /// A stored benchmark target on an unknown provider does not decode. Opening the screen
    /// seeds one in memory only; picking a target replaces the stored one.
    ///
    /// RED: seed through the persisting setter → opening the benchmark tab overwrites the newer
    /// build's target.
    func testAnUnreadableBenchmarkTarget_isNotOverwrittenByTheScreensSeed() throws {
        let stored = Data(#"{"provider":"warpdrive","baseURLString":"http://127.0.0.1:9997","modelName":"w"}"#.utf8)
        storage.set(stored, forKey: Keys.benchmarkTarget)
        let config = StoreConfiguration(storage: storage)
        XCTAssertNil(config.benchmarkTarget, "the premise: this build cannot read it")

        config.seedBenchmarkTargetIfNeeded()
        XCTAssertEqual(config.benchmarkTarget, BenchmarkTarget(seededFrom: config.globalLLMConfig))
        XCTAssertEqual(storage.data(forKey: Keys.benchmarkTarget), stored, "the seed is not a choice")

        let picked = BenchmarkTarget(provider: .ollama, baseURLString: "http://127.0.0.1:11434", modelName: "m")
        config.benchmarkTarget = picked
        let reloaded = StoreConfiguration(storage: storage)
        XCTAssertEqual(reloaded.benchmarkTarget, picked, "a pick is persisted")
    }

    /// With nothing stored, the seed is persisted as before.
    func testASeedWithNothingStored_isPersisted() throws {
        let config = StoreConfiguration(storage: storage)
        config.seedBenchmarkTargetIfNeeded()

        XCTAssertNotNil(storage.data(forKey: Keys.benchmarkTarget))
        XCTAssertEqual(StoreConfiguration(storage: storage).benchmarkTarget, config.benchmarkTarget)
        config.seedBenchmarkTargetIfNeeded()
        XCTAssertEqual(config.benchmarkTarget, BenchmarkTarget(seededFrom: config.globalLLMConfig), "a second seed changes nothing")
    }

    // MARK: - Override slots

    /// A judge override a newer build wrote is kept in memory and on disk, applies nothing, and
    /// still names its address.
    func testAnUnreadableJudgeOverride_isKept_andAppliesNothing() throws {
        let stored = Data(#"{"baseURLString":"http://127.0.0.1:9100","modelName":"j","provider":"warpdrive"}"#.utf8)
        storage.set(stored, forKey: Keys.bashJudgeLLMOverride)
        let config = StoreConfiguration(storage: storage)

        let override = try XCTUnwrap(config.bashJudgeLLMOverride)
        XCTAssertTrue(override.overridesNothing)
        XCTAssertEqual(override.unreadable?.provider, "warpdrive")
        XCTAssertEqual(storage.data(forKey: Keys.bashJudgeLLMOverride), stored, "loading wrote nothing")
        XCTAssertTrue(config.llmServerBaseURLStrings.contains("http://127.0.0.1:9100"))

        config.writeOverride(\.bashJudgeLLMOverride, \.modelName, "mine")
        let written = String(decoding: try XCTUnwrap(storage.data(forKey: Keys.bashJudgeLLMOverride)), as: UTF8.self)
        XCTAssertFalse(written.contains("warpdrive"), "the person's edit replaces it: \(written)")
    }
}
