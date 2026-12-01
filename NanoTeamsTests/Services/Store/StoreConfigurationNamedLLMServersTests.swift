import XCTest

@testable import NanoTeams

/// Which LLM server addresses a setting NAMES — the list whose loopback ports the `bash` Seatbelt
/// sandbox reserves (`StoreConfiguration.llmServerBaseURLStrings`, rule #411).
///
/// One rule for every provider: a provider's default address is reserved only when a setting
/// names it, and the set never drops an address the app sends prompts to. Ports are read through
/// `SeatbeltSandbox.llmServerPorts(of:interfaceAddresses: [])` — the production reader, with no
/// LAN interface so an address on this Mac is loopback only.
@MainActor
final class StoreConfigurationNamedLLMServersTests: XCTestCase {

    private var storage: InMemoryConfigurationStorage!
    private var config: StoreConfiguration!

    override func setUp() async throws {
        try await super.setUp()
        storage = InMemoryConfigurationStorage()
        config = StoreConfiguration(storage: storage)
    }

    override func tearDown() async throws {
        config = nil
        storage = nil
        try await super.tearDown()
    }

    private func ports(_ configuration: StoreConfiguration? = nil) -> [UInt16] {
        SeatbeltSandbox.llmServerPorts(
            of: (configuration ?? config).llmServerBaseURLStrings, interfaceAddresses: [])
    }

    private static func port(of provider: LLMProvider) throws -> UInt16 {
        try XCTUnwrap(SeatbeltSandbox.loopbackPort(
            of: try XCTUnwrap(URL(string: provider.defaultBaseURL)), interfaceAddresses: []))
    }

    // MARK: - A fresh install

    /// A never-edited install talks to its provider's default from the first poll, so that one
    /// address is named — and no other provider's.
    ///
    /// RED: append every provider's `defaultBaseURL` (the shape before 2026-11-30) → each fresh
    /// install reserves all three, `8000` included, and a role's `python3 -m http.server` is
    /// refused on a Mac that has never run Splash.
    func testAFreshInstall_namesExactlyItsOwnProvidersDefault() throws {
        for provider in LLMProvider.allCases {
            let storage = InMemoryConfigurationStorage()
            if provider != StoreConfiguration.defaultLLMProvider {
                storage.set(provider.rawValue, forKey: StoreConfiguration.Keys.llmProvider)
            }
            let fresh = StoreConfiguration(storage: storage)
            XCTAssertEqual(fresh.llmProvider, provider, "the premise")
            XCTAssertEqual(ports(fresh), [try Self.port(of: provider)], "\(provider)")
        }
    }

    /// RED: drop `llmBaseURLString` from the list → the server every step sends its prompts to
    /// is open to a role's `bash` until the first request reserves it.
    func testTheGlobalSlotsEffectiveAddress_isNamed_customPortIncluded() {
        config.llmBaseURLString = "http://127.0.0.1:4321"
        XCTAssertEqual(ports(), [4321])
    }

    /// Nothing names 8000, so nothing reserves it — the case this rule was written for.
    func testNoSettingNamingSplashsDefault_leavesItsPortOpen() {
        XCTAssertFalse(ports().contains(8000), "\(ports())")
        XCTAssertFalse(ports().contains(11434), "\(ports())")
    }

    // MARK: - Switching provider

    /// A flip remembers the address it leaves (`providerEndpointMemory`), and a flip back dials
    /// it at once — so it stays named, and both addresses are reserved after a look at Splash.
    ///
    /// RED: name only the ACTIVE provider's address → the LM Studio server the person switched
    /// away from, and returns to with one click, is open to a role while Splash is active.
    func testSwitchingProvider_keepsTheAddressLeftBehindNamed() throws {
        let lmStudio = try Self.port(of: .lmStudio)
        let splash = try Self.port(of: .splash)
        config.llmProvider = .splash
        XCTAssertEqual(ports(), [lmStudio, splash].sorted())
        config.llmProvider = .lmStudio
        XCTAssertEqual(ports(), [lmStudio, splash].sorted(), "Splash is remembered now")
        XCTAssertFalse(ports().contains(try Self.port(of: .ollama)), "never visited, never named")
    }

