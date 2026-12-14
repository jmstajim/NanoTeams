import XCTest

@testable import NanoTeams

/// `SplashClient`'s model surface: what `GET /v1/models` and `GET /status` are read as, and the
/// one thing the server lets a client do to its model (`POST /v1/memory/release`). Bodies are
/// Splash 1.7.4's, recorded 2026-11-29.
final class SplashClientSurfaceTests: XCTestCase {

    private static let base = "http://127.0.0.1:8000"
    private static let model = "unsloth/Qwen3.6-35B-A3B-GGUF:UD-Q4_K_M"

    private final class RoutingSession: NetworkSession, @unchecked Sendable {
        var routes: [String: (status: Int, body: String)] = [:]
        var transportError: Error?
        private(set) var requests: [URLRequest] = []

        func sessionData(for request: URLRequest) async throws -> (Data, URLResponse) {
            requests.append(request)
            if let transportError { throw transportError }
            let key = "\(request.httpMethod ?? "GET") \(request.url?.path ?? "")"
            let route = routes[key] ?? (status: 404, body: #"{"error":{"message":"not found","type":"invalid_request_error","code":"not_found"}}"#)
            return (Data(route.body.utf8), HTTPURLResponse(
                url: request.url!, statusCode: route.status, httpVersion: nil, headerFields: nil)!)
        }

        func sessionBytes(for request: URLRequest) async throws -> (URLSession.AsyncBytes, URLResponse) {
            XCTFail("the model surface streams nothing")
            throw URLError(.badServerResponse)
        }
    }

    private var session: RoutingSession!

    override func setUp() {
        super.setUp()
        session = RoutingSession()
        session.routes["GET /v1/models"] = (200, Self.recordedModels)
        session.routes["GET /status"] = (200, Self.status(released: false, restoring: false))
    }

    override func tearDown() {
        session = nil
        super.tearDown()
    }

    /// Verbatim from the live server.
    private static let recordedModels = #"{"object":"list","data":[{"id":"unsloth/Qwen3.6-35B-A3B-GGUF:UD-Q4_K_M","object":"model","created":0,"owned_by":"splash","max_model_len":131072,"context_length":131072,"vision":true,"input_modalities":["text","image","pdf"],"limits":{"request_bytes":134217728,"images":64,"image_bytes":33554432,"image_aspect":200,"pdf_bytes":67108864,"pdf_pages":64},"reasoning":{"thinks":true,"efforts":[],"default":null}}],"models":[{"name":"unsloth/Qwen3.6-35B-A3B-GGUF:UD-Q4_K_M","description":"Splash resident model","release_date":""}]}"#

    /// The earlier model on the same server, with named reasoning efforts.
    private static let bonsaiModels = #"{"object":"list","data":[{"id":"prism-ml/Ternary-Bonsai-2-27B-gguf:PQ2_0","object":"model","created":0,"owned_by":"splash","max_model_len":131072,"context_length":131072,"vision":false,"reasoning":{"thinks":true,"efforts":["low","medium","xhigh"],"default":"xhigh"}}]}"#

    private static func aliased(_ canonical: String, alias: String) -> String {
        #"{"object":"list","data":[{"id":"\#(alias)","object":"model","owned_by":"splash","root":"\#(canonical)","context_length":65536,"vision":false},{"id":"\#(canonical)","object":"model","owned_by":"splash","context_length":65536,"vision":false}]}"#
    }

    private static func status(released: Bool, restoring: Bool, concurrent: Int = 4) -> String {
        #"{"schema_version":8,"ready":true,"maximum_context_tokens":131072,"weights":{"idle_release_seconds":600,"released":\#(released),"restoring":\#(restoring),"restores":0,"restore_failures":0},"instance":{"id":"e50d138dda304882c9f21a32","pid":32788,"model":"unsloth/Qwen3.6-35B-A3B-GGUF:UD-Q4_K_M","host":"127.0.0.1","port":8000,"started_at":1795990200.33},"identity":{"cache":{"build_id":"src-d10123a38bc294e8","block_tokens":32}},"memory_plan":{"valid":true,"budget":{"concurrent_requests":\#(concurrent),"kv_page_tokens":32}}}"#
    }

    private var client: SplashClient { SplashClient(session: session, tokenResolver: StubLLMTokenResolver([Self.base: "sk"])) }

