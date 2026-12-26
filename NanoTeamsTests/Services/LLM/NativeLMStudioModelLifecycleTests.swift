import XCTest

@testable import NanoTeams

/// Wire tests for `NativeLMStudioClient.loadModel` / `unloadModel`. Exercises
/// the `/api/v1/models/load` and `/api/v1/models/unload` endpoints via a
/// recording mock session.
final class NativeLMStudioModelLifecycleTests: XCTestCase {

    // MARK: - Mock

    private final class RecordingSession: NetworkSession, @unchecked Sendable {
        var capturedURL: URL?
        var capturedMethod: String?
        var capturedBody: Data?
        var capturedContentType: String?
        var statusCode: Int = 200
        var responseBody: Data = Data()

        func sessionData(for request: URLRequest) async throws -> (Data, URLResponse) {
            capturedURL = request.url
            capturedMethod = request.httpMethod
            capturedBody = request.httpBody
            capturedContentType = request.value(forHTTPHeaderField: "Content-Type")
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: statusCode,
                httpVersion: nil,
                headerFields: nil
            )!
            return (responseBody, response)
        }

        func sessionBytes(for _: URLRequest) async throws -> (URLSession.AsyncBytes, URLResponse) {
            fatalError("Not used")
        }
    }

    private func decodeJSON(_ data: Data?) -> [String: Any] {
        guard let data,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [:] }
        return object
    }

    // MARK: - load happy path

    func testLoad_postsCorrectURLMethodAndBody() async throws {
        let session = RecordingSession()
        session.responseBody = Data(#"{"instance_id":"openai/gpt-oss-20b","status":"loaded","type":"llm"}"#.utf8)
        let client = NativeLMStudioClient(session: session)

        let id = try await client.loadModel(
            provider: .lmStudio, modelName: "openai/gpt-oss-20b",
            baseURLString: "http://127.0.0.1:1234"
        )

        XCTAssertEqual(id, "openai/gpt-oss-20b")
        XCTAssertEqual(session.capturedURL?.absoluteString, "http://127.0.0.1:1234/api/v1/models/load")
        XCTAssertEqual(session.capturedMethod, "POST")
        XCTAssertEqual(session.capturedContentType, "application/json")

        let body = decodeJSON(session.capturedBody)
        XCTAssertEqual(body["model"] as? String, "openai/gpt-oss-20b")
        XCTAssertEqual(body["echo_load_config"] as? Bool, true,
                       "echo_load_config must be true so future diagnostics can read load_config")
    }

    // MARK: - load idempotency

    func testLoad_4xxWithEmbeddedInstanceID_returnsExistingID() async throws {
        // Some LM Studio builds surface duplicate-load via 4xx + body that still
        // includes the existing instance_id. Treat as success.
        let session = RecordingSession()
        session.statusCode = 409
        session.responseBody = Data(#"{"instance_id":"existing-id","status":"already_loaded"}"#.utf8)
        let client = NativeLMStudioClient(session: session)

        let id = try await client.loadModel(
            provider: .lmStudio, modelName: "model-a",
            baseURLString: "http://127.0.0.1:1234"
        )
        XCTAssertEqual(id, "existing-id")
    }

    /// I1 regression: when LM Studio returns a non-2xx with no parseable
    /// `instance_id`, the client MUST throw `badHTTPStatus` instead of
    /// fabricating `modelName` as a synthetic id. The previous fallback
    /// produced an unloadable id chain — silent VRAM leak. The C1 adoption
    /// path (`listLoadedInstances` ahead of `loadModel`) prevents the
    /// "already loaded" case from reaching this method in production.
    func testLoad_4xxWithAlreadyLoadedMessage_doesNotFabricateID_throws() async {
        let session = RecordingSession()
        session.statusCode = 409
        session.responseBody = Data(#"{"error":"model already loaded"}"#.utf8)
        let client = NativeLMStudioClient(session: session)

        do {
            _ = try await client.loadModel(
                provider: .lmStudio, modelName: "model-a",
                baseURLString: "http://127.0.0.1:1234"
            )
            XCTFail("Expected throw — fabricated ids would orphan instances")
        } catch let error as LLMClientError {
            if case .badHTTPStatus(let code, _) = error {
                XCTAssertEqual(code, 409)
            } else {
                XCTFail("Expected badHTTPStatus, got \(error)")
            }
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testLoad_5xx_throwsBadHTTPStatus() async {
        let session = RecordingSession()
        session.statusCode = 500
        session.responseBody = Data("internal error".utf8)
        let client = NativeLMStudioClient(session: session)

        do {
            _ = try await client.loadModel(
                provider: .lmStudio, modelName: "model-a",
                baseURLString: "http://127.0.0.1:1234"
            )
            XCTFail("Expected throw")
        } catch let error as LLMClientError {
            if case .badHTTPStatus(let code, _) = error {
                XCTAssertEqual(code, 500)
            } else {
                XCTFail("Expected badHTTPStatus, got \(error)")
            }
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testLoad_invalidBaseURL_throws() async {
        let session = RecordingSession()
        let client = NativeLMStudioClient(session: session)

        do {
            _ = try await client.loadModel(provider: .lmStudio, modelName: "m", baseURLString: "")
            XCTFail("Expected throw")
        } catch let error as LLMClientError {
            if case .invalidBaseURL = error { /* ok */ } else {
                XCTFail("Expected invalidBaseURL, got \(error)")
            }
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    // MARK: - unload happy path

    func testUnload_postsCorrectURLAndBody() async throws {
        let session = RecordingSession()
        session.responseBody = Data(#"{"instance_id":"openai/gpt-oss-20b"}"#.utf8)
        let client = NativeLMStudioClient(session: session)

        try await client.unloadModel(
            provider: .lmStudio, instanceID: "openai/gpt-oss-20b",
            baseURLString: "http://127.0.0.1:1234"
        )

        XCTAssertEqual(session.capturedURL?.absoluteString, "http://127.0.0.1:1234/api/v1/models/unload")
        XCTAssertEqual(session.capturedMethod, "POST")
        let body = decodeJSON(session.capturedBody)
        XCTAssertEqual(body["instance_id"] as? String, "openai/gpt-oss-20b")
    }

    // MARK: - unload idempotency

    func testUnload_404_isTreatedAsSuccess() async throws {
        let session = RecordingSession()
        session.statusCode = 404
        session.responseBody = Data(#"{"error":"instance not found"}"#.utf8)
        let client = NativeLMStudioClient(session: session)

        // Must not throw — instance is already gone, desired state holds.
        try await client.unloadModel(
            provider: .lmStudio, instanceID: "stale-id",
            baseURLString: "http://127.0.0.1:1234"
        )
    }

    func testUnload_2xx_isSuccess() async throws {
        // Plain 2xx — common happy path.
        let session = RecordingSession()
        session.statusCode = 200
        session.responseBody = Data(#"{"instance_id":"x"}"#.utf8)
        let client = NativeLMStudioClient(session: session)

        try await client.unloadModel(
            provider: .lmStudio, instanceID: "x",
            baseURLString: "http://127.0.0.1:1234"
        )
    }

    /// C5 regression: each documented "already unloaded" sentinel substring
    /// must be honored when it appears in the structured `error.message` of
    /// a non-404 error response.
    func testUnload_4xx_alreadyUnloadedSubstrings_isSuccess() async throws {
        let phrases = [
            "instance not found",
            "no such instance",
            "instance is not loaded",
        ]
        for phrase in phrases {
            let session = RecordingSession()
            session.statusCode = 400
            session.responseBody = Data(#"{"error":{"message":"\#(phrase)"}}"#.utf8)
            let client = NativeLMStudioClient(session: session)

            try await client.unloadModel(
                provider: .lmStudio, instanceID: "x",
                baseURLString: "http://127.0.0.1:1234"
            )
        }
    }

    /// C5 regression: substring "not loaded" appears in the LoRA error
    /// "the requested adapter is not loaded into the base model". That MUST
    /// throw — the adapter mismatch is a real failure, not "already
    /// unloaded". Pre-fix lower-bodied substring matching swallowed it.
    func testUnload_4xx_loraNotLoadedIntoBaseModel_throws() async {
        let session = RecordingSession()
        session.statusCode = 400
        session.responseBody = Data(#"{"error":{"message":"the requested adapter is not loaded into the base model"}}"#.utf8)
        let client = NativeLMStudioClient(session: session)

        do {
            try await client.unloadModel(provider: .lmStudio, instanceID: "x", baseURLString: "http://127.0.0.1:1234")
            XCTFail("Expected throw — LoRA error must not be classified as 'already unloaded'")
        } catch let error as LLMClientError {
            if case .badHTTPStatus(let code, _) = error {
                XCTAssertEqual(code, 400)
            } else {
                XCTFail("Expected badHTTPStatus, got \(error)")
            }
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    /// C5 regression: bare-string error envelope (`{"error": "..."}`) must
    /// also be parsed for the sentinel substrings.
    func testUnload_4xx_bareStringErrorEnvelope_alreadyUnloaded() async throws {
        let session = RecordingSession()
        session.statusCode = 400
        session.responseBody = Data(#"{"error":"instance not found"}"#.utf8)
        let client = NativeLMStudioClient(session: session)

        try await client.unloadModel(provider: .lmStudio, instanceID: "x", baseURLString: "http://127.0.0.1:1234")
    }

    // MARK: - listLoadedInstances (C1 wire test)

    /// C1 regression: the adoption path used by `EmbeddingModelLifecycleService`
    /// to detect models already loaded server-side. Must (a) hit
    /// `/api/v0/models`, (b) filter to `state == "loaded"`, (c) strip the
    /// LM Studio `:N` dedup suffix from the canonical name, and (d) preserve
    /// the raw id as `instanceID` so a subsequent unload targets the right
    /// instance.
    func testListLoadedInstances_returnsLoadedModels_canonicalizesSuffix() async throws {
        let session = RecordingSession()
        session.responseBody = Data(#"""
        {
          "data": [
            {"id":"text-embedding-nomic-embed-text-v1.5","state":"loaded","type":"embeddings"},
            {"id":"text-embedding-nomic-embed-text-v1.5:2","state":"loaded","type":"embeddings"},
            {"id":"granite-embedding","state":"not-loaded","type":"embeddings"},
            {"id":"qwen-llm","state":"loaded","type":"llm"}
          ]
        }
        """#.utf8)
        let client = NativeLMStudioClient(session: session)

        let loaded = try await client.listLoadedInstances(
            provider: .lmStudio, baseURLString: "http://127.0.0.1:1234").adoptable

        XCTAssertEqual(session.capturedURL?.absoluteString,
                       "http://127.0.0.1:1234/api/v0/models",
                       "Must hit the v0 endpoint — v1 has no per-instance state")
        XCTAssertEqual(session.capturedMethod, "GET")

        XCTAssertEqual(loaded.count, 3, "not-loaded entries must be filtered out")

        // Canonical names: suffix stripped for the duplicate, untouched for others.
        let names = Set(loaded.map(\.modelName))
        XCTAssertTrue(names.contains("text-embedding-nomic-embed-text-v1.5"))
        XCTAssertTrue(names.contains("qwen-llm"))

        // Both the suffixed and unsuffixed variants share the same canonical
        // name so adoption matches against `EmbeddingConfig.modelName` works
        // regardless of which instance is alive.
        let nomic = loaded.filter { $0.modelName == "text-embedding-nomic-embed-text-v1.5" }
        XCTAssertEqual(nomic.count, 2)
        let nomicIDs = Set(nomic.map(\.instanceID))
        XCTAssertEqual(nomicIDs, [
            "text-embedding-nomic-embed-text-v1.5",
            "text-embedding-nomic-embed-text-v1.5:2",
        ], "Raw ids preserved so unload can target each instance individually")
    }

    /// 404 from /api/v0/models means LM Studio is older than the v0 listing endpoint: the server
    /// is fine, the question has no answer here. It must NOT throw — adoption callers fall through
    /// to `loadModel` — and it must NOT claim an empty server either.
    ///
    /// This test asserted `XCTAssertEqual(loaded, [])` until 2026-08-19, which is what a server
    /// with nothing loaded returns. It was written for the adoption callers, for whom the two are
    /// the same; it then travelled to the benchmark's residency check, for whom they are not, and
    /// recorded "already alone" about servers that had answered nothing.
    ///
    /// RED: return `.listed([])` for the 404 → the empty case below stops distinguishing it, and
    /// `BenchmarkResidencyPreparer` reports a verification it never made.
    func testListLoadedInstances_404_reportsUnsupported_notAnEmptyServer() async throws {
        let session = RecordingSession()
        session.statusCode = 404
        session.responseBody = Data(#"{"error":"unknown route"}"#.utf8)
        let client = NativeLMStudioClient(session: session)

        let listing = try await client.listLoadedInstances(
            provider: .lmStudio, baseURLString: "http://127.0.0.1:1234")

        XCTAssertEqual(listing, .unsupported)
        XCTAssertNotEqual(listing, .listed([]), "an unanswered question is not an empty answer")
        XCTAssertTrue(listing.adoptable.isEmpty, "adoption callers still see nothing to adopt")
    }

    /// The complement: a 200 whose `data` holds no loaded entry IS an answer, and must stay
    /// distinguishable from the 404 above.
    ///
    /// RED: return `.unsupported` when the parsed list comes out empty → a genuinely idle server
    /// reads as one that cannot be inspected, and the benchmark stops preparing it.
    func testListLoadedInstances_emptyButAnswered_isListedNotUnsupported() async throws {
        let session = RecordingSession()
        session.responseBody = Data(#"{"data":[{"id":"a","state":"not-loaded","type":"llm"}]}"#.utf8)
        let client = NativeLMStudioClient(session: session)

        let listing = try await client.listLoadedInstances(
            provider: .lmStudio, baseURLString: "http://127.0.0.1:1234")

        XCTAssertEqual(listing, .listed([]))
    }

    func testCanonicalModelName_stripsNumericSuffixOnly() {
        XCTAssertEqual(NativeLMStudioClient.canonicalModelName("model-a"), "model-a")
        XCTAssertEqual(NativeLMStudioClient.canonicalModelName("model-a:2"), "model-a")
        XCTAssertEqual(NativeLMStudioClient.canonicalModelName("model-a:99"), "model-a")
        // Non-numeric suffix is real model versioning (e.g. `:latest`) — NOT
        // a dedup suffix. Must be preserved so we don't collapse unrelated
        // models.
        XCTAssertEqual(NativeLMStudioClient.canonicalModelName("model-a:latest"), "model-a:latest")
        XCTAssertEqual(NativeLMStudioClient.canonicalModelName("ns/model:1.5"), "ns/model:1.5",
                       "Decimal version strings (semver) are not dedup suffixes")
    }

    func testUnload_5xx_throws() async {
        let session = RecordingSession()
        session.statusCode = 500
        session.responseBody = Data("oops".utf8)
        let client = NativeLMStudioClient(session: session)

        do {
            try await client.unloadModel(provider: .lmStudio, instanceID: "x", baseURLString: "http://127.0.0.1:1234")
            XCTFail("Expected throw")
        } catch let error as LLMClientError {
            if case .badHTTPStatus(let code, _) = error {
                XCTAssertEqual(code, 500)
            } else {
                XCTFail("Expected badHTTPStatus, got \(error)")
            }
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }
}

// MARK: - Transport guards

/// The `guard let http = response as? HTTPURLResponse` and `URL(string:)` arms that every
/// REST method on this client carries a private copy of.
///
/// They are not decoration. A `URLResponse` that is not an `HTTPURLResponse` is what a
/// non-HTTP scheme produces — and the base URL is a free-text field the user types, so
/// `ftp://` or `file://` reaches here as a typo, not as an attack. Falling through to the
/// decoder instead would surface "The data couldn't be read" for a wrong scheme, which names
/// neither the setting at fault nor the fix.
///
/// RED: drop any one `guard let http = ... else { throw .missingResponse }` → the matching
/// test below stops throwing and reports a decode failure instead.
final class NativeLMStudioTransportGuardTests: XCTestCase {

    /// Answers with a bare `URLResponse` — exactly what a `file://` or `ftp://` base URL yields.
    private final class NonHTTPSession: NetworkSession, @unchecked Sendable {
        var body = Data()
        func sessionData(for request: URLRequest) async throws -> (Data, URLResponse) {
            (body, URLResponse(url: request.url!, mimeType: nil,
                               expectedContentLength: 0, textEncodingName: nil))
        }
        func sessionBytes(for _: URLRequest) async throws -> (URLSession.AsyncBytes, URLResponse) {
            fatalError("Not used")
        }
    }

    private final class StatusSession: NetworkSession, @unchecked Sendable {
        var statusCode = 500
        var body = Data("upstream exploded".utf8)
        func sessionData(for request: URLRequest) async throws -> (Data, URLResponse) {
            (body, HTTPURLResponse(url: request.url!, statusCode: statusCode,
                                   httpVersion: nil, headerFields: nil)!)
        }
        func sessionBytes(for _: URLRequest) async throws -> (URLSession.AsyncBytes, URLResponse) {
            fatalError("Not used")
        }
    }

    private let base = "http://127.0.0.1:1234"

    func testFetchModels_nonHTTPResponse_throwsMissingResponse() async {
        let client = NativeLMStudioClient(session: NonHTTPSession())
        await assertThrows(LLMClientError.missingResponse) {
            _ = try await client.fetchModels(config: LLMConfig(baseURLString: base), visionOnly: false)
        }
    }

    /// The status body is carried onto the error so the banner can say WHAT the server
    /// objected to; an empty `badHTTPStatus(500, nil)` is a dead end for the user.
    func testFetchModels_serverError_carriesTheBodyOntoTheError() async {
        let client = NativeLMStudioClient(session: StatusSession())
        do {
            _ = try await client.fetchModels(config: LLMConfig(baseURLString: base), visionOnly: false)
            XCTFail("a 500 must not decode as a model list")
        } catch let LLMClientError.badHTTPStatus(code, body) {
            XCTAssertEqual(code, 500)
            XCTAssertEqual(body, "upstream exploded",
                           "the server's own words are the only actionable part of a 500")
        } catch {
            XCTFail("expected .badHTTPStatus, got \(error)")
        }
    }

    func testLoadModel_nonHTTPResponse_throwsMissingResponse() async {
        let client = NativeLMStudioClient(session: NonHTTPSession())
        await assertThrows(LLMClientError.missingResponse) {
            _ = try await client.loadModel(provider: .lmStudio, modelName: "m", baseURLString: base)
        }
    }

    /// Unload has an idempotent-404 rule and two "already unloaded" sentinels, so it swallows
    /// more than its siblings — this pins that a transport-level failure is NOT among them.
    func testUnloadModel_nonHTTPResponse_throwsMissingResponse() async {
        let client = NativeLMStudioClient(session: NonHTTPSession())
        await assertThrows(LLMClientError.missingResponse) {
            try await client.unloadModel(provider: .lmStudio, instanceID: "i", baseURLString: base)
        }
    }

    func testListLoadedInstances_nonHTTPResponse_throwsMissingResponse() async {
        let client = NativeLMStudioClient(session: NonHTTPSession())
        await assertThrows(LLMClientError.missingResponse) {
            _ = try await client.listLoadedInstances(provider: .lmStudio, baseURLString: base)
        }
    }

    /// `listLoadedInstances` reports `.unsupported` on a 404, but a base URL that is not a URL at
    /// all is a settings error, not "this server cannot list" — it must name itself. (The old
    /// wording here also claimed a decode failure degrades; it throws, and always has.)
    func testListLoadedInstances_unparseableBaseURL_throwsInvalidBaseURL() async {
        let client = NativeLMStudioClient(session: NonHTTPSession())
        do {
            _ = try await client.listLoadedInstances(provider: .lmStudio, baseURLString: "")
            XCTFail("an empty base URL must not read as a reachable server")
        } catch let LLMClientError.invalidBaseURL(value) {
            XCTAssertEqual(value, "", "the offending value must ride along for the banner")
        } catch {
            XCTFail("expected .invalidBaseURL, got \(error)")
        }
    }

    private func assertThrows(
        _ expected: LLMClientError,
        file: StaticString = #filePath, line: UInt = #line,
        _ body: () async throws -> Void
    ) async {
        do {
            try await body()
            XCTFail("expected \(expected)", file: file, line: line)
        } catch let error as LLMClientError {
            XCTAssertEqual(String(describing: error), String(describing: expected),
                           file: file, line: line)
        } catch {
            XCTFail("expected \(expected), got \(error)", file: file, line: line)
        }
    }
}