    /// The memory is persisted, and so is what it names.
    func testTheRememberedAddress_staysNamedAcrossARelaunch() {
        config.llmBaseURLString = "http://127.0.0.1:1300"
        config.llmProvider = .ollama
        let reloaded = StoreConfiguration(storage: storage)
        XCTAssertTrue(ports(reloaded).contains(1300), "\(ports(reloaded))")
    }

    // MARK: - Every other setting that names a server

    /// The Vision, judge, team-generation and benchmark addresses are named whether or not their
    /// feature is switched on — switching one on dials it at once.
    func testEveryOverrideAndTheBenchmarkTarget_areNamed() {
        config.visionEnabled = false
        config.visionBaseURLString = "http://127.0.0.1:2001"
        config.bashJudgeLLMOverride = LLMOverride(baseURLString: "http://localhost:2002")
        config.computerUseJudgeLLMOverride = LLMOverride(baseURLString: "http://[::1]:2003")
        config.mcpJudgeLLMOverride = LLMOverride(baseURLString: "http://127.0.0.1:2004")
        config.teamGenLLMOverride = LLMOverride(baseURLString: "http://127.0.0.1:2005", provider: .splash)
        config.benchmarkTarget = BenchmarkTarget(
            provider: .ollama, baseURLString: "http://127.0.0.1:2006", modelName: "m")

        XCTAssertEqual(ports(), [1234, 2001, 2002, 2003, 2004, 2005, 2006])
    }

    /// An address confirmed on the benchmark sweep is persisted as the sweep's own, so it is
    /// named from then on (the sweep dials it only after that).
    ///
    /// RED: keep the confirmation in the sweep alone → the confirmed server is dialled while its
    /// port is open to every role's `bash`.
    func testAnAddressConfirmedOnTheSweep_isNamed_andKnown() {
        config.confirmLLMEndpoint(LLMProvider.splash.defaultBaseURL, for: .splash)

        XCTAssertTrue(ports().contains(8000), "\(ports())")
        XCTAssertEqual(config.knownLLMEndpoints(for: .splash), [LLMProvider.splash.defaultBaseURL])
        let reloaded = StoreConfiguration(storage: storage)
        XCTAssertEqual(reloaded.knownLLMEndpoints(for: .splash), [LLMProvider.splash.defaultBaseURL],
                       "the sweep seeds the row from it on the next launch")
    }

    /// The same for the provider Settings → LLM runs on: a second address for it, confirmed on the
    /// sweep, is what that row seeds from after a relaunch — and a flip away does not overwrite it.
    ///
    /// RED: keep the confirmation in the provider memory → the relaunch seeds the row from the live
    /// address (`knownLLMEndpoints(for:).first` is `llmBaseURLString`), and the next flip away
    /// replaces it with the live address.
    func testAnAddressConfirmedForTheActiveProvider_seedsItsRowAfterARelaunch() {
        XCTAssertEqual(config.llmProvider, .lmStudio, "the premise")
        config.confirmLLMEndpoint("http://127.0.0.1:1235", for: .lmStudio)

        let reloaded = StoreConfiguration(storage: storage)
        XCTAssertEqual(reloaded.knownLLMEndpoints(for: .lmStudio).first, "http://127.0.0.1:1235")
        XCTAssertEqual(reloaded.llmBaseURLString, LLMProvider.lmStudio.defaultBaseURL, "Settings → LLM is not touched")
        reloaded.llmProvider = .ollama
        XCTAssertEqual(reloaded.knownLLMEndpoints(for: .lmStudio).first, "http://127.0.0.1:1235", "a flip away keeps it")
        XCTAssertTrue(ports(reloaded).contains(1235), "\(ports(reloaded))")
    }