    private func config(_ model: String = SplashClientSurfaceTests.model) -> LLMConfig {
        LLMConfig(provider: .splash, baseURLString: Self.base, modelName: model)
    }

    // MARK: - fetchModels

    func testFetchModels_isTheOneServedModel_withNothingInferred() async throws {
        let models = try await client.fetchModels(config: config(), visionOnly: false)
        XCTAssertEqual(models, [LLMModelInfo(name: Self.model)])
        XCTAssertNil(models.first?.quantization, "the `:UD-Q4_K_M` tag is the server's label, not a parsed quantization")
        XCTAssertNil(models.first?.format)
        XCTAssertEqual(session.requests.first?.url?.absoluteString, "http://127.0.0.1:8000/v1/models")
        XCTAssertEqual(session.requests.first?.value(forHTTPHeaderField: "Authorization"), "Bearer sk")
    }

    /// An alias is the same model under another name — one row, not two.
    func testFetchModels_offersTheModelsOwnName_notItsAliases() async throws {
        session.routes["GET /v1/models"] = (200, Self.aliased("org/model:Q4", alias: "local"))
        let names = try await client.fetchModels(config: config(), visionOnly: false).map(\.name)
        XCTAssertEqual(names, ["org/model:Q4"])
    }

    func testFetchModels_visionOnly_filtersOnTheServersFlag() async throws {
        let seeing = try await client.fetchModels(config: config(), visionOnly: true)
        XCTAssertEqual(seeing.map(\.name), [Self.model])
        session.routes["GET /v1/models"] = (200, Self.bonsaiModels)
        let blind = try await client.fetchModels(config: config(), visionOnly: true)
        XCTAssertEqual(blind, [])
    }

    /// LM Studio and Ollama both answer `/v1/models` too. Their listing is not Splash's.
    func testFetchModels_refusesAnotherServersListing() async {
        let foreign = [
            #"{"object":"list","data":[{"id":"qwen3.5-9b","object":"model","owned_by":"organization_owner"}]}"#,
            #"{"object":"list","data":[{"id":"gpt-oss:20b","object":"model","owned_by":"library"}]}"#,
            #"{"object":"list","data":[{"id":"a","owned_by":"splash"},{"id":"b","owned_by":"someone"}]}"#,
            #"{"object":"list","data":[{"id":"a"}]}"#,
            #"{"object":"list","data":[]}"#,
            "<html>hello</html>",
            "",
        ]
        for body in foreign {
            session.routes["GET /v1/models"] = (200, body)
            do {
                _ = try await client.fetchModels(config: config(), visionOnly: false)
                XCTFail("accepted: \(body)")
            } catch {
                XCTAssertEqual(
                    error as? LLMClientError,
                    .providerError("A server answered at http://127.0.0.1:8000, but not as Splash. Check the address and the provider."),
                    body)
            }
        }
    }

    func testFetchModels_surfacesARefusal_andATransportFailure() async {
        session.routes["GET /v1/models"] = (401, #"{"error":{"message":"invalid or missing API key","type":"invalid_request_error","code":"authentication_error"}}"#)
        do {
            _ = try await client.fetchModels(config: config(), visionOnly: false)
            XCTFail("expected a throw")
        } catch {
            guard case .badHTTPStatus(401, _)? = error as? LLMClientError else { return XCTFail("\(error)") }
        }

        session.transportError = URLError(.cannotConnectToHost)
        do {
            _ = try await client.fetchModels(config: config(), visionOnly: false)
            XCTFail("expected a throw")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .cannotConnectToHost)
        }
    }

    func testFetchModels_invalidBaseURL() async {
        do {
            _ = try await client.fetchModels(
                config: LLMConfig(provider: .splash, baseURLString: "", modelName: "m"), visionOnly: false)
            XCTFail("expected a throw")
        } catch {
            XCTAssertEqual(error as? LLMClientError, .invalidBaseURL(""))
        }
        XCTAssertTrue(session.requests.isEmpty)
    }

