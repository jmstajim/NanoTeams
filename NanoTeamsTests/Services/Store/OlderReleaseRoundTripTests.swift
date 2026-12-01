import XCTest

@testable import NanoTeams

/// This build, then the released 2.0.0, then this build again — over the SAME settings storage,
/// the way a person who goes back to 2.0.0 after choosing Splash and returns meets them
/// (DEBTS Q-20). 2.0.0 is `Release200`, a model of its reads and rewrites built from the
/// `52e4397a` source.
///
/// The promises, per slot: 2.0.0 reads its own last LM Studio / Ollama value and never a Splash
/// address under its own wire; what 2.0.0 writes there cannot remove the Splash choice; back
/// here, the Splash choice is as it was left. A person who never chose Splash reads 2.0.0's
/// bytes exactly and this build writes nothing new for them.
@MainActor
final class OlderReleaseRoundTripTests: XCTestCase {

    private var storage: RecordingConfigurationStorage!

    override func setUp() async throws {
        try await super.setUp()
        storage = RecordingConfigurationStorage()
    }

    override func tearDown() async throws {
        storage = nil
        try await super.tearDown()
    }

    private let lmBox = "http://10.0.0.4:1234"
    private let lmModel = "qwen/qwen3-coder-30b"
    private let splashURL = "http://127.0.0.1:8000"
    private let splashModel = "mlx-community/Qwen3-30B-A3B-4bit"

