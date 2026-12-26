import XCTest
@testable import NanoTeams

/// End-to-end decode test for `AppUpdateChecker` — the GitHub payload parsing
/// is the failure-prone part, not the HTTP code which is a thin URLSession
/// wrapper. Exercises happy path + HTTP error + malformed JSON.
@MainActor
final class AppUpdateCheckerTests: XCTestCase {

    // MARK: - MockNetworkSession

    private final class MockNetworkSession: NetworkSession, @unchecked Sendable {
        var responseBody: Data = Data()
        var statusCode: Int = 200
        var capturedRequest: URLRequest?

        func sessionData(for request: URLRequest) async throws -> (Data, URLResponse) {
            capturedRequest = request
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: statusCode,
                httpVersion: nil,
                headerFields: nil
            )!
            return (responseBody, response)
        }

        func sessionBytes(for request: URLRequest) async throws -> (URLSession.AsyncBytes, URLResponse) {
            fatalError("not used")
        }
    }

    private var mock: MockNetworkSession!
    private var sut: AppUpdateChecker!

    override func setUp() async throws {
        try await super.setUp()
        mock = MockNetworkSession()
        sut = AppUpdateChecker(session: mock)
    }

    override func tearDown() async throws {
        sut = nil
        mock = nil
        try await super.tearDown()
    }

    // MARK: - Happy path

    func testFetchLatestRelease_decodesPayload() async throws {
        mock.responseBody = #"""
        {
            "tag_name": "v1.2.3",
            "html_url": "https://github.com/jmstajim/NanoTeams/releases/tag/v1.2.3",
            "body": "Release notes here."
        }
        """#.data(using: .utf8)!

        let release = try await sut.fetchLatestRelease()

        XCTAssertEqual(release.tag, "v1.2.3")
        XCTAssertEqual(release.htmlURL.absoluteString,
                       "https://github.com/jmstajim/NanoTeams/releases/tag/v1.2.3")
        XCTAssertEqual(release.body, "Release notes here.")
    }

    func testFetchLatestRelease_missingBodyDecodesToEmptyString() async throws {
        mock.responseBody = #"""
        {
            "tag_name": "1.0.0",
            "html_url": "https://example.com/r"
        }
        """#.data(using: .utf8)!

        let release = try await sut.fetchLatestRelease()
        XCTAssertEqual(release.body, "")
        XCTAssertNil(release.name)
    }

    func testFetchLatestRelease_decodesAndTrimsName() async throws {
        mock.responseBody = #"""
        {
            "tag_name": "v1.3.0",
            "name": "  Phosphor Terminal  \n",
            "html_url": "https://example.com/r",
            "body": "Notes"
        }
        """#.data(using: .utf8)!

        let release = try await sut.fetchLatestRelease()
        XCTAssertEqual(release.name, "Phosphor Terminal")
        XCTAssertEqual(release.displayTitle, "Phosphor Terminal")
    }

    func testFetchLatestRelease_nullOrWhitespaceNameDecodesToNil() async throws {
        for rawName in ["null", #""   \n\t  ""#, #""""#] {
            mock.responseBody = """
            {
                "tag_name": "v1.3.0",
                "name": \(rawName),
                "html_url": "https://example.com/r"
            }
            """.data(using: .utf8)!

            let release = try await sut.fetchLatestRelease()
            XCTAssertNil(release.name, "expected nil name for \(rawName)")
            XCTAssertNil(release.displayTitle, "expected nil displayTitle for \(rawName)")
        }
    }

    // MARK: - Release.displayTitle

    func testDisplayTitle_returnsNilForMissingBlankOrRedundantNames() {
        let url = URL(string: "https://example.com/r")!
        let cases: [(tag: String, name: String?)] = [
            ("v1.3.0", nil),
            ("v1.3.0", ""),
            ("v1.3.0", "   \n\t  "),
            ("v1.3.0", "v1.3.0"),
            ("v1.3.0", "V1.3.0"),
            ("v1.3.0", "1.3.0"),
            ("1.3.0", "1.3.0"),
            ("v1.3.0", "NanoTeams v1.3.0"),
            ("v1.3.0", "nanoteams 1.3.0"),
            ("V1.3.0", "NANOTEAMS V1.3.0"),
            ("v1.3.0", "v1.3.0 —   "),
            ("v1.3.0", "NanoTeams v1.3.0: "),
        ]
        for pair in cases {
            let release = AppUpdateChecker.Release(tag: pair.tag, name: pair.name, htmlURL: url, body: "")
            XCTAssertNil(release.displayTitle, "expected nil for tag=\(pair.tag) name=\(String(describing: pair.name))")
        }
    }

    func testDisplayTitle_stripsRedundantLeadingTagPrefixes() {
        let url = URL(string: "https://example.com/r")!
        let cases: [(tag: String, name: String, expected: String)] = [
            ("v1.3.0", "Phosphor Terminal", "Phosphor Terminal"),
            ("v1.3.0", "  Phosphor Terminal  ", "Phosphor Terminal"),
            ("v1.3.0", "v1.3.0 — Phosphor Terminal & Faster Search", "Phosphor Terminal & Faster Search"),
            ("v1.3.0", "V1.3.0 – En Dash Title", "En Dash Title"),
            ("v1.3.0", "1.3.0 - Hyphen Title", "Hyphen Title"),
            ("v1.3.0", "NanoTeams v1.3.0: Colon Title", "Colon Title"),
            ("v1.3.0", "nanoteams 1.3.0 · Dot Title", "Dot Title"),
            ("1.3.0", "NanoTeams 1.3.0 — Bare Tag Title", "Bare Tag Title"),
            ("v1.3.0", "v1.3.00 — Distinct Version", "v1.3.00 — Distinct Version"),
            ("v1.3.0", "v1.3.0-beta.1", "v1.3.0-beta.1"),
        ]
        for entry in cases {
            let release = AppUpdateChecker.Release(tag: entry.tag, name: entry.name, htmlURL: url, body: "")
            XCTAssertEqual(release.displayTitle, entry.expected, "tag=\(entry.tag) name=\(entry.name)")
        }
    }

    // MARK: - Release Codable backwards compatibility

    func testRelease_decodesLegacyV1CachedJSONWithoutName() throws {
        let legacyJSON = #"""
        {
            "tag": "v1.1.0",
            "htmlURL": "https://github.com/jmstajim/NanoTeams/releases/tag/v1.1.0",
            "body": "Legacy cached notes"
        }
        """#.data(using: .utf8)!

        let decoded = try JSONCoderFactory.makeDateDecoder()
            .decode(AppUpdateChecker.Release.self, from: legacyJSON)
        XCTAssertEqual(decoded.tag, "v1.1.0")
        XCTAssertNil(decoded.name)
        XCTAssertEqual(decoded.body, "Legacy cached notes")
    }

    func testRelease_roundTripsPopulatedName() throws {
        let url = URL(string: "https://github.com/jmstajim/NanoTeams/releases/tag/v1.3.0")!
        let original = AppUpdateChecker.Release(
            tag: "v1.3.0",
            name: "v1.3.0 — Phosphor Terminal",
            htmlURL: url,
            body: "- Faster search"
        )

        let data = try JSONCoderFactory.makePersistenceEncoder().encode(original)
        let decoded = try JSONCoderFactory.makeDateDecoder()
            .decode(AppUpdateChecker.Release.self, from: data)
        XCTAssertEqual(decoded, original)
        XCTAssertEqual(decoded.name, "v1.3.0 — Phosphor Terminal")
        XCTAssertEqual(decoded.displayTitle, "Phosphor Terminal")
    }

    func testFetchLatestRelease_sendsUserAgentAndAccept() async throws {
        // GitHub rejects requests without User-Agent. Accept header opts into
        // the stable v3 JSON format.
        mock.responseBody = #"""
        {"tag_name":"v1","html_url":"https://example.com/r"}
        """#.data(using: .utf8)!

        _ = try await sut.fetchLatestRelease()

        let request = try XCTUnwrap(mock.capturedRequest)
        XCTAssertTrue(request.value(forHTTPHeaderField: "User-Agent")?.hasPrefix("NanoTeams/") ?? false)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/vnd.github+json")
    }

    // MARK: - Error paths

    func testFetchLatestRelease_httpErrorThrows() async {
        mock.statusCode = 404
        mock.responseBody = Data()

        do {
            _ = try await sut.fetchLatestRelease()
            XCTFail("expected CheckerError.badStatus")
        } catch let AppUpdateChecker.CheckerError.badStatus(code) {
            XCTAssertEqual(code, 404)
        } catch {
            XCTFail("wrong error type: \(error)")
        }
    }

    func testFetchLatestRelease_rateLimitedThrows() async {
        mock.statusCode = 403
        do {
            _ = try await sut.fetchLatestRelease()
            XCTFail("expected CheckerError.badStatus(403)")
        } catch let AppUpdateChecker.CheckerError.badStatus(code) {
            XCTAssertEqual(code, 403)
        } catch {
            XCTFail("wrong error type: \(error)")
        }
    }

    func testFetchLatestRelease_malformedJSONThrows() async {
        mock.responseBody = "not json".data(using: .utf8)!

        do {
            _ = try await sut.fetchLatestRelease()
            XCTFail("expected decode error")
        } catch AppUpdateChecker.CheckerError.decodeFailed(let underlying) {
            // Wrapped so the user-facing description can be specific (and so the
            // raw DecodingError doesn't leak into the UI). Underlying must still
            // be a DecodingError — the wrap is a labeling step, not a swap.
            XCTAssertTrue(underlying is DecodingError, "decodeFailed should wrap a DecodingError, got: \(underlying)")
        } catch {
            XCTFail("wrong error type: \(error)")
        }
    }
}
