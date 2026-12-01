import XCTest

@testable import NanoTeams

/// `SplashErrorMapper` — every row of the refusal table, in the two forms a refusal arrives in:
/// a non-2xx response, and a `data:` frame on a response that had already opened with 200.
/// Envelopes are Splash 1.7.4's (`server/errors.py`, `docs/api.md` "Errors").
final class SplashErrorMapperTests: XCTestCase {

    private func envelope(_ message: String, type: String, code: String) -> String {
        #"{"error":{"message":"\#(message)","type":"\#(type)","code":"\#(code)"}}"#
    }

    private func refusal(
        _ status: Int, _ body: String?, retryAfter: Double? = nil,
        file: StaticString = #filePath, line: UInt = #line
    ) -> LLMServerRefusal? {
        guard case .serverRefused(let refusal) = SplashErrorMapper.error(
            status: status, body: body, retryAfterSeconds: retryAfter)
        else {
            XCTFail("expected a typed refusal for HTTP \(status)", file: file, line: line)
            return nil
        }
        return refusal
    }

    private func frame(_ message: String?, type: String?, code: String?) -> LLMServerRefusal? {
        guard case .serverRefused(let refusal) = SplashErrorMapper.error(
            frame: .init(message: message, type: type, code: code))
        else { return nil }
        return refusal
    }

    // MARK: - The prompt did not fit

    func testContextWindowOverflow_isPermanent_andNamesTheWindow() {
        let body = envelope(
            "prompt exceeds the context window: 140000 tokens > 131071 maximum input tokens",
            type: "invalid_request_error", code: "context_length_exceeded")
        let r = refusal(400, body)
        XCTAssertEqual(r?.overflow, .contextWindow)
        XCTAssertEqual(r?.disposition, .permanent)
        XCTAssertEqual(r?.code, "context_length_exceeded")
        XCTAssertEqual(r?.status, 400)
        XCTAssertEqual(r?.message, "prompt exceeds the context window: 140000 tokens > 131071 maximum input tokens")
    }

    func testMemoryOverflow_sharesTheCode_andIsADifferentLimit() {
        let message = "prompt does not fit in this server's memory: 90000 tokens > 60000 tokens it holds for this request now; restart the server with a larger --max-memory"
        XCTAssertEqual(
            refusal(400, envelope(message, type: "invalid_request_error", code: "context_length_exceeded"))?.overflow,
            .serverMemory)
        // The engine's capacity error is the one overflow that can arrive mid-stream.
        let framed = frame(message, type: "invalid_request_error", code: "context_length_exceeded")
        XCTAssertEqual(framed?.overflow, .serverMemory)
        XCTAssertNil(framed?.status)
        XCTAssertEqual(framed?.disposition, .permanent)
    }

    func testOverflow_isAnOverflowToTheClassifier_andNeverRetried() {
        for error in [
            SplashErrorMapper.error(status: 400, body: envelope("prompt exceeds the context window: 9 tokens > 8 maximum input tokens", type: "invalid_request_error", code: "context_length_exceeded"), retryAfterSeconds: nil),
            SplashErrorMapper.error(frame: .init(message: "prompt does not fit in this server's memory", type: "invalid_request_error", code: "context_length_exceeded")),
        ] {
            XCTAssertTrue(ContextOverflowClassifier.isContextOverflow(error))
            XCTAssertFalse(LLMRetryPolicy.isRetryable(error))
        }
    }

    // MARK: - Non-2xx verdicts

    func test401_keepsTheSharedAuthShape() {
        let body = envelope("invalid or missing API key", type: "invalid_request_error", code: "authentication_error")
        XCTAssertEqual(SplashErrorMapper.error(status: 401, body: body, retryAfterSeconds: nil), .badHTTPStatus(401, body))
        XCTAssertTrue(
            LLMClientError.badHTTPStatus(401, body).errorDescription?.contains("Authentication required") == true)
        XCTAssertFalse(LLMRetryPolicy.isRetryable(SplashErrorMapper.error(status: 401, body: body, retryAfterSeconds: nil)))
    }

