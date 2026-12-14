import Observation
import XCTest

@testable import NanoTeams

/// `LLMStatusMonitor.servedReport` — what the polled server says it serves, read off the same
/// probe that judges reachability — and `onServedModelChange`, the hook a change of it reaches.
@MainActor
final class LLMStatusMonitorServedModelTests: XCTestCase {

    private var session: ScriptedProbeSession!
    private var monitor: LLMStatusMonitor!
    private var changes: [LLMStatusMonitor.ServedModelChange]!
    private var endpoint: (baseURL: String, provider: LLMProvider)!

    override func setUp() async throws {
        try await super.setUp()
        session = ScriptedProbeSession()
        monitor = LLMStatusMonitor(session: session)
        changes = []
        endpoint = ("http://127.0.0.1:8000", .splash)
        monitor.onServedModelChange = { [weak self] in self?.changes.append($0) }
        // A long interval: every probe after the first is an explicit `checkNow`.
        monitor.startMonitoring(endpointProvider: { [weak self] in
            self?.endpoint ?? ("", .lmStudio)
        }, interval: 3600)
        await waitUntil("the first poll lands") { self.monitor.lastCheckedAt != nil }
    }

    override func tearDown() async throws {
        monitor?.stopMonitoring()
        monitor = nil
        session = nil
        changes = nil
        endpoint = nil
        try await super.tearDown()
    }

