import Foundation
import XCTest

@testable import NanoTeams

/// RED: accept non-HTTP responses, drop non-JSON-RPC HTTP 200 error reporting, or swallow agent-store load failures in `HostedMCPStdioRelay` / `HostedMCPAgentStore` → the relay/store error assertion fails.
final class HostedMCPTailCoverageTests: XCTestCase {

    private var temporaryDirectory: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        temporaryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("HostedMCPTailCoverageTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        NonHTTPResponseProtocol.reset()
        if let temporaryDirectory {
            try? FileManager.default.removeItem(at: temporaryDirectory)
        }
        temporaryDirectory = nil
        try super.tearDownWithError()
    }

    // MARK: - Test Doubles

    private final class OutputCollector: @unchecked Sendable {
        private let lock = NSLock()
        private var stdoutData = Data()
        private var stderrText = ""

        func appendStdout(_ data: Data) {
            lock.withLock { stdoutData.append(data) }
        }

        func appendStderr(_ text: String) {
            lock.withLock { stderrText.append(text) }
        }

        func stdoutLines() -> [String] {
            let text = lock.withLock { String(decoding: stdoutData, as: UTF8.self) }
            return text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        }
    }

    private final class PlainBodyHTTPClient: HostedMCPStdioHTTPClient, @unchecked Sendable {
        let identifyHandler: @Sendable (UInt16, String, String) -> (Int, Data)
        let responseToReturn: HostedMCPStdioHTTPResponse

        init(
            identifyHandler: @escaping @Sendable (UInt16, String, String) -> (Int, Data),
            responseToReturn: HostedMCPStdioHTTPResponse
        ) {
            self.identifyHandler = identifyHandler
            self.responseToReturn = responseToReturn
        }

        func getIdentify(port: UInt16, shortID: String, nonceHex: String) async throws -> (statusCode: Int, body: Data) {
            identifyHandler(port, shortID, nonceHex)
        }

        func postMCP(
            port: UInt16,
            headers: [(String, String)],
            body: Data,
            onSSEFrame: @escaping @Sendable (Data) async -> Void
        ) async throws -> HostedMCPStdioHTTPResponse {
            responseToReturn
        }
    }

    private final class InertAppOpener: HostedMCPAppOpening, @unchecked Sendable {
        func openApplication(activates: Bool) async throws {}
    }

    private final class NonHTTPResponseProtocol: URLProtocol, @unchecked Sendable {
        nonisolated(unsafe) static var responseBody = Data()

        static func reset() {
            responseBody = Data()
        }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            guard let requestURL = request.url else { return }
            let response = URLResponse(
                url: requestURL,
                mimeType: nil,
                expectedContentLength: Self.responseBody.count,
                textEncodingName: nil
            )
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Self.responseBody)
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    private func makeNonHTTPClient(responseBody: Data) -> URLSessionHostedMCPStdioHTTPClient {
        NonHTTPResponseProtocol.responseBody = responseBody
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [NonHTTPResponseProtocol.self]
        return URLSessionHostedMCPStdioHTTPClient(session: URLSession(configuration: configuration))
    }

    private static func makeValidIdentifyBody(secret: String, nonceHex: String) throws -> Data {
        let proof = HostedMCPStdioRelay.expectedIdentifyProof(secret: secret, nonceHex: nonceHex)
        let payload = HostedMCPIdentifyPayload(
            app: HostedMCPConstants.serverTitle,
            version: "2.2.0",
            pid: 4242,
            proof: proof
        )
        return try JSONEncoder().encode(payload)
    }

    private func makeInputStream(lines: [String]) -> AsyncStream<Data> {
        AsyncStream { continuation in
            for line in lines {
                continuation.yield(Data((line + "\n").utf8))
            }
            continuation.finish()
        }
    }

    // MARK: - NSWorkspaceHostedMCPAppOpener