    /// On Splash a 403 is a Host or Origin the server was not started to accept — its sentence
    /// names the flag — so it must NOT be shown as a missing token.
    func test403_isTheServersOwnSentence_notAnAuthPrompt() {
        let r = refusal(403, envelope(
            "host not allowed; restart the server with --allowed-host example.local",
            type: "invalid_request_error", code: "forbidden"))
        XCTAssertEqual(r?.disposition, .permanent)
        XCTAssertEqual(r?.code, "forbidden")
        XCTAssertFalse(r?.userDescription.contains("API token") ?? true)
        XCTAssertTrue(r?.userDescription.contains("--allowed-host example.local") ?? false)
    }

    func testRequestErrors_arePermanent() {
        for (status, code) in [
            (400, "invalid_request_error"), (400, "constraint_error"), (400, "request_quarantined"),
            (404, "not_found"), (409, "engine_busy"), (413, "request_too_large"), (415, "unsupported_media_type"),
            (422, "detail"),
        ] {
            XCTAssertEqual(
                refusal(status, envelope("x", type: "invalid_request_error", code: code))?.disposition,
                .permanent, "HTTP \(status) \(code)")
        }
    }

    /// The reason a bare 400 is retried elsewhere — a poisoned response chain — does not exist
    /// on this provider, so a 400 whose body is not an envelope is permanent too.
    func testUndecodable4xx_isPermanent_andItsBodyIsTheMessage() {
        let html = refusal(400, "<html>Bad Request</html>")
        XCTAssertEqual(html?.disposition, .permanent)
        XCTAssertEqual(html?.message, "<html>Bad Request</html>")
        XCTAssertNil(html?.code)
        let empty = refusal(400, nil)
        XCTAssertEqual(empty?.disposition, .permanent)
        XCTAssertEqual(empty?.message, "HTTP 400")
        XCTAssertEqual(refusal(400, "")?.message, "HTTP 400", "an empty body is no body")
        XCTAssertEqual(refusal(400, "")?.disposition, .permanent)
        XCTAssertEqual(refusal(400, "   ")?.message, "HTTP 400")
    }

    /// 401 keeps the shared auth shape with or without a body; 403 is never the auth prompt.
    func testAuthStatuses_withNoBody() {
        XCTAssertEqual(SplashErrorMapper.error(status: 401, body: nil, retryAfterSeconds: nil), .badHTTPStatus(401, nil))
        let forbidden = refusal(403, nil)
        XCTAssertEqual(forbidden?.disposition, .permanent)
        XCTAssertEqual(forbidden?.message, "HTTP 403")
        XCTAssertEqual(forbidden?.status, 403)
    }

    func testOverloadAndRestart_areRetried_afterTheServersOwnWait() {
        for code in ["frontend_overloaded", "resource_timeout", "engine_recovering", "runtime_unavailable",
                     "server_shutdown", "mask_timeout", "kv_unreadable", "kv_write_budget", "runtime_busy"] {
            XCTAssertEqual(
                refusal(503, envelope("x", type: "server_error", code: code), retryAfter: 7)?.disposition,
                .retry(afterSeconds: 7), code)
        }
        XCTAssertEqual(refusal(503, envelope("x", type: "server_error", code: "engine_recovering"))?.disposition, .retry(afterSeconds: nil))
        XCTAssertEqual(refusal(529, envelope("x", type: "server_error", code: "overloaded"), retryAfter: 2)?.disposition, .retry(afterSeconds: 2))
        XCTAssertEqual(refusal(529, envelope("x", type: "server_error", code: "overloaded"))?.disposition, .retry(afterSeconds: nil))
    }

    /// A 503 whose body is not an envelope (a proxy's page in front of the server) is still the
    /// server asking for a wait, and still carries the wait it named.
    func testOverload_withAnUndecodableBody_isRetried_andKeepsItsWait() {
        let r = refusal(503, "<html>Service Unavailable</html>", retryAfter: 30)
        XCTAssertEqual(r?.disposition, .retry(afterSeconds: 30))
        XCTAssertEqual(r?.message, "<html>Service Unavailable</html>")
        XCTAssertNil(r?.code)
        XCTAssertEqual(refusal(503, nil)?.disposition, .retry(afterSeconds: nil))
        XCTAssertEqual(refusal(503, nil)?.message, "HTTP 503")
    }

