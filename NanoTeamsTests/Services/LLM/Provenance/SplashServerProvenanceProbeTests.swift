import XCTest

@testable import NanoTeams

/// `SplashServerProvenanceProbe` — what `GET /status` is recorded as, and what is deliberately
/// not: Splash reports no version, so none is claimed.
final class SplashServerProvenanceProbeTests: XCTestCase {

    private final class StatusSession: NetworkSession, @unchecked Sendable {
        var status = 200
        var body = ""
        var transportError: Error?
        private(set) var requests: [URLRequest] = []

        func sessionData(for request: URLRequest) async throws -> (Data, URLResponse) {
            requests.append(request)
            if let transportError { throw transportError }
            return (Data(body.utf8), HTTPURLResponse(
                url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }

        func sessionBytes(for request: URLRequest) async throws -> (URLSession.AsyncBytes, URLResponse) {
            throw URLError(.badServerResponse)
        }
    }

    private var session: StatusSession!

    override func setUp() {
        super.setUp()
        session = StatusSession()
    }

    override func tearDown() {
        session = nil
        super.tearDown()
    }

    private var probe: SplashServerProvenanceProbe {
        SplashServerProvenanceProbe(
            session: session, tokenResolver: StubLLMTokenResolver(["http://127.0.0.1:8000": "sk"]))
    }

    private var config: LLMConfig {
        LLMConfig(provider: .splash, baseURLString: "http://127.0.0.1:8000", modelName: "m")
    }

    func testProvenance_recordsTheCacheBuildAndTheInstance_underTheirOwnNames() async {
        session.body = #"{"schema_version":8,"instance":{"id":"e50d138dda304882c9f21a32","pid":32788},"identity":{"cache":{"build_id":"src-d10123a38bc294e8"}}}"#
        let provenance = await probe.serverProvenance(config: config)
        XCTAssertEqual(provenance.details, [
            "Splash cache build": "src-d10123a38bc294e8",
            "Server instance": "e50d138dda304882c9f21a32",
        ])
        XCTAssertNil(provenance.version, "Splash states no version; none is inferred")
        XCTAssertNil(provenance.build, "a cache key is not `the server's build`")
        XCTAssertTrue(provenance.installedEngines.isEmpty)
        XCTAssertFalse(provenance.isEmpty)

        let request = session.requests.first
        XCTAssertEqual(request?.url?.absoluteString, "http://127.0.0.1:8000/status")
        XCTAssertEqual(request?.value(forHTTPHeaderField: "Authorization"), "Bearer sk", "/status wants the key where one is set")
    }

    func testProvenance_keepsWhatWasStated_andOmitsWhatWasNot() async {
        session.body = #"{"instance":{"id":"  "},"identity":{"cache":{"build_id":"src-1"}}}"#
        let partial = await probe.serverProvenance(config: config)
        XCTAssertEqual(partial.details, ["Splash cache build": "src-1"])

        session.body = #"{"schema_version":9}"#
        let silent = await probe.serverProvenance(config: config)
        XCTAssertTrue(silent.isEmpty)
    }

    func testProvenance_isEmpty_whenTheServerCannotBeRead() async {
        session.status = 401
        session.body = "{}"
        let refused = await probe.serverProvenance(config: config)
        session.status = 200
        session.body = "not json"
        let garbage = await probe.serverProvenance(config: config)
        session.transportError = URLError(.cannotConnectToHost)
        let unreachable = await probe.serverProvenance(config: config)
        let badURL = await probe.serverProvenance(
            config: LLMConfig(provider: .splash, baseURLString: "", modelName: "m"))
        for provenance in [refused, garbage, unreachable, badURL] {
            XCTAssertTrue(provenance.isEmpty)
        }
    }

    func testNoServingEngineProbe_andNoRequestForOne() async {
        let engine = await probe.probeServingEngine(config: config)
        XCTAssertNil(engine)
        XCTAssertTrue(session.requests.isEmpty)
    }

    /// The rows reach the benchmark's provenance table under the probe's own labels.
    func testDetails_becomeProvenanceRows() {
        let rows = BenchmarkProvenance.provenanceFields(
            ServerProvenance(details: [
                SplashServerProvenanceProbe.cacheBuildLabel: "src-1",
                SplashServerProvenanceProbe.instanceLabel: "abc",
                "Empty": "",
            ]),
            servingEngine: nil)
        XCTAssertEqual(rows, ["Splash cache build": "src-1", "Server instance": "abc"])
        XCTAssertNil(rows["Server build"])
    }
}