    /// Confirming the live address of the active provider takes the sweep's own address back:
    /// the row follows Settings → LLM again.
    /// RED: write nothing for the live address → the row keeps seeding from the second address.
    func testConfirmingTheLiveAddress_takesTheSweepsOwnAddressBack() {
        config.confirmLLMEndpoint("http://127.0.0.1:1235", for: .lmStudio)
        config.confirmLLMEndpoint(LLMProvider.lmStudio.defaultBaseURL + "/", for: .lmStudio)

        XCTAssertEqual(config.knownLLMEndpoints(for: .lmStudio), [LLMProvider.lmStudio.defaultBaseURL])
        XCTAssertEqual(StoreConfiguration(storage: storage).knownLLMEndpoints(for: .lmStudio),
                       [LLMProvider.lmStudio.defaultBaseURL])
        XCTAssertNil(config.sweepConfirmedEndpoint(for: .lmStudio))
        XCTAssertNil(storage.data(forKey: UserDefaultsKeys.benchmarkSweepEndpoints), "an empty memory is no key")
    }

    /// A confirmation is the sweep's own: Settings → LLM's provider memory is untouched, so a flip
    /// restores what Settings → LLM last ran on, never an address accepted on the benchmark screen.
    /// A blank address is not an address.
    ///
    /// RED: write confirmations into the provider memory → a flip to Ollama lands on the address
    /// the sweep was pointed at, with no edit in Settings → LLM.
    func testAConfirmation_leavesTheProviderMemoryAlone() {
        config.confirmLLMEndpoint("   ", for: .ollama)
        XCTAssertEqual(config.knownLLMEndpoints(for: .ollama), [], "a blank address is not an address")
        config.confirmLLMEndpoint("http://127.0.0.1:11500", for: .ollama)
        XCTAssertNil(storage.data(forKey: UserDefaultsKeys.llmProviderEndpoints))

        config.llmProvider = .ollama
        XCTAssertEqual(config.llmBaseURLString, LLMProvider.ollama.defaultBaseURL)
        XCTAssertEqual(config.knownLLMEndpoints(for: .ollama).first, "http://127.0.0.1:11500",
                       "the sweep row still seeds from what was confirmed on it")
    }

    /// A reset forgets the sweep's addresses with every other setting.
    func testAResetForgetsTheSweepsAddresses() {
        config.confirmLLMEndpoint("http://127.0.0.1:11500", for: .ollama)
        config.resetToDefaults()

        XCTAssertEqual(config.knownLLMEndpoints(for: .ollama), [])
        XCTAssertEqual(StoreConfiguration(storage: storage).knownLLMEndpoints(for: .ollama), [])
        XCTAssertFalse(ports().contains(11500))
    }

    // MARK: - Embeddings

    /// The embedding default is LM Studio's own address. It is named only while a setting names
    /// it — exploratory search on, or a chosen embedding config.
    ///
    /// RED: name `effectiveEmbeddingConfig` unconditionally → a Splash install that never turned
    /// exploratory search on reserves LM Studio's port too.
    func testTheEmbeddingServer_isNamedOnlyWhileASettingNamesIt() throws {
        let lmStudio = try Self.port(of: .lmStudio)
        storage.set(LLMProvider.splash.rawValue, forKey: StoreConfiguration.Keys.llmProvider)
        let fresh = StoreConfiguration(storage: storage)
        XCTAssertEqual(fresh.llmProvider, .splash, "the premise: a fresh Splash install")
        XCTAssertEqual(
            fresh.effectiveEmbeddingConfig.baseURLString.normalizedBaseURL,
            LLMProvider.lmStudio.defaultBaseURL.normalizedBaseURL,
            "the premise: the embedding default is LM Studio's own address")
        XCTAssertFalse(ports(fresh).contains(lmStudio), "search off, no config: \(ports(fresh))")
        XCTAssertNil(fresh.namedEmbeddingConfig)

        fresh.exploratorySearchEnabled = true
        XCTAssertTrue(ports(fresh).contains(lmStudio), "search on talks to the default: \(ports(fresh))")

        fresh.exploratorySearchEnabled = false
        fresh.exploratorySearchEmbeddingConfig = EmbeddingConfig(
            baseURLString: "http://127.0.0.1:2010", modelName: "nomic")
        XCTAssertTrue(ports(fresh).contains(2010), "a chosen config is named, search on or off")
        XCTAssertFalse(ports(fresh).contains(lmStudio))
    }

    // MARK: - Addresses that name no port here

