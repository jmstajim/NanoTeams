import XCTest

@testable import NanoTeams

/// What the Exploratory Search embeddings card says an empty URL field means.
@MainActor
final class ExploratorySearchEmbeddingsCardLogicTests: XCTestCase {

    var configuration: StoreConfiguration!

    override func setUp() async throws {
        try await super.setUp()
        configuration = StoreConfiguration(storage: InMemoryConfigurationStorage())
    }

    override func tearDown() async throws {
        configuration = nil
        try await super.tearDown()
    }

    /// An empty field resolves to the embedding default — LM Studio's address — whatever the
    /// main LLM slot names, because embeddings are LM Studio's alone. RED: derive the
    /// placeholder from the main slot's URL → on a Splash or Ollama setup the card names a
    /// server the index never asks, one with no embeddings route at all.
    func testURLPlaceholder_isTheEmbeddingDefault_notTheMainSlotsAddress() async {
        XCTAssertEqual(
            ExploratorySearchEmbeddingsCard.urlPlaceholder,
            EmbeddingConfig.defaultNomicLMStudio.baseURLString)
        XCTAssertEqual(ExploratorySearchEmbeddingsCard.urlPlaceholder, LLMProvider.lmStudio.defaultBaseURL)
        for provider in LLMProvider.allCases where provider != .lmStudio {
            XCTAssertNotEqual(ExploratorySearchEmbeddingsCard.urlPlaceholder, provider.defaultBaseURL, "\(provider)")
        }
    }

    /// The empty field is what the index actually uses: nothing stored ⇒ the default.
    func testEmptyOverride_resolvesToThatSameDefault_onEveryMainProvider() async {
        for provider in LLMProvider.allCases {
            configuration.llmProvider = provider
            configuration.exploratorySearchEmbeddingConfig = nil
            XCTAssertEqual(
                configuration.effectiveEmbeddingConfig.baseURLString,
                ExploratorySearchEmbeddingsCard.urlPlaceholder, "\(provider)")
        }
    }

    // MARK: - What the card asks unprompted

    /// Opening the pane asks no server that no setting names: with search off and no embedding
    /// config chosen, LM Studio's default is a proposal, and a request to it would reserve its
    /// port from every role's `bash` (rule #411).
    ///
    /// RED: fetch `effectiveEmbeddingConfig.baseURLString` on appear (the shape before
    /// 2026-11-30) → a Splash install that opens Settings → Exploratory Search dials 1234 and
    /// SIGKILLs a role's command holding it.
    func testAppearFetchURL_isNothing_whileNoSettingNamesTheServer() async {
        configuration.llmProvider = .splash
        configuration.exploratorySearchEnabled = false
        configuration.exploratorySearchEmbeddingConfig = nil
        XCTAssertNil(ExploratorySearchEmbeddingsCard.appearFetchURL(for: configuration))
    }

    /// Search on talks to the default, so the default is named and asked.
    func testAppearFetchURL_isTheDefault_whileSearchIsOn() async {
        configuration.exploratorySearchEnabled = true
        XCTAssertEqual(
            ExploratorySearchEmbeddingsCard.appearFetchURL(for: configuration),
            EmbeddingConfig.defaultNomicLMStudio.baseURLString)
    }

    /// A chosen embedding config is named whether search is on or off.
    func testAppearFetchURL_isTheChosenServer_evenWithSearchOff() async {
        configuration.exploratorySearchEnabled = false
        configuration.exploratorySearchEmbeddingConfig = EmbeddingConfig(
            baseURLString: "http://127.0.0.1:2010", modelName: "nomic")
        XCTAssertEqual(ExploratorySearchEmbeddingsCard.appearFetchURL(for: configuration), "http://127.0.0.1:2010")
    }

    // MARK: - OverrideFields.build

    func testOverrideFieldsBuild_emptyOrNilReturnsNil() {
        var fields = ExploratorySearchEmbeddingsCard.OverrideFields(from: nil)
        XCTAssertNil(fields.build())

        fields.baseURLString = ""
        fields.modelName = ""
        XCTAssertNil(fields.build())
    }

    func testOverrideFieldsBuild_partialFieldsFillDefaults() {
        let defaults = EmbeddingConfig.defaultNomicLMStudio

        var urlOnly = ExploratorySearchEmbeddingsCard.OverrideFields(from: nil)
        urlOnly.baseURLString = "http://127.0.0.1:2010"
        let builtFromURL = urlOnly.build()
        XCTAssertEqual(builtFromURL?.baseURLString, "http://127.0.0.1:2010")
        XCTAssertEqual(builtFromURL?.modelName, defaults.modelName)
        XCTAssertEqual(builtFromURL?.batchSize, defaults.batchSize)
        XCTAssertEqual(builtFromURL?.requestTimeout, defaults.requestTimeout)

        var modelOnly = ExploratorySearchEmbeddingsCard.OverrideFields(from: nil)
        modelOnly.modelName = "custom-embed"
        let builtFromModel = modelOnly.build()
        XCTAssertEqual(builtFromModel?.baseURLString, defaults.baseURLString)
        XCTAssertEqual(builtFromModel?.modelName, "custom-embed")
    }

    func testOverrideFieldsBuild_preservesExistingConfigAndBothCustomValues() {
        let existing = EmbeddingConfig(
            baseURLString: "http://127.0.0.1:2020",
            modelName: "initial-model"
        )
        var fields = ExploratorySearchEmbeddingsCard.OverrideFields(from: existing)
        XCTAssertEqual(fields.build()?.baseURLString, "http://127.0.0.1:2020")
        XCTAssertEqual(fields.build()?.modelName, "initial-model")

        fields.baseURLString = "http://127.0.0.1:2030"
        fields.modelName = "updated-model"
        XCTAssertEqual(fields.build()?.baseURLString, "http://127.0.0.1:2030")
        XCTAssertEqual(fields.build()?.modelName, "updated-model")
    }
}
