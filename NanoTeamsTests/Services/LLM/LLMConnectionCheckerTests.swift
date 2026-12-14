import XCTest

@testable import NanoTeams

final class LLMConnectionCheckerTests: XCTestCase {

    // MARK: - MockNetworkSession

    private final class MockNetworkSession: NetworkSession, @unchecked Sendable {
        var capturedURL: URL?
        var statusCode: Int = 200

        func sessionData(for request: URLRequest) async throws -> (Data, URLResponse) {
            capturedURL = request.url
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: statusCode,
                httpVersion: nil,
                headerFields: nil
            )!
            return (Data(), response)
        }

        func sessionBytes(for request: URLRequest) async throws -> (URLSession.AsyncBytes, URLResponse) {
            fatalError("Not used in these tests")
        }
    }

    // MARK: - Tests

    func testCheck_usesCorrectEndpointPath() async {
        let mock = MockNetworkSession()
        mock.statusCode = 200

        _ = await LLMConnectionChecker.check(
            baseURL: "http://localhost:1234",
            session: mock
        )

        XCTAssertNotNil(mock.capturedURL)
        XCTAssertEqual(mock.capturedURL?.path, "/api/v1/models",
                       "Should use /api/v1/models endpoint path")
    }

    func testCheck_ollamaProvider_probesApiTags() async {
        let mock = MockNetworkSession()
        mock.statusCode = 200

        _ = await LLMConnectionChecker.check(
            baseURL: "http://localhost:11434",
            provider: .ollama,
            session: mock
        )

        XCTAssertEqual(mock.capturedURL?.path, "/api/tags",
                       "Ollama reachability must probe /api/tags — /api/v1/models 404s there")
    }

    func testCheck_returnsTrueOn200() async {
        let mock = MockNetworkSession()
        mock.statusCode = 200

        let result = await LLMConnectionChecker.check(
            baseURL: "http://localhost:1234",
            session: mock
        )

        XCTAssertTrue(result)
    }

    func testCheck_returnsFalseOn500() async {
        let mock = MockNetworkSession()
        mock.statusCode = 500

        let result = await LLMConnectionChecker.check(
            baseURL: "http://localhost:1234",
            session: mock
        )

        XCTAssertFalse(result)
    }

    // MARK: - A 2xx is judged by its body where the probe path is shared (Splash)

    private final class BodySession: NetworkSession, @unchecked Sendable {
        var statusCode = 200
        var body = ""
        private(set) var capturedURL: URL?

        func sessionData(for request: URLRequest) async throws -> (Data, URLResponse) {
            capturedURL = request.url
            return (Data(body.utf8), HTTPURLResponse(
                url: request.url!, statusCode: statusCode, httpVersion: nil, headerFields: nil)!)
        }

        func sessionBytes(for request: URLRequest) async throws -> (URLSession.AsyncBytes, URLResponse) {
            fatalError("Not used in these tests")
        }
    }

    private static let splashListing =
        #"{"object":"list","data":[{"id":"org/model:Q4","object":"model","owned_by":"splash","context_length":131072}]}"#
    /// LM Studio's answer on the same path (`owned_by` is its own), and Ollama's.
    private static let foreignListings = [
        #"{"object":"list","data":[{"id":"qwen3.5-9b","object":"model","owned_by":"organization_owner"}]}"#,
        #"{"object":"list","data":[{"id":"gpt-oss:20b","object":"model","owned_by":"library"}]}"#,
        #"{"error":"Unexpected endpoint or method. (GET /v1/models)"}"#,
        "",
    ]

    func testSplash_probesV1Models_andAcceptsSplashsOwnListing() async {
        let session = BodySession()
        session.body = Self.splashListing
        let result = await LLMConnectionChecker.checkWithMessage(
            baseURL: "http://127.0.0.1:8000", provider: .splash, session: session,
            resolver: StubLLMTokenResolver([:]))
        XCTAssertEqual(session.capturedURL?.path, "/v1/models")
        XCTAssertTrue(result.isReachable, result.message)
        XCTAssertEqual(result.message, "Successfully connected to Splash server.")
        // What Test Connection hands the status monitor (`LLMStatusMonitor.noteServed`).
        // RED: drop `served` from the `.http` arm → the row keeps the previous reading.
        XCTAssertEqual(result.served, ServedModel(names: ["org/model:Q4"], contextLength: 131_072))
    }

    /// LM Studio and Ollama answer `/v1/models` too, so on Splash a 2xx alone says only that
    /// SOME server is there. RED: judge the status alone → a Splash slot pointed at LM Studio's
    /// port reports "Successfully connected to Splash server" and every request then goes to LM
    /// Studio under Splash's name.
    func testSplash_anotherServersAnswerOnTheSamePath_isNotReachableAsSplash() async {
        for body in Self.foreignListings {
            let session = BodySession()
            session.body = body
            let result = await LLMConnectionChecker.checkWithMessage(
                baseURL: "http://127.0.0.1:1234", provider: .splash, session: session,
                resolver: StubLLMTokenResolver([:]))
            XCTAssertFalse(result.isReachable, body)
            XCTAssertEqual(
                result.message,
                "A server answered at http://127.0.0.1:1234, but not as Splash. Check the address and the provider.",
                body)
            XCTAssertNil(result.statusCode, "not an HTTP failure — the server answered, as someone else")
            let reachable = await LLMConnectionChecker.check(
                baseURL: "http://127.0.0.1:1234", provider: .splash, session: session,
                resolver: StubLLMTokenResolver([:]))
            XCTAssertFalse(reachable, body)
        }
    }

    /// The body is judged only on a 2xx: a 401 from Splash is still the auth prompt.
    func testSplash_401_isStillTheAuthMessage() async {
        let session = BodySession()
        session.statusCode = 401
        session.body = #"{"error":{"message":"invalid or missing API key","type":"invalid_request_error","code":"authentication_error"}}"#
        let result = await LLMConnectionChecker.checkWithMessage(
            baseURL: "http://127.0.0.1:8000", provider: .splash, session: session,
            resolver: StubLLMTokenResolver([:]))
        XCTAssertFalse(result.isReachable)
        XCTAssertEqual(result.statusCode, 401)
        XCTAssertTrue(result.message.contains("Authentication required"), result.message)
    }

    /// Measured on Splash 1.7.4: a Host the server was not started to accept answers 403
    /// `forbidden`, and its sentence names the flag that fixes it. That is not a missing token —
    /// Splash's client keeps 403 out of the auth shape for exactly this reason — and Test
    /// Connection must say what the server said, as Fetch Models (which reads the same mapper)
    /// already does. RED: read a non-2xx by its status alone → "Authentication required — add
    /// your API token" for a server that has authentication off.
    func testSplash_403_saysWhatTheServerSaid_notThatATokenIsMissing() async {
        let session = BodySession()
        session.statusCode = 403
        session.body = #"{"error":{"message":"Host mac.local is not allowed; restart the server with --allowed-host mac.local to accept it","type":"invalid_request_error","code":"forbidden"}}"#
        let result = await LLMConnectionChecker.checkWithMessage(
            baseURL: "http://mac.local:8000", provider: .splash, session: session,
            resolver: StubLLMTokenResolver([:]))
        XCTAssertFalse(result.isReachable)
        XCTAssertEqual(result.statusCode, 403)
        XCTAssertFalse(result.message.contains("Authentication required"), result.message)
        XCTAssertFalse(result.message.contains("token"), result.message)
        XCTAssertTrue(result.message.contains("restart the server with --allowed-host mac.local"), result.message)
        XCTAssertTrue(result.message.contains("403"), result.message)
    }

    /// A Splash non-2xx that is not an envelope (a proxy's page) still says its status.
    func testSplash_non2xx_withoutAnEnvelope_namesTheStatus() async {
        let session = BodySession()
        session.statusCode = 502
        session.body = ""
        let result = await LLMConnectionChecker.checkWithMessage(
            baseURL: "http://127.0.0.1:8000", provider: .splash, session: session,
            resolver: StubLLMTokenResolver([:]))
        XCTAssertFalse(result.isReachable)
        XCTAssertEqual(result.statusCode, 502)
        XCTAssertTrue(result.message.contains("502"), result.message)
        XCTAssertFalse(result.message.contains("Authentication required"), result.message)
    }

    /// LM Studio's and Ollama's 403 is still the token prompt: only the provider that says
    /// otherwise reads it otherwise.
    func testLMStudioAndOllama_403_isStillTheAuthMessage() async {
        for provider in [LLMProvider.lmStudio, .ollama] {
            let session = BodySession()
            session.statusCode = 403
            session.body = #"{"error":"forbidden"}"#
            let result = await LLMConnectionChecker.checkWithMessage(
                baseURL: provider.defaultBaseURL, provider: provider, session: session,
                resolver: StubLLMTokenResolver([:]))
            XCTAssertTrue(result.message.contains("Authentication required"), "\(provider): \(result.message)")
            XCTAssertEqual(result.statusCode, 403)
        }
    }

    /// LM Studio's and Ollama's 2xx stays reachable WHATEVER the body — held deliberately, not
    /// overlooked. Judging a body needs a real one to judge against, and this repository holds no
    /// recorded LM Studio `/api/v1/models` or Ollama `/api/tags` body (every fixture is
    /// hand-written), while neither server was running when the body judgement was written
    /// (2026-11-30). A false "not this server" would make the app unusable for every existing
    /// user, so the judgement waits for a recording (DEBTS.md D-B40). The bodies below are what
    /// that leaves accepted — an empty body, Splash's own listing, Splash's own page — and the
    /// test after this one pins why the Splash two never arrive there from a real Splash.
    func testLMStudioAndOllama_aTwoHundredIsReachable_whateverTheBody() async {
        for provider in [LLMProvider.lmStudio, .ollama] {
            for body in ["", Self.recordedSplashModels, PreflightDecisionTests.recordedSplashPageHead] {
                let session = BodySession()
                session.body = body
                let reachable = await LLMConnectionChecker.check(
                    baseURL: provider.defaultBaseURL, provider: provider, session: session,
                    resolver: StubLLMTokenResolver([:]))
                XCTAssertTrue(reachable, "\(provider): \(body.prefix(40))")
            }
        }
    }

    // MARK: - Real cross bodies (Splash 1.7.4, recorded 2026-11-30)

    /// What a REAL Splash answers on LM Studio's and Ollama's probe paths: 404 `not_found`, on
    /// both. So an LM Studio or Ollama slot pointed at a Splash server is not reachable — the
    /// cross case the "any 2xx" rule above cannot misjudge, because no 2xx ever arrives.
    /// RED: probe LM Studio and Ollama on `v1/models` → the recorded Splash listing answers 200.
    func testSplashOnLMStudiosOrOllamasPath_isA404_soNeitherSlotReadsItAsReachable() async {
        for provider in [LLMProvider.lmStudio, .ollama] {
            let session = SplashRoutes()
            let outcome = await LLMConnectionChecker.probeOutcome(
                baseURL: "http://127.0.0.1:8000", provider: provider, session: session,
                resolver: StubLLMTokenResolver([:]))
            XCTAssertEqual(outcome.statusCode, 404, "\(provider)")
            guard case .refused(status: 404, .badHTTPStatus(404, _)) = outcome else {
                return XCTFail("\(provider): \(outcome)")
            }
        }
    }

    /// Splash's own page on Splash's slot is not Splash's listing: another answer, not a server.
    func testSplashsOwnPage_onTheSplashSlot_isNotReachableAsSplash() async {
        let session = BodySession()
        session.body = PreflightDecisionTests.recordedSplashPageHead
        let outcome = await LLMConnectionChecker.probeOutcome(
            baseURL: "http://127.0.0.1:8000", provider: .splash, session: session,
            resolver: StubLLMTokenResolver([:]))
        XCTAssertEqual(outcome, .foreignServer)
    }

    // MARK: - The served model, read off the same probe

    /// The probe that judged reachability also states what Splash serves — the status monitor's
    /// only source for it. RED: drop `served:` from `.http` → the monitor has nothing to publish.
    func testSplashProbe_statesTheServedModel() async {
        let session = BodySession()
        session.body = Self.recordedSplashModels
        let outcome = await LLMConnectionChecker.probeOutcome(
            baseURL: "http://127.0.0.1:8000", provider: .splash, session: session,
            resolver: StubLLMTokenResolver([:]))
        XCTAssertEqual(outcome, .http(200, served: ServedModel(
            names: ["unsloth/Qwen3.6-35B-A3B-GGUF:UD-Q4_K_M"], contextLength: 131_072, vision: true)))
    }

    /// A provider whose request names the model states none, whatever its 2xx carried.
    func testLMStudioAndOllamaProbes_stateNoServedModel() async {
        for provider in [LLMProvider.lmStudio, .ollama] {
            let session = BodySession()
            session.body = Self.recordedSplashModels
            let outcome = await LLMConnectionChecker.probeOutcome(
                baseURL: provider.defaultBaseURL, provider: provider, session: session,
                resolver: StubLLMTokenResolver([:]))
            XCTAssertEqual(outcome, .http(200, served: nil), "\(provider)")
        }
    }

    /// Splash 1.7.4's `GET /v1/models`, verbatim from the live server.
    private static let recordedSplashModels = #"{"object":"list","data":[{"id":"unsloth/Qwen3.6-35B-A3B-GGUF:UD-Q4_K_M","object":"model","created":0,"owned_by":"splash","max_model_len":131072,"context_length":131072,"vision":true,"input_modalities":["text","image","pdf"],"limits":{"request_bytes":134217728,"images":64,"image_bytes":33554432,"image_aspect":200,"pdf_bytes":67108864,"pdf_pages":64},"reasoning":{"thinks":true,"efforts":[],"default":null}}],"models":[{"name":"unsloth/Qwen3.6-35B-A3B-GGUF:UD-Q4_K_M","description":"Splash resident model","release_date":""}]}"#

    /// A Splash server's routes as recorded: its listing on `/v1/models`, and its 404 envelope —
    /// `{"error":{"message":"not found",…}}`, verbatim — on every other path.
    private final class SplashRoutes: NetworkSession, @unchecked Sendable {
        func sessionData(for request: URLRequest) async throws -> (Data, URLResponse) {
            let found = request.url?.path == "/v1/models"
            let body = found
                ? LLMConnectionCheckerTests.recordedSplashModels
                : #"{"error":{"message":"not found","type":"invalid_request_error","code":"not_found"}}"#
            return (Data(body.utf8), HTTPURLResponse(
                url: request.url!, statusCode: found ? 200 : 404, httpVersion: nil, headerFields: nil)!)
        }

        func sessionBytes(for request: URLRequest) async throws -> (URLSession.AsyncBytes, URLResponse) {
            fatalError("Not used in these tests")
        }
    }
}