    /// 2.0.0's global slot, in the bytes 2.0.0 writes: three strings, and the provider memory as
    /// `JSONEncoder()` writes it (`52e4397a:StoreConfiguration.swift:125-130` — slashes escaped,
    /// keys in declaration order).
    private func store200GlobalSlot() {
        storage.set("lmStudio", forKey: Release200.Key.llmProvider)
        storage.set(lmBox, forKey: Release200.Key.llmBaseURL)
        storage.set(lmModel, forKey: Release200.Key.llmModel)
        storage.set(
            Data(#"{"ollama":{"url":"http:\/\/10.0.0.5:11434","model":"qwen3:8b"}}"#.utf8),
            forKey: Release200.Key.providerEndpoints)
        storage.resetLog()
    }

    /// A key of a setting that stores an LLM provider, an address or a model — in either place.
    /// Loading writes other keys for reasons of their own (a one-shot cleanup of notification ids);
    /// the claim here is about these.
    private static func namesAProviderSetting(_ key: String) -> Bool {
        key == Release200.Key.llmProvider
            || [".llm.", ".vision.", ".benchmark.", "judgeLLMOverride", "teamgen.llmOverride"].contains { key.contains($0) }
    }

    private func chooseSplash(_ config: StoreConfiguration) {
        config.llmProvider = .splash
        config.llmBaseURLString = splashURL
        config.llmModelName = splashModel
    }

    // MARK: - Upgrading from 2.0.0

    /// A person who never chose Splash: every value reads as 2.0.0 left it, and loading writes
    /// nothing at all — no key of the split appears.
    func testUpgradingFrom200_readsItsBytesExactly_andWritesNothing() throws {
        store200GlobalSlot()
        storage.set("ollama", forKey: Release200.Key.visionProvider)
        storage.set("http://10.0.0.5:11434", forKey: Release200.Key.visionBaseURL)
        storage.set("llava:13b", forKey: Release200.Key.visionModelName)
        storage.set(Data(#"{"modelName":"judge:7b","provider":"ollama"}"#.utf8), forKey: Release200.Key.bashJudgeLLMOverride)
        storage.set(
            Data(#"{"baseURLString":"http:\/\/10.0.0.4:1234","modelName":"m","provider":"lmStudio"}"#.utf8),
            forKey: Release200.Key.benchmarkTarget)
        storage.set(["ollama"], forKey: Release200.Key.benchmarkExcludedProviders)
        storage.resetLog()

        let config = StoreConfiguration(storage: storage)

        XCTAssertEqual(config.llmProvider, .lmStudio)
        XCTAssertEqual(config.llmBaseURLString, lmBox)
        XCTAssertEqual(config.llmModelName, lmModel)
        XCTAssertEqual(config.visionProvider, .ollama)
        XCTAssertEqual(config.visionBaseURLString, "http://10.0.0.5:11434")
        XCTAssertEqual(config.visionModelName, "llava:13b")
        XCTAssertEqual(config.bashJudgeLLMOverride, LLMOverride(modelName: "judge:7b", provider: .ollama))
        XCTAssertEqual(config.benchmarkTarget, BenchmarkTarget(provider: .lmStudio, baseURLString: lmBox, modelName: "m"))
        XCTAssertEqual(config.benchmarkExcludedProviders, [.ollama])
        XCTAssertEqual(config.knownLLMEndpoints(for: .ollama), ["http://10.0.0.5:11434"])
        XCTAssertEqual(storage.writtenKeys.filter(Self.namesAProviderSetting), [], "loading writes nothing")
    }

    /// Nothing stored: the defaults, and nothing written.
    func testNothingStored_readsTheDefaults_andWritesNothing() {
        let config = StoreConfiguration(storage: storage)

        XCTAssertEqual(config.llmProvider, .lmStudio)
        XCTAssertEqual(config.llmBaseURLString, LLMProvider.lmStudio.defaultBaseURL)
        XCTAssertNil(config.visionProvider)
        XCTAssertNil(config.benchmarkTarget)
        XCTAssertTrue(config.benchmarkExcludedProviders.isEmpty)
        XCTAssertEqual(storage.writtenKeys.filter(Self.namesAProviderSetting), [], "loading writes nothing")
    }

    // MARK: - The global slot

    /// RED (before 2026-11-30): Splash's provider, address and model were written to the keys
    /// 2.0.0 reads → 2.0.0 fell back to LM Studio and sent its wire to Splash's address.
    func testChoosingSplash_leaves200sGlobalSlotAsItWas_andSplashComesBack() {
        store200GlobalSlot()
        chooseSplash(StoreConfiguration(storage: storage))

        XCTAssertEqual(
            Release200.globalSlot(in: storage),
            .init(provider: .lmStudio, baseURL: lmBox, model: lmModel),
            "2.0.0 runs on the slot it last had")

        let back = StoreConfiguration(storage: storage)
        XCTAssertEqual(back.llmProvider, .splash)
        XCTAssertEqual(back.llmBaseURLString, splashURL)
        XCTAssertEqual(back.llmModelName, splashModel)
    }

    /// Splash chosen on a fresh install: 2.0.0 finds no slot of its own and runs on its defaults.
    func testSplashAsTheFirstChoice_leaves200OnItsDefaults() {
        chooseSplash(StoreConfiguration(storage: storage))

        XCTAssertEqual(
            Release200.globalSlot(in: storage),
            .init(provider: .lmStudio, baseURL: Release200.Provider.lmStudio.defaultBaseURL,
                  model: Release200.Provider.lmStudio.defaultModel))
        XCTAssertEqual(StoreConfiguration(storage: storage).llmProvider, .splash)
    }

    /// What 2.0.0 does with its own slot stays its own, and is what a flip here restores for
    /// that provider; the Splash choice is not overtaken by it.
    ///
    /// RED (before 2026-11-30): 2.0.0's pick rewrote the one shared provider key, so this build
    /// came back on Ollama with the Splash choice gone.
    func testA200ProviderPick_keepsSplashHere_andAFlipRestores200sLastSlot() {
        store200GlobalSlot()
        chooseSplash(StoreConfiguration(storage: storage))

        Release200.pickProvider(.ollama, in: storage)
        Release200.pickModel("qwen3:14b", in: storage)

        let back = StoreConfiguration(storage: storage)
        XCTAssertEqual(back.llmProvider, .splash)
        XCTAssertEqual(back.llmBaseURLString, splashURL)

        back.llmProvider = .ollama
        XCTAssertEqual(back.llmBaseURLString, "http://10.0.0.5:11434", "the address 2.0.0 last ran Ollama on")
        XCTAssertEqual(back.llmModelName, "qwen3:14b", "and the model it last picked there")
        back.llmProvider = .lmStudio
        XCTAssertEqual(back.llmBaseURLString, lmBox, "2.0.0 remembered LM Studio's slot when it flipped away")
        XCTAssertEqual(back.llmModelName, lmModel)
        back.llmProvider = .splash
        XCTAssertEqual(back.llmBaseURLString, splashURL, "and Splash's own is remembered here")
        XCTAssertEqual(back.llmModelName, splashModel)
    }

    /// A change of 2.0.0's model on its own provider, while Splash is live here, is not lost when
    /// the person later flips here to another provider 2.0.0 knows.
    func testA200ModelChange_survivesAFlipHereToTheOtherProvider() {
        store200GlobalSlot()
        chooseSplash(StoreConfiguration(storage: storage))
        Release200.pickModel("qwen/qwen3-coder-next", in: storage)

        let back = StoreConfiguration(storage: storage)
        back.llmProvider = .ollama
        back.llmProvider = .lmStudio

        XCTAssertEqual(back.llmBaseURLString, lmBox)
        XCTAssertEqual(back.llmModelName, "qwen/qwen3-coder-next")
    }

    /// 2.0.0's global slot as its own Settings leave it when the person never touched the provider
    /// picker: 2.0.0 writes the provider key only on a pick or a reset
    /// (`52e4397a:StoreConfiguration.swift:71-73, 1419`), while the address and model are written by
    /// their own `didSet`s — and it reads the missing key as LM Studio (`:1083-1085`).
    private func store200GlobalSlotWithNoProviderKey(baseURL: String?, model: String) {
        if let baseURL { storage.set(baseURL, forKey: Release200.Key.llmBaseURL) }
        storage.set(model, forKey: Release200.Key.llmModel)
        storage.resetLog()
    }

    /// The flip to the provider 2.0.0 runs on restores what 2.0.0 last ran there, when 2.0.0's
    /// slot stores no provider at all — the most common 2.0.0 state.
    ///
    /// RED (before the 2.1.0 audit, 2026-11-30): the slot's missing provider was compared as `nil`,
    /// never as 2.0.0's LM Studio, so the flip restored the provider memory's older entry and the
    /// model picked in 2.0.0 was overwritten in both builds.
    func testA200ModelChange_onASlotWithNoProviderKey_isWhatAFlipToLMStudioRestores() {
        store200GlobalSlotWithNoProviderKey(baseURL: lmBox, model: lmModel)
        chooseSplash(StoreConfiguration(storage: storage))
        Release200.pickModel("qwen/qwen3-coder-next", in: storage)

        let back = StoreConfiguration(storage: storage)
        XCTAssertEqual(back.llmProvider, .splash)
        back.llmProvider = .lmStudio

        XCTAssertEqual(back.llmBaseURLString, lmBox)
        XCTAssertEqual(back.llmModelName, "qwen/qwen3-coder-next", "the model 2.0.0 last ran LM Studio on")
        XCTAssertEqual(
            Release200.globalSlot(in: storage),
            .init(provider: .lmStudio, baseURL: lmBox, model: "qwen/qwen3-coder-next"),
            "and 2.0.0 keeps it")
    }

    /// Ending the split on the OTHER provider keeps 2.0.0's slot — stored with no provider key —
    /// in the provider memory under LM Studio, the provider 2.0.0 ran it on.
    ///
    /// RED (before the 2.1.0 audit, 2026-11-30): a slot with no provider was never kept, so the
    /// later flip to LM Studio restored the entry from before 2.0.0's change.
    func testEndingTheSplitOnOllama_keeps200sProviderlessSlotUnderLMStudio() {
        store200GlobalSlotWithNoProviderKey(baseURL: lmBox, model: lmModel)
        chooseSplash(StoreConfiguration(storage: storage))
        Release200.pickModel("qwen/qwen3-coder-next", in: storage)

        let back = StoreConfiguration(storage: storage)
        back.llmProvider = .ollama
        XCTAssertEqual(back.llmBaseURLString, LLMProvider.ollama.defaultBaseURL, "nothing remembered for Ollama")
        back.llmProvider = .lmStudio

        XCTAssertEqual(back.llmBaseURLString, lmBox)
        XCTAssertEqual(back.llmModelName, "qwen/qwen3-coder-next")
    }

    /// Corner: 2.0.0's slot stores neither a provider nor an address — only the model it picked.
    /// The flip restores that model on LM Studio's default address, as 2.0.0 runs it.
    func testA200SlotWithOnlyAModel_flipRestoresItOnTheDefaultAddress() {
        chooseSplash(StoreConfiguration(storage: storage))
        Release200.pickModel("qwen/qwen3-8b", in: storage)

        let back = StoreConfiguration(storage: storage)
        back.llmProvider = .lmStudio

        XCTAssertEqual(back.llmBaseURLString, LLMProvider.lmStudio.defaultBaseURL)
        XCTAssertEqual(back.llmModelName, "qwen/qwen3-8b")
    }

    /// Corner: the split ends on Ollama while 2.0.0's slot stores nothing (Splash was the first
    /// choice here) or only a model — kept under LM Studio as 2.0.0 runs it: blank fields restore
    /// LM Studio's defaults, a stored model restores itself.
    func testEndingTheSplit_keepsA200SlotWithBlankFields_asLMStudiosDefaults() {
        chooseSplash(StoreConfiguration(storage: storage))
        let first = StoreConfiguration(storage: storage)
        first.llmProvider = .ollama
        first.llmProvider = .lmStudio
        XCTAssertEqual(first.llmBaseURLString, LLMProvider.lmStudio.defaultBaseURL)
        XCTAssertEqual(first.llmModelName, LLMProvider.lmStudio.defaultModel)

        storage = RecordingConfigurationStorage()
        chooseSplash(StoreConfiguration(storage: storage))
        Release200.pickModel("qwen/qwen3-8b", in: storage)
        let second = StoreConfiguration(storage: storage)
        second.llmProvider = .ollama
        second.llmProvider = .lmStudio
        XCTAssertEqual(second.llmBaseURLString, LLMProvider.lmStudio.defaultBaseURL)
        XCTAssertEqual(second.llmModelName, "qwen/qwen3-8b")
    }

    /// Corner: a provider-less 2.0.0 slot does not lead a flip to the provider it is NOT — Ollama
    /// restores the memory's Ollama entry, untouched by 2.0.0's LM Studio slot.
    func testA200ProviderlessSlot_doesNotLeadAFlipToOllama() {
        store200GlobalSlotWithNoProviderKey(baseURL: lmBox, model: lmModel)
        storage.set(
            Data(#"{"ollama":{"url":"http:\/\/10.0.0.5:11434","model":"qwen3:8b"}}"#.utf8),
            forKey: Release200.Key.providerEndpoints)
        chooseSplash(StoreConfiguration(storage: storage))

        let back = StoreConfiguration(storage: storage)
        back.llmProvider = .ollama

        XCTAssertEqual(back.llmBaseURLString, "http://10.0.0.5:11434")
        XCTAssertEqual(back.llmModelName, "qwen3:8b")
    }

    /// Choosing a provider 2.0.0 knows ends the split: both builds read the same slot again.
    func testChoosingAProvider200Knows_endsTheSplit() {
        store200GlobalSlot()
        let config = StoreConfiguration(storage: storage)
        chooseSplash(config)

        config.llmProvider = .ollama
        config.llmModelName = "qwen3:32b"

        XCTAssertEqual(
            Release200.globalSlot(in: storage),
            .init(provider: .ollama, baseURL: "http://10.0.0.5:11434", model: "qwen3:32b"))
        let back = StoreConfiguration(storage: storage)
        XCTAssertEqual(back.llmProvider, .ollama)
        XCTAssertEqual(back.llmModelName, "qwen3:32b")
        back.llmProvider = .splash
        XCTAssertEqual(back.llmBaseURLString, splashURL, "Splash's slot is remembered for a flip")
    }

    /// A build of this wave from before the split wrote `splash` into 2.0.0's keys. This build
    /// reads it as Splash; the person's first change here moves it out of them.
    ///
    /// RED (before 2026-11-30): it stayed there, and 2.0.0 sent LM Studio's wire to `:8000`.
    func testAnUnreleasedBuildsSplashIn200sKeys_readsAsSplash_andTheFirstChangeMovesIt() {
        storage.set("splash", forKey: Release200.Key.llmProvider)
        storage.set(splashURL, forKey: Release200.Key.llmBaseURL)
        storage.set(splashModel, forKey: Release200.Key.llmModel)

        let config = StoreConfiguration(storage: storage)
        XCTAssertEqual(config.llmProvider, .splash)
        XCTAssertEqual(config.llmBaseURLString, splashURL)

        config.llmModelName = "mlx-community/gemma-3-27b"

        XCTAssertNotEqual(Release200.globalSlot(in: storage).baseURL, splashURL,
                          "2.0.0 never runs its wire on Splash's address")
        let back = StoreConfiguration(storage: storage)
        XCTAssertEqual(back.llmProvider, .splash)
        XCTAssertEqual(back.llmModelName, "mlx-community/gemma-3-27b")
    }

    // MARK: - The Vision slot

    /// RED (before 2026-11-30): 2.0.0 decoded the Vision provider as "inherit" and sent the
    /// global provider's wire to Splash's Vision address.
    func testASplashVisionSlot_isInvisibleTo200_andComesBack() {
        store200GlobalSlot()
        let config = StoreConfiguration(storage: storage)
        config.visionProvider = .splash
        config.visionBaseURLString = "http://127.0.0.1:8001"
        config.visionModelName = "mlx-community/Qwen2.5-VL"

        XCTAssertEqual(Release200.visionSlot(in: storage), .init(speaks: .lmStudio, sendsTo: lmBox),
                       "2.0.0's Vision inherits its own global slot, as it did")

        let back = StoreConfiguration(storage: storage)
        XCTAssertEqual(back.visionProvider, .splash)
        XCTAssertEqual(back.visionBaseURLString, "http://127.0.0.1:8001")
        XCTAssertEqual(back.visionModelName, "mlx-community/Qwen2.5-VL")
    }

    /// 2.0.0's own Vision slot, kept while Splash's is live here.
    func testA200VisionSlot_isKeptBesideSplashs() {
        store200GlobalSlot()
        storage.set("ollama", forKey: Release200.Key.visionProvider)
        storage.set("http://10.0.0.5:11434", forKey: Release200.Key.visionBaseURL)
        storage.set("llava:13b", forKey: Release200.Key.visionModelName)
        let config = StoreConfiguration(storage: storage)
        config.visionProvider = .splash
        config.visionBaseURLString = "http://127.0.0.1:8001"

        XCTAssertEqual(Release200.visionSlot(in: storage), .init(speaks: .ollama, sendsTo: "http://10.0.0.5:11434"))
        XCTAssertEqual(storage.string(forKey: Release200.Key.visionModelName), "llava:13b")
        XCTAssertEqual(StoreConfiguration(storage: storage).visionProvider, .splash)
    }

    // MARK: - Override slots

    private let splashOverride = LLMOverride(
        baseURLString: "http://127.0.0.1:8000", modelName: "mlx-community/judge", provider: .splash)

    private static let overrideSlots: [(ReferenceWritableKeyPath<StoreConfiguration, LLMOverride?>, String)] = [
        (\.teamGenLLMOverride, Release200.Key.teamGenLLMOverride),
        (\.bashJudgeLLMOverride, Release200.Key.bashJudgeLLMOverride),
        (\.computerUseJudgeLLMOverride, Release200.Key.computerUseJudgeLLMOverride),
        (\.mcpJudgeLLMOverride, Release200.Key.mcpJudgeLLMOverride),
    ]

    /// RED (before 2026-11-30): 2.0.0 decoded the provider away and kept the address — its judge
    /// spoke the global provider's wire to Splash.
    func testASplashSettingsOverride_isInvisibleTo200_andComesBack() {
        for (keyPath, key) in Self.overrideSlots {
            let config = StoreConfiguration(storage: storage)
            config[keyPath: keyPath] = splashOverride

            XCTAssertNil(Release200.settingsOverride(forKey: key, in: storage), "\(key): 2.0.0 had none")
            XCTAssertEqual(StoreConfiguration(storage: storage)[keyPath: keyPath], splashOverride, key)
        }
    }

    /// Each build keeps its own value for a slot 2.0.0 cannot represent: 2.0.0's edit stays in
    /// 2.0.0, Splash's stays here — until this build sets the slot to something 2.0.0 knows.
    func testA200OverrideEdit_staysWith200_andSplashStaysHere() {
        for (keyPath, key) in Self.overrideSlots {
            let config = StoreConfiguration(storage: storage)
            config[keyPath: keyPath] = splashOverride
            let its = Release200.Override(baseURLString: "http://10.0.0.9:11434", modelName: "judge:7b", provider: .ollama)
            Release200.setSettingsOverride(its, forKey: key, in: storage)

            let back = StoreConfiguration(storage: storage)
            XCTAssertEqual(back[keyPath: keyPath], splashOverride, key)
            XCTAssertEqual(Release200.settingsOverride(forKey: key, in: storage), its, key)

            back[keyPath: keyPath] = LLMOverride(modelName: "judge:14b", provider: .ollama)
            XCTAssertEqual(
                Release200.settingsOverride(forKey: key, in: storage),
                .init(baseURLString: nil, modelName: "judge:14b", provider: .ollama), "\(key): the split ends")
            XCTAssertEqual(StoreConfiguration(storage: storage)[keyPath: keyPath]?.modelName, "judge:14b", key)

            back[keyPath: keyPath] = nil
            XCTAssertNil(Release200.settingsOverride(forKey: key, in: storage), key)
            XCTAssertNil(StoreConfiguration(storage: storage)[keyPath: keyPath], key)
        }
    }

    // MARK: - The benchmark target

    /// RED (before 2026-11-30): 2.0.0's benchmark screen found no target it could decode and
    /// seeded its own over Splash's.
    func testASplashBenchmarkTarget_survives200sScreen_andComesBack() {
        store200GlobalSlot()
        let target = BenchmarkTarget(provider: .splash, baseURLString: splashURL, modelName: splashModel)
        StoreConfiguration(storage: storage).benchmarkTarget = target

        Release200.openBenchmarkScreen(in: storage)

        XCTAssertEqual(Release200.benchmarkTarget(in: storage),
                       .init(provider: .lmStudio, baseURLString: lmBox, modelName: lmModel),
                       "2.0.0 measures what it seeded for itself")
        XCTAssertEqual(StoreConfiguration(storage: storage).benchmarkTarget, target)
    }

    /// A target 2.0.0 knows ends the split for the target.
    func testABenchmarkTargetOnAProvider200Knows_isShared() {
        let config = StoreConfiguration(storage: storage)
        config.benchmarkTarget = BenchmarkTarget(provider: .splash, baseURLString: splashURL, modelName: splashModel)
        config.benchmarkTarget = BenchmarkTarget(provider: .ollama, baseURLString: "http://10.0.0.5:11434", modelName: "q")

        XCTAssertEqual(Release200.benchmarkTarget(in: storage),
                       .init(provider: .ollama, baseURLString: "http://10.0.0.5:11434", modelName: "q"))
        XCTAssertEqual(StoreConfiguration(storage: storage).benchmarkTarget?.provider, .ollama)
    }

    // MARK: - Sweep exclusions

    /// RED (before 2026-11-30): 2.0.0's toggle wrote back only the providers it knew, and the
    /// Splash exclusion — "do not unload my Splash" — was gone.
    func testASplashExclusion_survivesA200Toggle() {
        let config = StoreConfiguration(storage: storage)
        config.benchmarkExcludedProviders = [.splash, .ollama]
        XCTAssertEqual(Release200.excludedProviders(in: storage), [.ollama])

        Release200.toggleExclusion(.lmStudio, in: storage)
        Release200.toggleExclusion(.ollama, in: storage)

        XCTAssertEqual(StoreConfiguration(storage: storage).benchmarkExcludedProviders, [.splash, .lmStudio])
    }

    // MARK: - A still newer build's value in the side place

    private typealias Keys = StoreConfiguration.Keys

    /// A build newer than this one keeps a provider THIS build does not know where it keeps
    /// Splash. This build runs on the slot an older build could read — 2.0.0's own — shows the
    /// notice, names the address, and writes nothing until the person changes the slot.
    func testANewerBuildsProviderInTheSideKey_runsOn200sSlot_andIsKept() throws {
        store200GlobalSlot()
        let side = Data(#"{"provider":"warpdrive","baseURLString":"http://127.0.0.1:9999","modelName":"w"}"#.utf8)
        storage.set(side, forKey: Keys.llmNewerProviderSlot)
        storage.resetLog()

        let config = StoreConfiguration(storage: storage)

        XCTAssertEqual(config.llmProvider, .lmStudio)
        XCTAssertEqual(config.llmBaseURLString, lmBox)
        XCTAssertEqual(config.unreadableGlobalSlot?.providerRawValue, "warpdrive")
        XCTAssertNotNil(UnreadableSettingNotice.text(keptProvider: config.unreadableGlobalSlot?.providerRawValue))
        XCTAssertTrue(config.llmServerBaseURLStrings.contains("http://127.0.0.1:9999"))
        XCTAssertEqual(storage.writtenKeys.filter(Self.namesAProviderSetting), [])

        config.llmModelName = "qwen/qwen3-next"

        XCTAssertNil(storage.data(forKey: Keys.llmNewerProviderSlot), "the person's change is the shared slot")
        XCTAssertEqual(Release200.globalSlot(in: storage), .init(provider: .lmStudio, baseURL: lmBox, model: "qwen/qwen3-next"))
        let memory = try JSONDecoder().decode(
            [String: StoreConfiguration.ProviderEndpoint].self,
            from: XCTUnwrap(storage.data(forKey: Keys.llmProviderEndpoints)))
        XCTAssertEqual(memory["warpdrive"], .init(url: "http://127.0.0.1:9999", model: "w"), "kept for a flip on the newer build")
    }

    /// The Vision twin: the shared Vision slot runs, the newer build's is kept until a change.
    func testANewerBuildsVisionProviderInTheSideKey_runsOn200sVisionSlot() {
        storage.set("ollama", forKey: Keys.visionProvider)
        storage.set("http://10.0.0.5:11434", forKey: Keys.visionBaseURL)
        storage.set(Data(#"{"provider":"warpdrive","baseURLString":"http://127.0.0.1:9998"}"#.utf8),
                    forKey: Keys.visionNewerProviderSlot)

        let config = StoreConfiguration(storage: storage)

        XCTAssertEqual(config.visionProvider, .ollama)
        XCTAssertEqual(config.visionBaseURLString, "http://10.0.0.5:11434")
        XCTAssertEqual(config.unreadableVisionSlot?.providerRawValue, "warpdrive")
        XCTAssertTrue(config.llmServerBaseURLStrings.contains("http://127.0.0.1:9998"))

        config.visionModelName = "llava:34b"
        XCTAssertNil(config.unreadableVisionSlot)
        XCTAssertNil(storage.data(forKey: Keys.visionNewerProviderSlot))
    }

    /// A newer build's override in the side key is kept unread and overrides nothing; written
    /// back whole by an unrelated save; replaced by the person's edit.
    func testANewerBuildsOverrideInTheSideKey_isKept_andAppliesNothing() throws {
        let side = Data(#"{"baseURLString":"http://127.0.0.1:9100","modelName":"j","provider":"warpdrive"}"#.utf8)
        storage.set(side, forKey: Keys.mcpJudgeLLMOverrideNewerProvider)
        let config = StoreConfiguration(storage: storage)

        let kept = try XCTUnwrap(config.mcpJudgeLLMOverride)
        XCTAssertTrue(kept.overridesNothing)
        XCTAssertEqual(kept.unreadable?.provider, "warpdrive")
        XCTAssertTrue(config.llmServerBaseURLStrings.contains("http://127.0.0.1:9100"))

        config.mcpJudgeLLMOverride = kept
        XCTAssertEqual(StoreConfiguration(storage: storage).mcpJudgeLLMOverride?.unreadable?.provider, "warpdrive")

        config.writeOverride(\.mcpJudgeLLMOverride, \.modelName, "mine")
        XCTAssertNil(storage.data(forKey: Keys.mcpJudgeLLMOverrideNewerProvider))
        XCTAssertEqual(StoreConfiguration(storage: storage).mcpJudgeLLMOverride?.modelName, "mine")
    }

    /// A newer build's benchmark target in the side key: 2.0.0's target runs; the kept one is
    /// named and noticed; a pick replaces it.
    func testANewerBuildsBenchmarkTargetInTheSideKey_runsOn200sTarget() {
        storage.set(
            Data(#"{"baseURLString":"http:\/\/10.0.0.4:1234","modelName":"m","provider":"lmStudio"}"#.utf8),
            forKey: Keys.benchmarkTarget)
        storage.set(Data(#"{"provider":"warpdrive","baseURLString":"http://127.0.0.1:9997","modelName":"w"}"#.utf8),
                    forKey: Keys.benchmarkTargetNewerProvider)

        let config = StoreConfiguration(storage: storage)

        XCTAssertEqual(config.benchmarkTarget, BenchmarkTarget(provider: .lmStudio, baseURLString: lmBox, modelName: "m"))
        XCTAssertEqual(config.unreadableBenchmarkTarget?.providerRawValue, "warpdrive")
        XCTAssertTrue(config.llmServerBaseURLStrings.contains("http://127.0.0.1:9997"))

        config.benchmarkTarget = BenchmarkTarget(provider: .splash, baseURLString: splashURL, modelName: "s")
        XCTAssertNil(config.unreadableBenchmarkTarget)
        XCTAssertEqual(StoreConfiguration(storage: storage).benchmarkTarget?.provider, .splash)
        XCTAssertEqual(Release200.benchmarkTarget(in: storage)?.provider, .lmStudio, "2.0.0's target is still its own")
    }

    /// With only a target this build cannot read, opening the screen seeds in memory and the kept
    /// one survives — wherever it is kept.
    func testAnUnreadableSideTargetAlone_survivesTheScreensSeed() {
        let side = Data(#"{"provider":"warpdrive","baseURLString":"http://127.0.0.1:9997","modelName":"w"}"#.utf8)
        storage.set(side, forKey: Keys.benchmarkTargetNewerProvider)
        let config = StoreConfiguration(storage: storage)

        config.seedBenchmarkTargetIfNeeded()

        XCTAssertNotNil(config.benchmarkTarget)
        XCTAssertEqual(storage.data(forKey: Keys.benchmarkTargetNewerProvider), side)
        XCTAssertNil(storage.data(forKey: Keys.benchmarkTarget), "the seed is not a choice")
    }

    // MARK: - Servers the app may dial

    /// Every address a setting names stays named, in whichever place it is stored — 2.0.0's own
    /// slot beside Splash's included, since 2.0.0 sends prompts there.
    func testWhileSplashIsLive_the200SlotsAddressesStayNamed() {
        store200GlobalSlot()
        Release200.setSettingsOverride(
            .init(baseURLString: "http://10.0.0.9:11434", modelName: "j", provider: .ollama),
            forKey: Release200.Key.bashJudgeLLMOverride, in: storage)
        storage.set("http://10.0.0.6:1234", forKey: Release200.Key.visionBaseURL)
        storage.set(
            Data(#"{"baseURLString":"http:\/\/10.0.0.7:1234","modelName":"m","provider":"lmStudio"}"#.utf8),
            forKey: Release200.Key.benchmarkTarget)
        let config = StoreConfiguration(storage: storage)
        chooseSplash(config)
        config.bashJudgeLLMOverride = splashOverride
        config.visionProvider = .splash
        config.visionBaseURLString = "http://127.0.0.1:8001"
        config.benchmarkTarget = BenchmarkTarget(provider: .splash, baseURLString: "http://127.0.0.1:8002", modelName: "s")

        let named = Set(StoreConfiguration(storage: storage).llmServerBaseURLStrings)
        for address in [lmBox, splashURL, "http://10.0.0.9:11434", "http://10.0.0.6:1234", "http://10.0.0.7:1234",
                        "http://127.0.0.1:8001", "http://127.0.0.1:8002"] {
            XCTAssertTrue(named.contains(address), "\(address) is named: \(named.sorted())")
        }
    }

    // MARK: - Reset

    /// A reset clears every place, Splash's included: nothing comes back on the next launch.
    func testResetToDefaults_clearsSplashsPlaces_inMemoryAndOnDisk() {
        store200GlobalSlot()
        let config = StoreConfiguration(storage: storage)
        chooseSplash(config)
        config.visionProvider = .splash
        config.bashJudgeLLMOverride = splashOverride
        config.benchmarkTarget = BenchmarkTarget(provider: .splash, baseURLString: splashURL, modelName: "s")
        config.benchmarkExcludedProviders = [.splash]

        config.resetToDefaults()

        for reloaded in [config, StoreConfiguration(storage: storage)] {
            XCTAssertEqual(reloaded.llmProvider, .lmStudio)
            XCTAssertEqual(reloaded.llmBaseURLString, LLMProvider.lmStudio.defaultBaseURL)
            XCTAssertNil(reloaded.visionProvider)
            XCTAssertNil(reloaded.bashJudgeLLMOverride)
            XCTAssertNil(reloaded.benchmarkTarget)
            XCTAssertTrue(reloaded.benchmarkExcludedProviders.isEmpty)
            XCTAssertFalse(reloaded.llmServerBaseURLStrings.contains(lmBox), "nothing of 2.0.0's slot is kept either")
        }
    }

    // MARK: - Headless

    /// The headless runner's in-memory configuration runs on Splash like any other storage.
    func testTheHeadlessInMemoryConfiguration_runsOnSplash() throws {
        let headless = try JSONCoderFactory.makeWireDecoder().decode(
            HeadlessConfig.self,
            from: Data(#"{"projectPath":"/p","taskTitle":"T","supervisorTask":"S","provider":"splash","model":"m"}"#.utf8))
        let config = HeadlessRunner.makeConfiguration(config: headless)

        XCTAssertEqual(config.globalLLMConfig.provider, .splash)
        XCTAssertEqual(config.globalLLMConfig.baseURLString, LLMProvider.splash.defaultBaseURL)
        XCTAssertEqual(config.globalLLMConfig.modelName, "m")
    }
}

/// `InMemoryConfigurationStorage` that also records every key written or removed — "loading
/// writes nothing" is a claim about that log.
nonisolated final class RecordingConfigurationStorage: ConfigurationStorage, @unchecked Sendable {
    private let inner = InMemoryConfigurationStorage()
    private let lock = NSLock()
    private var log: [String] = []

    var writtenKeys: [String] {
        lock.lock(); defer { lock.unlock() }
        return log
    }

    func resetLog() {
        lock.lock(); defer { lock.unlock() }
        log = []
    }

    private func record(_ key: String) {
        lock.lock(); defer { lock.unlock() }
        log.append(key)
    }

    func string(forKey key: String) -> String? { inner.string(forKey: key) }
    func bool(forKey key: String) -> Bool { inner.bool(forKey: key) }
    func data(forKey key: String) -> Data? { inner.data(forKey: key) }
    func object(forKey key: String) -> Any? { inner.object(forKey: key) }
    func set(_ value: Any?, forKey key: String) { record(key); inner.set(value, forKey: key) }
    func removeObject(forKey key: String) { record(key); inner.removeObject(forKey: key) }
}
