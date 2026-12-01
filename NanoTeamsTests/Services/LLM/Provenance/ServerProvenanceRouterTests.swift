import XCTest

@testable import NanoTeams

/// Dispatch only. The interesting failure is not "the wrong answer" but "the other provider was
/// asked at all" — a version probe sent to the wrong server is a request the user never wanted.
final class ServerProvenanceRouterTests: XCTestCase {

    private func config(_ provider: LLMProvider) -> LLMConfig {
        LLMConfig(
            provider: provider,
            baseURLString: provider.defaultBaseURL,
            modelName: "m")
    }

    func testServerProvenance_dispatchesOnProvider() async {
        let lmStudio = MarkerProbe(marker: "lmstudio")
        let ollama = MarkerProbe(marker: "ollama")
        let splash = MarkerProbe(marker: "splash")
        let router = ServerProvenanceRouter(lmStudioProbe: lmStudio, ollamaProbe: ollama, splashProbe: splash)

        let lm = await router.serverProvenance(config: config(.lmStudio))
        let oll = await router.serverProvenance(config: config(.ollama))

        let spl = await router.serverProvenance(config: config(.splash))

        XCTAssertEqual(lm.version, "lmstudio")
        XCTAssertEqual(oll.version, "ollama")
        XCTAssertEqual(spl.version, "splash")
    }

    func testServerProvenance_neverAsksTheOtherProvider() async {
        let lmStudio = MarkerProbe(marker: "lmstudio")
        let ollama = MarkerProbe(marker: "ollama")
        let splash = MarkerProbe(marker: "splash")
        let router = ServerProvenanceRouter(lmStudioProbe: lmStudio, ollamaProbe: ollama, splashProbe: splash)

        _ = await router.serverProvenance(config: config(.ollama))

        XCTAssertEqual(ollama.provenanceCalls, 1)
        XCTAssertEqual(lmStudio.provenanceCalls, 0)
        XCTAssertEqual(splash.provenanceCalls, 0)

        _ = await router.serverProvenance(config: config(.splash))
        XCTAssertEqual(splash.provenanceCalls, 1)
        XCTAssertEqual(ollama.provenanceCalls, 1)
        XCTAssertEqual(lmStudio.provenanceCalls, 0)
    }

    func testProbeServingEngine_dispatchesOnProvider() async {
        let lmStudio = MarkerProbe(marker: "lmstudio")
        let ollama = MarkerProbe(marker: "ollama")
        let splash = MarkerProbe(marker: "splash")
        let router = ServerProvenanceRouter(lmStudioProbe: lmStudio, ollamaProbe: ollama, splashProbe: splash)

        let engine = await router.probeServingEngine(config: config(.lmStudio))

        XCTAssertEqual(engine?.name, "lmstudio")
        XCTAssertEqual(lmStudio.engineCalls, 1)
        XCTAssertEqual(ollama.engineCalls, 0)
        XCTAssertEqual(splash.engineCalls, 0)

        let splashEngine = await router.probeServingEngine(config: config(.splash))
        XCTAssertEqual(splashEngine?.name, "splash")
        XCTAssertEqual(splash.engineCalls, 1)
    }
}

private final class MarkerProbe: ServerProvenanceProbe, @unchecked Sendable {
    private let lock = NSLock()
    private let marker: String
    private var provenanceCount = 0
    private var engineCount = 0

    init(marker: String) { self.marker = marker }

    var provenanceCalls: Int { lock.withLock { provenanceCount } }
    var engineCalls: Int { lock.withLock { engineCount } }

    func serverProvenance(config _: LLMConfig) async -> ServerProvenance {
        lock.withLock { provenanceCount += 1 }
        return ServerProvenance(version: marker)
    }

    func probeServingEngine(config _: LLMConfig) async -> ServerProvenance.Engine? {
        lock.withLock { engineCount += 1 }
        return ServerProvenance.Engine(name: marker, version: "1.0")
    }
}