    private static func listing(_ ids: [String], context: Int = 131_072) -> String {
        let entries = ids.map { #"{"id":"\#($0)","object":"model","owned_by":"splash","context_length":\#(context)}"# }
        return #"{"object":"list","data":[\#(entries.joined(separator: ","))]}"#
    }

    private func model(_ names: [String], context: Int = 131_072) -> ServedModel {
        ServedModel(names: names, contextLength: context)!
    }

    // MARK: - What is published

    /// The first poll found nothing listening (the default script refuses): nothing is known.
    func testBeforeAnAnswer_nothingIsPublished_andNoChangeIsReported() {
        XCTAssertNil(monitor.servedReport)
        XCTAssertTrue(changes.isEmpty)
    }

    /// RED: publish reachability only → `servedReport` stays nil for a Splash that answered.
    func testSplashAnswer_publishesTheServedModel_forThatServer() async {
        session.answer(status: 200, body: Self.listing(["org/a:Q4"]))
        await monitor.checkNow()

        XCTAssertEqual(monitor.servedReport?.model, model(["org/a:Q4"]))
        XCTAssertEqual(monitor.servedModel(baseURL: "http://127.0.0.1:8000/", provider: .splash), model(["org/a:Q4"]))
        XCTAssertNil(monitor.servedModel(baseURL: "http://127.0.0.1:8001", provider: .splash),
                     "another server is not the one polled — nothing is known about it")
        XCTAssertNil(monitor.servedModel(baseURL: "http://127.0.0.1:8000", provider: .lmStudio))
    }

    /// LM Studio's request names the model: its listing is a catalogue, and nothing is served.
    func testLMStudioAnswer_publishesNothing() async {
        endpoint = ("http://127.0.0.1:1234", .lmStudio)
        session.answer(status: 200, body: Self.listing(["org/a:Q4"]))
        await monitor.checkNow()
        XCTAssertTrue(monitor.isReachable)
        XCTAssertNil(monitor.servedReport)
        XCTAssertTrue(changes.isEmpty)
    }

    /// A server that stops answering says nothing about what it serves: the report clears, so no
    /// row is drawn from a stale reading.
    func testAServerThatStopsAnswering_clearsTheReport() async {
        session.answer(status: 200, body: Self.listing(["org/a:Q4"]))
        await monitor.checkNow()
        session.refuse()
        await monitor.checkNow()
        XCTAssertNil(monitor.servedReport)
        XCTAssertFalse(monitor.isReachable)
    }

    /// Published only on change: a poll that reads the same model again is not a mutation, so a
    /// leaf observing it is not re-evaluated. Two things hold this today — the monitor's own
    /// `!=` guard, and the `@Observable` macro of this toolchain, which skips the notification
    /// for an `Equatable` value assigned equal to itself (measured 2026-11-30: removing the guard
    /// leaves this test green). The test pins the behaviour a leaf depends on, whichever holds it.
    func testAnIdenticalReading_isNotRepublished() async {
        session.answer(status: 200, body: Self.listing(["org/a:Q4"]))
        await monitor.checkNow()

        let fired = ObservationFlag()
        withObservationTracking { _ = monitor.servedReport } onChange: { fired.set() }
        await monitor.checkNow()

        XCTAssertFalse(fired.value, "an unchanged served model was published again")
    }

    func testStopMonitoring_clearsTheReport() async {
        session.answer(status: 200, body: Self.listing(["org/a:Q4"]))
        await monitor.checkNow()
        monitor.stopMonitoring()
        XCTAssertNil(monitor.servedReport)
    }

    // MARK: - What a change reports

    /// The first reading is reported with no previous; the same reading again is not reported.
    func testFirstReading_isReportedOnce() async {
        session.answer(status: 200, body: Self.listing(["org/a:Q4"]))
        await monitor.checkNow()
        await monitor.checkNow()

        XCTAssertEqual(changes.count, 1)
        XCTAssertNil(changes.first?.previous)
        XCTAssertEqual(changes.first?.current, model(["org/a:Q4"]))
        XCTAssertEqual(changes.first?.endpoint.provider, .splash)
    }

    /// The real case: a restart with another model — the server answers, goes silent, answers
    /// with another model. The silent poll in between must not erase what the change is compared
    /// against. RED: compare against the PUBLISHED value → the second reading has `previous: nil`
    /// and the old model's caches are never invalidated.
    func testRestartWithAnotherModel_isAChange_fromTheModelBeforeTheSilence() async {
        session.answer(status: 200, body: Self.listing(["org/a:Q4"]))
        await monitor.checkNow()
        session.refuse()
        await monitor.checkNow()
        session.answer(status: 200, body: Self.listing(["org/b:Q4"], context: 32_768))
        await monitor.checkNow()

        XCTAssertEqual(changes.count, 2)
        XCTAssertEqual(changes.last?.previous, model(["org/a:Q4"]))
        XCTAssertEqual(changes.last?.current, model(["org/b:Q4"], context: 32_768))
    }

    /// The same model restarted with another window is a change too: the budget surfaces must
    /// not keep the old window.
    func testSameNameAnotherWindow_isAChange() async {
        session.answer(status: 200, body: Self.listing(["org/a:Q4"], context: 131_072))
        await monitor.checkNow()
        session.answer(status: 200, body: Self.listing(["org/a:Q4"], context: 8192))
        await monitor.checkNow()
        XCTAssertEqual(changes.last?.previous?.contextLength, 131_072)
        XCTAssertEqual(changes.last?.current.contextLength, 8192)
    }

    // MARK: - A foreign probe's reading (Test Connection)

    /// The person restarted Splash with another model and pressed Test Connection: what that probe
    /// read is published at once, and reaches the change hook — the row stops offering the model
    /// the server served before.
    ///
    /// RED: hand the monitor only reachability → the report keeps `org/a:Q4` until the next poll,
    /// and "Use org/a:Q4" writes a stale name.
    func testNoteServed_forThePolledEndpoint_publishesAtOnce_andReportsTheChange() async {
        session.answer(status: 200, body: Self.listing(["org/a:Q4"]))
        await monitor.checkNow()

        monitor.noteServed(model(["org/b:Q4"]), baseURL: "http://127.0.0.1:8000/", provider: .splash)

        XCTAssertEqual(monitor.servedReport?.model, model(["org/b:Q4"]))
        XCTAssertEqual(changes.last?.previous, model(["org/a:Q4"]))
        XCTAssertEqual(changes.last?.current, model(["org/b:Q4"]))
    }

    /// A reading about any other endpoint is not the monitor's to state.
    func testNoteServed_forAnotherEndpoint_isIgnored() async {
        session.answer(status: 200, body: Self.listing(["org/a:Q4"]))
        await monitor.checkNow()
        let before = changes.count

        monitor.noteServed(model(["org/b:Q4"]), baseURL: "http://127.0.0.1:8001", provider: .splash)
        monitor.noteServed(model(["org/b:Q4"]), baseURL: "http://127.0.0.1:8000", provider: .lmStudio)

        XCTAssertEqual(monitor.servedReport?.model, model(["org/a:Q4"]))
        XCTAssertEqual(changes.count, before)
    }

    /// Stopped, the monitor polls nothing, and states nothing.
    func testNoteServed_whileStopped_isIgnored() async {
        monitor.stopMonitoring()
        monitor.noteServed(model(["org/b:Q4"]), baseURL: "http://127.0.0.1:8000", provider: .splash)
        XCTAssertNil(monitor.servedReport)
        XCTAssertTrue(changes.isEmpty)
    }

    /// `onServedModelRead` fires on EVERY non-nil reading — including returning to Splash after
    /// switching away and back when the server still serves the same model (where
    /// `onServedModelChange` stays quiet). Never fires when a probe reads nothing.
    func testOnServedModelRead_firesOnEveryNonNilReading_includingSameModelRoundTrip() async {
        var reads: [LLMStatusMonitor.ServedModelReport] = []
        monitor.onServedModelRead = { reads.append($0) }

        session.answer(status: 200, body: Self.listing(["org/a:Q4"]))
        await monitor.checkNow()
        XCTAssertEqual(reads.count, 1)
        XCTAssertEqual(changes.count, 1)

        // Switch away to LM Studio, probe (nil served model → no read callback), then back to Splash.
        endpoint = ("http://127.0.0.1:1234", .lmStudio)
        session.answer(status: 200, body: "{}")
        await monitor.checkNow()
        XCTAssertEqual(reads.count, 1)

        endpoint = ("http://127.0.0.1:8000", .splash)
        session.answer(status: 200, body: Self.listing(["org/a:Q4"]))
        await monitor.checkNow()
        XCTAssertEqual(reads.count, 2, "must fire again even when the same server serves the same model")
        XCTAssertEqual(changes.count, 1, "onServedModelChange stays suppressed for an unchanged model")
    }
}

/// Answers every probe with the scripted status and body, or refuses the connection.
private final class ScriptedProbeSession: NetworkSession, @unchecked Sendable {
    private let lock = NSLock()
    private var reply: (status: Int, body: String)?

    func answer(status: Int, body: String) { lock.withLock { reply = (status, body) } }
    func refuse() { lock.withLock { reply = nil } }

    func sessionData(for request: URLRequest) async throws -> (Data, URLResponse) {
        guard let reply = lock.withLock({ reply }) else { throw URLError(.cannotConnectToHost) }
        return (Data(reply.body.utf8), HTTPURLResponse(
            url: request.url!, statusCode: reply.status, httpVersion: nil, headerFields: nil)!)
    }

    func sessionBytes(for request: URLRequest) async throws -> (URLSession.AsyncBytes, URLResponse) {
        fatalError("not used")
    }
}

/// A flag an observation's `onChange` can set from wherever it fires.
private final class ObservationFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    var value: Bool { lock.withLock { fired } }
    func set() { lock.withLock { fired = true } }
}