    /// Another machine's server is no port of this Mac's; an unreadable address names nothing.
    func testANonLoopbackOrMalformedAddress_namesNoPort() {
        config.llmBaseURLString = "http://192.168.1.77:1234"
        config.visionBaseURLString = "not a url"
        config.bashJudgeLLMOverride = LLMOverride(baseURLString: "http://localhost:99999999999999999999")
        config.mcpJudgeLLMOverride = LLMOverride(baseURLString: "   ")

        XCTAssertTrue(config.llmServerBaseURLStrings.contains("http://192.168.1.77:1234"), "still named")
        XCTAssertEqual(ports(), [])
    }

    /// One server named by several settings is one port.
    func testOneAddressNamedTwice_isOnePort() {
        config.llmBaseURLString = "http://127.0.0.1:4321"
        config.visionBaseURLString = "http://localhost:4321/"
        config.teamGenLLMOverride = LLMOverride(baseURLString: "http://127.0.0.1:4321/v1")

        XCTAssertEqual(ports(), [4321])
    }

    /// A slot a newer build wrote with a provider this build does not know still names its
    /// address — that build sends prompts there.
    func testASlotWithAnUnknownProvider_stillNamesItsAddress() throws {
        storage.set("warpdrive", forKey: StoreConfiguration.Keys.llmProvider)
        storage.set("http://127.0.0.1:2020", forKey: UserDefaultsKeys.llmBaseURL)
        storage.set("warpdrive", forKey: UserDefaultsKeys.visionProvider)
        storage.set("http://127.0.0.1:2021", forKey: UserDefaultsKeys.visionBaseURL)
        storage.set(
            Data(#"{"baseURLString":"http://127.0.0.1:2022","provider":"warpdrive"}"#.utf8),
            forKey: UserDefaultsKeys.mcpJudgeLLMOverride)
        storage.set(
            Data(#"{"baseURLString":"http://127.0.0.1:2023","provider":"warpdrive"}"#.utf8),
            forKey: UserDefaultsKeys.teamGenLLMOverride)
        storage.set(
            Data(#"{"baseURLString":"http://127.0.0.1:2024","provider":"warpdrive"}"#.utf8),
            forKey: UserDefaultsKeys.computerUseJudgeLLMOverride)
        storage.set(
            Data(#"{"baseURLString":"http://127.0.0.1:2025","provider":"warpdrive"}"#.utf8),
            forKey: UserDefaultsKeys.bashJudgeLLMOverride)
        let reloaded = StoreConfiguration(storage: storage)

        XCTAssertEqual(ports(reloaded), [1234, 2020, 2021, 2022, 2023, 2024, 2025])
    }

    /// A benchmark target a newer build stored on a provider this build does not know is kept on
    /// disk — and that build sends the benchmark's prompts to its address, so the address is named.
    /// The screen's in-memory seed does not unname it.
    ///
    /// RED: name only a target this build can decode (`benchmarkTarget?.baseURLString`) → the
    /// newer build's benchmark server is open to every role's `bash`.
    func testAnUnreadableBenchmarkTarget_stillNamesItsAddress() {
        storage.set(
            Data(#"{"provider":"warpdrive","baseURLString":"http://127.0.0.1:2030","modelName":"w"}"#.utf8),
            forKey: UserDefaultsKeys.benchmarkTarget)
        let reloaded = StoreConfiguration(storage: storage)
        XCTAssertNil(reloaded.benchmarkTarget, "the premise: this build cannot read it")
        XCTAssertTrue(ports(reloaded).contains(2030), "\(ports(reloaded))")

        reloaded.seedBenchmarkTargetIfNeeded()
        XCTAssertTrue(ports(reloaded).contains(2030), "the in-memory seed is not a choice: \(ports(reloaded))")

        reloaded.benchmarkTarget = BenchmarkTarget(
            provider: .ollama, baseURLString: "http://127.0.0.1:2031", modelName: "m")
        XCTAssertFalse(ports(reloaded).contains(2030), "a pick replaces it: \(ports(reloaded))")
    }

    /// A stored target this build cannot decode AT ALL names nothing — there is no address to read.
    func testAnUndecodableBenchmarkTarget_namesNothing() {
        storage.set(Data("not json".utf8), forKey: UserDefaultsKeys.benchmarkTarget)
        let reloaded = StoreConfiguration(storage: storage)
        XCTAssertEqual(ports(reloaded), [1234])
    }
}