    func testResolveDefaultAppBundleURL_withNilExecutableURLAndNonAppBundle_returnsNil() {
        let plainDirectory = temporaryDirectory.appendingPathComponent("plain-folder", isDirectory: true)
        let resolved = NSWorkspaceHostedMCPAppOpener.resolveDefaultAppBundleURL(
            bundleURL: plainDirectory,
            executableURL: nil
        )
        XCTAssertNil(resolved)
    }

    // MARK: - URLSessionHostedMCPStdioHTTPClient

    func testGetIdentifyAndPostMCP_withNonHTTPURLResponse_defaultsToStatus500AndEmptyHeaders() async throws {
        let expectedBody = Data("not-an-http-response".utf8)
        let client = makeNonHTTPClient(responseBody: expectedBody)

        let identifyResult = try await client.getIdentify(port: 19999, shortID: "01234567", nonceHex: "abcdef")
        XCTAssertEqual(identifyResult.statusCode, 500)
        XCTAssertEqual(identifyResult.body, expectedBody)

        let postResponse = try await client.postMCP(
            port: 19999,
            headers: [],
            body: Data("{}".utf8),
            onSSEFrame: { _ in }
        )
        XCTAssertEqual(postResponse.statusCode, 500)
        XCTAssertTrue(postResponse.headers.isEmpty)
        XCTAssertEqual(postResponse.body, expectedBody)
        XCTAssertFalse(postResponse.wasStreamedSSE)
    }

    // MARK: - HostedMCPStdioRelay

    func testRelay_http200WithNonJSONRPCBody_emitsSynthesizedError() async throws {
        let shortID = "a1b2c3d4"
        let secret = "tail-coverage-secret"
        let rawToken = "\(HostedMCPConstants.tokenPrefix)\(shortID)_\(secret)"
        let httpClient = PlainBodyHTTPClient(
            identifyHandler: { _, _, nonceHex in
                let body = (try? Self.makeValidIdentifyBody(secret: secret, nonceHex: nonceHex)) ?? Data()
                return (200, body)
            },
            responseToReturn: HostedMCPStdioHTTPResponse(
                statusCode: 200,
                headers: ["content-type": "text/plain"],
                body: Data("plain text response".utf8),
                wasStreamedSSE: false
            )
        )
        let collector = OutputCollector()
        let relay = HostedMCPStdioRelay(
            configuration: .init(port: 19999, rawToken: rawToken, launchTimeout: .seconds(1), pollInterval: .milliseconds(10)),
            httpClient: httpClient,
            appOpener: InertAppOpener(),
            sleep: { _ in },
            writeStdout: { collector.appendStdout($0) },
            writeStderr: { collector.appendStderr($0) }
        )

        let requestLine = #"{"jsonrpc":"2.0","id":7,"method":"tools/list","params":{}}"#
        await relay.run(stdinChunks: makeInputStream(lines: [requestLine]))

        let lines = collector.stdoutLines()
        XCTAssertEqual(lines.count, 1)
        let jsonObject = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(lines[0].utf8)) as? [String: Any]
        )
        let errorObject = try XCTUnwrap(jsonObject["error"] as? [String: Any])
        XCTAssertEqual(errorObject["code"] as? Int, -32000)
        XCTAssertEqual(errorObject["message"] as? String, "NanoTeams Hosted MCP server returned HTTP 200.")
    }

    // MARK: - HostedMCPAgentStore corrupt persistence fallback

    func testAgentStore_withCorruptAgentsJSON_loadsEmptyAgentList() throws {
        let storeDirectory = temporaryDirectory.appendingPathComponent("corrupt-agents", isDirectory: true)
        try FileManager.default.createDirectory(at: storeDirectory, withIntermediateDirectories: true)
        try Data("{not valid json".utf8).write(to: storeDirectory.appendingPathComponent("agents.json"))

        let store = HostedMCPAgentStore(
            directoryURL: storeDirectory,
            secretStorage: InMemorySecureTokenStorage()
        )
        XCTAssertTrue(store.listAgents().isEmpty)
    }
}