    func testRetryAfter_reachesTheDelay_clamped() {
        func delay(_ retryAfter: Double?) -> UInt64 {
            LLMRetryPolicy.delaySeconds(
                after: SplashErrorMapper.error(
                    status: 503, body: envelope("x", type: "server_error", code: "engine_recovering"),
                    retryAfterSeconds: retryAfter),
                default: 10)
        }
        XCTAssertEqual(delay(1), 1)
        XCTAssertEqual(delay(59), 59)
        XCTAssertEqual(delay(0), 1)
        XCTAssertEqual(delay(600), 60)
        XCTAssertEqual(delay(nil), 10)
    }

    func testUploadTimeout408_isRetried_evenUnderTheTimeoutCode() {
        XCTAssertEqual(
            refusal(408, envelope("upload stalled", type: "invalid_request_error", code: "request_timeout"))?.disposition,
            .retry(afterSeconds: nil))
        // …and with no envelope at all: the status alone says "transport".
        XCTAssertEqual(refusal(408, nil)?.disposition, .retry(afterSeconds: nil))
        XCTAssertEqual(refusal(408, "timeout")?.disposition, .retry(afterSeconds: nil))
    }

    /// The request outlived `--request-timeout`: the same request against the same limit.
    func testRequestTimeout504_isPermanent() {
        XCTAssertEqual(
            refusal(504, envelope("request timed out", type: "server_error", code: "request_timeout"))?.disposition,
            .permanent)
    }

    /// "Engine stopped for good" arrives as a 500 — the status every other rule calls transient.
    func testEngineFailed_isPermanent_whileOther5xxAreRetried() {
        XCTAssertEqual(refusal(500, envelope("engine stopped", type: "server_error", code: "engine_failed"))?.disposition, .permanent)
        XCTAssertEqual(refusal(500, envelope("x", type: "server_error", code: "internal_server_error"))?.disposition, .retry(afterSeconds: nil))
        XCTAssertEqual(refusal(500, envelope("x", type: "server_error", code: "model_result_invalid"))?.disposition, .retry(afterSeconds: nil))
        XCTAssertEqual(refusal(500, "garbage")?.disposition, .retry(afterSeconds: nil))
        XCTAssertEqual(refusal(502, nil)?.disposition, .retry(afterSeconds: nil))
    }

    // MARK: - Frames: no status to read

    func testFrame_isClassifiedByItsType() {
        XCTAssertEqual(frame("engine is restarting", type: "server_error", code: "engine_recovering")?.disposition, .retry(afterSeconds: nil))
        XCTAssertEqual(frame("stopping", type: "server_error", code: "server_shutdown")?.disposition, .retry(afterSeconds: nil))
        XCTAssertEqual(frame("bad field", type: "invalid_request_error", code: "invalid_request_error")?.disposition, .permanent)
        XCTAssertNil(frame("x", type: "server_error", code: "engine_recovering")?.status)
    }

    func testFrame_withNoType_getsTheBenefitOfTheDoubt_likeAnyUntypedProviderError() {
        XCTAssertEqual(frame("something broke", type: nil, code: nil)?.disposition, .retry(afterSeconds: nil))
        XCTAssertEqual(frame(nil, type: nil, code: nil)?.message, "The server sent no reason.")
    }

    func testFrame_permanentCodes_holdWithoutAStatus() {
        XCTAssertEqual(frame("engine stopped", type: "server_error", code: "engine_failed")?.disposition, .permanent)
        XCTAssertEqual(frame("request timed out", type: "server_error", code: "request_timeout")?.disposition, .permanent)
    }