    func testEmbeddingModels_areNone_andLoadIsRefused() async throws {
        let embedding = try await client.fetchEmbeddingModels(config: config())
        XCTAssertEqual(embedding, [], "Splash has no embeddings route")
        do {
            _ = try await client.loadModel(provider: .splash, modelName: Self.model, baseURLString: Self.base)
            XCTFail("Splash has no load route")
        } catch {
            XCTAssertEqual(error as? LLMClientError, .providerError("model lifecycle not supported by this client"))
        }
        XCTAssertTrue(session.requests.isEmpty, "neither sends a request")
    }

    // MARK: - Capabilities of the served model

    func testVisionAndContext_areReadFromTheServedEntry() async {
        let vision = await client.modelSupportsVision(config: config())
        let context = await client.modelContextLength(config: config())
        XCTAssertEqual(vision, true)
        XCTAssertEqual(context, 131072)

        session.routes["GET /v1/models"] = (200, Self.bonsaiModels)
        let blind = await client.modelSupportsVision(config: config("prism-ml/Ternary-Bonsai-2-27B-gguf:PQ2_0"))
        XCTAssertEqual(blind, false)
    }

    func testContext_fallsBackToMaxModelLen_andIsNeverZero() async {
        session.routes["GET /v1/models"] = (200, #"{"data":[{"id":"m","owned_by":"splash","max_model_len":32768}]}"#)
        let fallback = await client.modelContextLength(config: config("m"))
        XCTAssertEqual(fallback, 32768)

        session.routes["GET /v1/models"] = (200, #"{"data":[{"id":"m","owned_by":"splash","context_length":0,"max_model_len":0}]}"#)
        let zero = await client.modelContextLength(config: config("m"))
        XCTAssertNil(zero)

        session.routes["GET /v1/models"] = (200, #"{"data":[{"id":"m","owned_by":"splash","context_length":"big"}]}"#)
        let mistyped = await client.modelContextLength(config: config("m"))
        XCTAssertNil(mistyped)
        let noVision = await client.modelSupportsVision(config: config("m"))
        XCTAssertNil(noVision, "an absent flag is not `false`")
    }

    /// Capability queries (`vision`, `context_length`, tool calling) fall back to the server's
    /// primary served entry for a blank or stale slot name — Splash serves one model per process
    /// and auto-selects it. `modelLoadDetails` stays strict to exact `entry(named:)`.
    func testCapabilities_fallBackToPrimaryEntry_forStaleOrBlankName_whileLoadDetailsStaysStrict() async {
        for name in ["prism-ml/Ternary-Bonsai-2-27B-gguf:PQ2_0", ""] {
            let slot = config(name)
            let vision = await client.modelSupportsVision(config: slot)
            let context = await client.modelContextLength(config: slot)
            let tools = await client.toolCallingSupport(config: slot)
            let details = await client.modelLoadDetails(config: slot)
            XCTAssertEqual(vision, true, "name=\(name)")
            XCTAssertEqual(context, 131_072, "name=\(name)")
            XCTAssertEqual(tools, true, "name=\(name)")
            XCTAssertNil(details, "modelLoadDetails stays strict for name=\(name)")
        }

        // Alias entry omitting `context_length` and `vision` inherits from the primary entry.
        session.routes["GET /v1/models"] = (
            200,
            #"{"object":"list","data":[{"id":"org/m","object":"model","owned_by":"splash","context_length":65536,"vision":true},{"id":"local","object":"model","owned_by":"splash","root":"org/m"}]}"#)
        let inheritedAliasContext = await client.modelContextLength(config: config("local"))
        let inheritedAliasVision = await client.modelSupportsVision(config: config("local"))
        XCTAssertEqual(inheritedAliasContext, 65_536)
        XCTAssertEqual(inheritedAliasVision, true)

        // Alias-only listing (no `root == nil` entry): falls back to the first entry.
        session.routes["GET /v1/models"] = (
            200,
            #"{"object":"list","data":[{"id":"alias-only","object":"model","owned_by":"splash","root":"org/m","context_length":32768,"vision":false}]}"#)
        let aliasContext = await client.modelContextLength(config: config("stale"))
        let aliasVision = await client.modelSupportsVision(config: config(""))
        let aliasTools = await client.toolCallingSupport(config: config("stale"))
        XCTAssertEqual(aliasContext, 32_768)
        XCTAssertEqual(aliasVision, false)
        XCTAssertEqual(aliasTools, true)

        // Unreachable server: all four return nil.
        session.routes["GET /v1/models"] = (503, "down")
        let downVision = await client.modelSupportsVision(config: config("stale"))
        let downContext = await client.modelContextLength(config: config("stale"))
        let downTools = await client.toolCallingSupport(config: config("stale"))
        let downDetails = await client.modelLoadDetails(config: config("stale"))
        XCTAssertNil(downVision)
        XCTAssertNil(downContext)
        XCTAssertNil(downTools)
        XCTAssertNil(downDetails)
    }

    // MARK: - Served model

    /// What the step loop asks before it pins a mode: the recorded listing is one model, under
    /// its name, with its window and vision flag — whatever the slot is configured with.
    func testServedModel_isTheListingsOneModel_whateverTheSlotNames() async {
        let served = await client.servedModel(config: config("org/old:Q4"))
        XCTAssertEqual(served.model, ServedModel(names: [Self.model], contextLength: 131_072, vision: true))
        XCTAssertEqual(session.requests.map { $0.url?.path }, ["/v1/models"])
    }

    /// The alias listing: the model's own name first, then the alias.
    func testServedModel_ofAnAliasedServer_namesBoth_ownFirst() async {
        session.routes["GET /v1/models"] = (200, Self.aliased("org/model:Q4", alias: "local"))
        let served = await client.servedModel(config: config("anything"))
        XCTAssertEqual(served.model?.names, ["org/model:Q4", "local"])
        XCTAssertEqual(served.model?.contextLength, 65_536)
        XCTAssertEqual(served.model?.vision, false)
    }

    /// Every way of not knowing is `.unknown` — never an empty model and never a guess, because
    /// the step loop reads it as "let the server judge": no answer, and a refusal, which the
    /// request then meets itself.
    func testServedModel_isUnknown_whenNothingWasLearned() async {
        var answers: [ServedModelReading] = []
        session.routes["GET /v1/models"] = (503, "down")
        answers.append(await client.servedModel(config: config()))
        session.routes["GET /v1/models"] = (401, #"{"error":{"message":"Invalid API key","type":"authentication_error","code":"invalid_api_key"}}"#)
        answers.append(await client.servedModel(config: config()))
        session.transportError = URLError(.timedOut)
        answers.append(await client.servedModel(config: config()))
        XCTAssertEqual(answers, [.unknown, .unknown, .unknown])
    }

    /// A 2xx that is not Splash's own listing is ANOTHER server on the address — LM Studio's
    /// listing, or Ollama's empty one (`{"object":"list","data":[]}` is what Ollama answers with
    /// no model pulled; Splash always lists the one it serves). Judged by the reachability rule,
    /// so the step and Test Connection agree.
    ///
    /// RED: read every unreadable listing as `.unknown` → the step sends its chat to LM Studio
    /// under Splash's name.
    func testServedModel_isAnotherServer_whenA2xxIsNotSplashsListing() async {
        var answers: [ServedModelReading] = []
        session.routes["GET /v1/models"] = (200, #"{"data":[{"id":"\#(Self.model)","owned_by":"organization_owner"}]}"#)
        answers.append(await client.servedModel(config: config()))
        session.routes["GET /v1/models"] = (200, #"{"object":"list","data":[]}"#)
        answers.append(await client.servedModel(config: config()))
        session.routes["GET /v1/models"] = (200, "<html>not an API</html>")
        answers.append(await client.servedModel(config: config()))
        XCTAssertEqual(answers, [.foreignServer, .foreignServer, .foreignServer])
    }

    // MARK: - Tool calling

    func testToolCalling_isSupported_forTheServedModel_andItsAlias() async {
        let served = await client.toolCallingSupport(config: config())
        XCTAssertEqual(served, true)

        session.routes["GET /v1/models"] = (200, Self.aliased("org/model:Q4", alias: "local"))
        let alias = await client.toolCallingSupport(config: config("local"))
        let canonical = await client.toolCallingSupport(config: config("org/model:Q4"))
        XCTAssertEqual(alias, true)
        XCTAssertEqual(canonical, true)
    }

    /// Fail closed: every way of not knowing is `nil`, never `false` and never a guess.
    func testToolCalling_isUnknown_whenTheServerCannotVouch() async {
        var answers: [Bool?] = []

        session.routes["GET /v1/models"] = (200, #"{"data":[{"id":"\#(Self.model)","owned_by":"organization_owner"}]}"#)
        answers.append(await client.toolCallingSupport(config: config()))
        session.routes["GET /v1/models"] = (503, "down")
        answers.append(await client.toolCallingSupport(config: config()))
        session.routes["GET /v1/models"] = (200, "{}")
        answers.append(await client.toolCallingSupport(config: config()))
        session.transportError = URLError(.timedOut)
        answers.append(await client.toolCallingSupport(config: config()))

        XCTAssertEqual(answers, [nil, nil, nil, nil])
        XCTAssertEqual(ToolCallingModeResolver.resolve(preference: .auto, providerSupport: answers[0]), .promptTaught)
    }

    // MARK: - Model details

    func testLoadDetails_ofALoadedModel() async {
        let details = await client.modelLoadDetails(config: config())
        XCTAssertEqual(details?.fields, [
            .init(label: "State", value: "Loaded"),
            .init(label: "Context length", value: "131072"),
            .init(label: "Vision", value: "Yes"),
            .init(label: "Concurrent requests", value: "4"),
        ])
    }

    func testLoadDetails_namesReleasedAndRestoringWeights_andTheEffortsAModelAccepts() async {
        session.routes["GET /v1/models"] = (200, Self.bonsaiModels)
        let bonsai = config("prism-ml/Ternary-Bonsai-2-27B-gguf:PQ2_0")

        session.routes["GET /status"] = (200, Self.status(released: true, restoring: false))
        let released = await client.modelLoadDetails(config: bonsai)
        XCTAssertEqual(released?.value(for: "State"), "Released")
        XCTAssertEqual(released?.value(for: "Vision"), "No")
        XCTAssertEqual(released?.value(for: "Reasoning efforts"), "low, medium, xhigh")

        session.routes["GET /status"] = (200, Self.status(released: true, restoring: true))
        let restoring = await client.modelLoadDetails(config: bonsai)
        XCTAssertEqual(restoring?.value(for: "State"), "Restoring")
    }

    /// `/status` wants the API key where one is set; without it the model's own facts still
    /// show and the residency claim is omitted rather than invented.
    func testLoadDetails_withoutStatus_omitsTheStateRatherThanGuessing() async {
        session.routes["GET /status"] = (401, "{}")
        let details = await client.modelLoadDetails(config: config())
        XCTAssertEqual(details?.fields.map(\.label), ["Context length", "Vision"])

        session.routes["GET /status"] = (200, #"{"schema_version":9}"#)
        let silent = await client.modelLoadDetails(config: config())
        XCTAssertEqual(silent?.fields.map(\.label), ["Context length", "Vision"])
    }

    // MARK: - Residency

    func testLoadedInstances_isTheServedModel_whenTheWeightsAreResident() async throws {
        let listing = try await client.listLoadedInstances(provider: .splash, baseURLString: Self.base)
        XCTAssertEqual(listing, .listed([LoadedModelInstance(modelName: Self.model, instanceID: Self.model)]))
    }

    func testLoadedInstances_isEmpty_whenTheWeightsWereReleased() async throws {
        session.routes["GET /status"] = (200, Self.status(released: true, restoring: false))
        let listing = try await client.listLoadedInstances(provider: .splash, baseURLString: Self.base)
        XCTAssertEqual(listing, .listed([]), "a real answer: nothing is resident")
    }

    /// Weights on their way back are resident for every purpose a caller has.
    func testLoadedInstances_countsRestoringWeightsAsResident() async throws {
        session.routes["GET /status"] = (200, Self.status(released: true, restoring: true))
        let listing = try await client.listLoadedInstances(provider: .splash, baseURLString: Self.base)
        XCTAssertEqual(listing.adoptable.map(\.modelName), [Self.model])
    }

    func testLoadedInstances_canonicalNameComesFirst_underAnAlias() async throws {
        session.routes["GET /v1/models"] = (200, Self.aliased("org/model:Q4", alias: "local"))
        let listing = try await client.listLoadedInstances(provider: .splash, baseURLString: Self.base)
        XCTAssertEqual(listing.adoptable.map(\.modelName), ["org/model:Q4"])
        // The alias rides the instance, so a reader can tell it from a name not served.
        XCTAssertEqual(listing.adoptable.map(\.aliases), [["local"]])
        let instance = try XCTUnwrap(listing.adoptable.first)
        XCTAssertTrue(instance.answers(to: "local"))
        XCTAssertTrue(instance.answers(to: " org/model:Q4 "))
        XCTAssertFalse(instance.answers(to: "org/other:Q4"))
        XCTAssertFalse(instance.answers(to: ""))
    }

    /// "Cannot tell" is `.unsupported`, never an empty list a caller would read as "clear".
    func testLoadedInstances_isUnsupported_whenTheServerCannotBeRead() async throws {
        var listings: [LoadedInstanceListing] = []
        session.routes["GET /status"] = (401, "{}")
        listings.append(try await client.listLoadedInstances(provider: .splash, baseURLString: Self.base))
        session.routes["GET /status"] = (200, "not json")
        listings.append(try await client.listLoadedInstances(provider: .splash, baseURLString: Self.base))
        session.routes["GET /status"] = (200, #"{"weights":{}}"#)
        listings.append(try await client.listLoadedInstances(provider: .splash, baseURLString: Self.base))
        session.routes["GET /status"] = (200, Self.status(released: false, restoring: false))
        session.routes["GET /v1/models"] = (200, #"{"data":[{"id":"x","owned_by":"library"}]}"#)
        listings.append(try await client.listLoadedInstances(provider: .splash, baseURLString: Self.base))
        session.transportError = URLError(.cannotConnectToHost)
        listings.append(try await client.listLoadedInstances(provider: .splash, baseURLString: Self.base))
        XCTAssertEqual(listings, Array(repeating: .unsupported, count: 5))
    }

    func testUnload_postsAnEmptyObjectToMemoryRelease() async throws {
        session.routes["POST /v1/memory/release"] = (200, #"{"released":true,"weights":{"released":true}}"#)
        try await client.unloadModel(provider: .splash, instanceID: Self.model, baseURLString: Self.base)
        let request = try XCTUnwrap(session.requests.last)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.absoluteString, "http://127.0.0.1:8000/v1/memory/release")
        XCTAssertEqual(request.httpBody, Data("{}".utf8), "the route takes no fields — any field is a 400")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer sk")
    }

    func testUnload_ofABusyEngine_isThrownAsWhatItIs() async {
        for status in [409, 503] {
            session.routes["POST /v1/memory/release"] = (status, #"{"error":{"message":"engine is busy with a request","type":"invalid_request_error","code":"engine_busy"}}"#)
            do {
                try await client.unloadModel(provider: .splash, instanceID: Self.model, baseURLString: Self.base)
                XCTFail("HTTP \(status) must throw")
            } catch {
                guard case .serverRefused(let refusal)? = error as? LLMClientError else { return XCTFail("\(error)") }
                XCTAssertEqual(refusal.code, "engine_busy")
                XCTAssertEqual(refusal.status, status)
                XCTAssertTrue(refusal.userDescription.contains("engine is busy with a request"))
            }
        }
    }

    // MARK: - Listing helpers

    func testServedNames_putTheModelsOwnNameFirst() throws {
        let listing = try XCTUnwrap(SplashClient.splashListing(from: Data(Self.aliased("org/model:Q4", alias: "local").utf8)))
        XCTAssertEqual(listing.servedNames, ["org/model:Q4", "local"])
        XCTAssertEqual(listing.entry(named: "local")?.root, "org/model:Q4")
        XCTAssertNil(listing.entry(named: "absent"))
    }

    func testStatus_weightsAreResident_followsTheServersDefinition() throws {
        func resident(_ json: String) throws -> Bool? {
            try JSONCoderFactory.makeWireDecoder().decode(SplashClient.StatusResponse.self, from: Data(json.utf8)).weightsAreResident
        }
        XCTAssertEqual(try resident(#"{"weights":{"released":false,"restoring":false}}"#), true)
        XCTAssertEqual(try resident(#"{"weights":{"released":true,"restoring":false}}"#), false)
        XCTAssertEqual(try resident(#"{"weights":{"released":true,"restoring":true}}"#), true)
        XCTAssertEqual(try resident(#"{"weights":{"released":true}}"#), false)
        XCTAssertNil(try resident(#"{"weights":{"restoring":true}}"#))
        XCTAssertNil(try resident("{}"))
        XCTAssertNil(try resident(#"{"weights":"gone"}"#))
    }
}