    /// A frame is never the model's call being rejected: Splash returns an unreadable call as
    /// content. The property lives in the CLIENT's stream policy — the seam the runner hands
    /// every frame to, with `sawGeneration` and `toolsDeclared`, the two facts LM Studio's
    /// policy reads to decide a rejection — so that is what is driven here, in the state most
    /// likely to read as one (tools declared, generation seen) and for frames whose words say
    /// "tool call". RED: route the frame through `NativeToolCallRejectionClassifier` as the
    /// LM Studio policy does → a late `context_length_exceeded` becomes "your call is malformed".
    func testStreamFrame_isNeverANativeToolCallRejection_inTheClientsPolicy() async {
        let client = SplashClient(session: UnusedSession(), tokenResolver: StubLLMTokenResolver([:]))
        let config = LLMConfig(provider: .splash, baseURLString: "http://127.0.0.1:8000", modelName: "m", toolCallingMode: .native)
        let frames: [OpenAIChatWire.ErrorDetail] = [
            .init(message: "failed to parse tool call", type: "server_error", code: "internal_server_error"),
            .init(message: "invalid tool call arguments", type: "invalid_request_error", code: "invalid_request_error"),
            .init(message: "prompt exceeds the context window: 140000 tokens > 131072 maximum input tokens",
                  type: "invalid_request_error", code: "context_length_exceeded"),
            .init(message: "engine is restarting", type: "server_error", code: "engine_recovering"),
            .init(message: "stopping", type: "server_error", code: "server_shutdown"),
            .init(message: nil, type: nil, code: nil),
        ]
        for detail in frames {
            for (saw, declared) in [(true, true), (false, true), (true, false)] {
                let error = await client.error(
                    forStreamFrame: detail, sawGeneration: saw, toolsDeclared: declared, config: config)
                guard case LLMClientError.serverRefused(let refusal)? = error as? LLMClientError else {
                    XCTFail("\(detail) saw=\(saw) tools=\(declared): \(error)")
                    continue
                }
                XCTAssertNil(refusal.status, "a frame carries no status")
                XCTAssertEqual(refusal.code, detail.code)
            }
        }
    }

    /// No request may leave a test that drives only the refusal table.
    private final class UnusedSession: NetworkSession, @unchecked Sendable {
        func sessionData(for request: URLRequest) async throws -> (Data, URLResponse) {
            XCTFail("no request expected: \(request)")
            throw URLError(.cancelled)
        }
        func sessionBytes(for request: URLRequest) async throws -> (URLSession.AsyncBytes, URLResponse) {
            XCTFail("no request expected: \(request)")
            throw URLError(.cancelled)
        }
    }

    // MARK: - Model not found

    func testModelNotFound_isRecognisedInBothForms() {
        let body = envelope("model old not found", type: "invalid_request_error", code: "model_not_found")
        XCTAssertTrue(SplashErrorMapper.isModelNotFound(SplashErrorMapper.error(status: 404, body: body, retryAfterSeconds: nil)))
        XCTAssertTrue(SplashErrorMapper.isModelNotFound(SplashErrorMapper.error(
            frame: .init(message: "model old not found", type: "invalid_request_error", code: "model_not_found"))))
    }

    func testOtherRefusals_areNotModelNotFound() {
        XCTAssertFalse(SplashErrorMapper.isModelNotFound(SplashErrorMapper.error(
            status: 404, body: envelope("not found", type: "invalid_request_error", code: "not_found"), retryAfterSeconds: nil)))
        XCTAssertFalse(SplashErrorMapper.isModelNotFound(.badHTTPStatus(404, "model_not_found")))
        XCTAssertFalse(SplashErrorMapper.isModelNotFound(.providerError("model_not_found")))
    }

    // MARK: - Decoding

    func testDetail_readsTheEnvelope_andNothingElse() {
        XCTAssertEqual(
            SplashErrorMapper.detail(fromBody: envelope("m", type: "t", code: "c")),
            .init(message: "m", type: "t", code: "c"))
        XCTAssertNil(SplashErrorMapper.detail(fromBody: nil))
        XCTAssertNil(SplashErrorMapper.detail(fromBody: ""))
        XCTAssertNil(SplashErrorMapper.detail(fromBody: "not json"))
        XCTAssertNil(SplashErrorMapper.detail(fromBody: #"{"status":"ok"}"#))
    }

    func testMessage_fallsBackToTheBody_whenTheEnvelopeHasNoSentence() {
        let body = #"{"error":{"type":"server_error","code":"internal_server_error"}}"#
        XCTAssertEqual(refusal(500, body)?.message, body)
        XCTAssertEqual(refusal(500, body)?.code, "internal_server_error")
    }
}
