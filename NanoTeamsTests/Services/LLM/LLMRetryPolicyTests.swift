import XCTest

@testable import NanoTeams

/// Pins the retryable/non-retryable classification used by the step-execution
/// retry loop. Permanent errors (wrong model / 404, auth, bad URL) must NOT be
/// retried — they fail the step immediately so an error bubble is produced.
final class LLMRetryPolicyTests: XCTestCase {

    // MARK: - Non-retryable (permanent → fail the step now)

    /// An overflow is permanent for THIS request: the wire is append-only, so the resend is
    /// byte-identical and the answer cannot change. Both wire shapes — the Ollama MLX
    /// runner's HTTP 400 body and LM Studio's mid-stream `providerError` — must short-circuit,
    /// because the 400 and `providerError` rules below would otherwise call them transient.
    func testContextOverflow_asProviderError_isNotRetryable() {
        XCTAssertFalse(LLMRetryPolicy.isRetryable(LLMClientError.providerError(
            "input length (200000 tokens) exceeds the model's maximum context length (32768 tokens)")))
    }

    func testContextOverflow_asHTTP400Body_isNotRetryable() {
        XCTAssertFalse(LLMRetryPolicy.isRetryable(LLMClientError.badHTTPStatus(
            400, "The number of tokens to keep from the initial prompt is greater than the context length.")))
    }

    func testHTTP400_withoutAnOverflowSignature_staysRetryable() {
        // The poisoned-chain recovery the 400 rule exists for must survive the overflow check.
        XCTAssertTrue(LLMRetryPolicy.isRetryable(LLMClientError.badHTTPStatus(400, "invalid request")))
    }

    func testBadHTTPStatus404_modelNotFound_isNotRetryable() {
        // The reported bug: an invalid model identifier looped 26+ times.
        XCTAssertFalse(LLMRetryPolicy.isRetryable(
            LLMClientError.badHTTPStatus(404, "{\"error\":{\"code\":\"model_not_found\"}}")))
    }

    func testBadHTTPStatus404_noBody_isNotRetryable() {
        XCTAssertFalse(LLMRetryPolicy.isRetryable(LLMClientError.badHTTPStatus(404, nil)))
    }

    func testBadHTTPStatus401_auth_isNotRetryable() {
        XCTAssertFalse(LLMRetryPolicy.isRetryable(LLMClientError.badHTTPStatus(401, nil)))
    }

    func testBadHTTPStatus403_forbidden_isNotRetryable() {
        XCTAssertFalse(LLMRetryPolicy.isRetryable(LLMClientError.badHTTPStatus(403, nil)))
    }

    func testBadHTTPStatus405_isNotRetryable() {
        XCTAssertFalse(LLMRetryPolicy.isRetryable(LLMClientError.badHTTPStatus(405, nil)))
    }

    func testBadHTTPStatus409_isNotRetryable() {
        XCTAssertFalse(LLMRetryPolicy.isRetryable(LLMClientError.badHTTPStatus(409, nil)))
    }

    func testBadHTTPStatus422_isNotRetryable() {
        XCTAssertFalse(LLMRetryPolicy.isRetryable(LLMClientError.badHTTPStatus(422, nil)))
    }

    func testInvalidBaseURL_isNotRetryable() {
        XCTAssertFalse(LLMRetryPolicy.isRetryable(LLMClientError.invalidBaseURL("htp://typo")))
    }

    // MARK: - Retryable (transient / recoverable)

    func testBadHTTPStatus400_poisonedChain_isRetryable() {
        // 400 keeps retrying: the loop clears the session and rebuilds the
        // conversation statelessly, which can recover a poisoned chain.
        XCTAssertTrue(LLMRetryPolicy.isRetryable(
            LLMClientError.badHTTPStatus(400, "previous_response_not_found")))
    }

    func testBadHTTPStatus408_requestTimeout_isRetryable() {
        XCTAssertTrue(LLMRetryPolicy.isRetryable(LLMClientError.badHTTPStatus(408, nil)))
    }

    func testBadHTTPStatus429_isRetryable() {
        XCTAssertTrue(LLMRetryPolicy.isRetryable(LLMClientError.badHTTPStatus(429, nil)))
    }

    func testBadHTTPStatus500_isRetryable() {
        XCTAssertTrue(LLMRetryPolicy.isRetryable(LLMClientError.badHTTPStatus(500, nil)))
    }

    func testBadHTTPStatus503_withBody_isRetryable() {
        XCTAssertTrue(LLMRetryPolicy.isRetryable(LLMClientError.badHTTPStatus(503, "model loading")))
    }

    func testRateLimited_isRetryable() {
        XCTAssertTrue(LLMRetryPolicy.isRetryable(LLMClientError.rateLimited(retryAfter: 30)))
    }

    func testMissingResponse_isRetryable() {
        XCTAssertTrue(LLMRetryPolicy.isRetryable(LLMClientError.missingResponse))
    }

    func testProviderError_isRetryable() {
        // Not an overflow sentence: those are permanent (see the overflow cases above).
        XCTAssertTrue(LLMRetryPolicy.isRetryable(LLMClientError.providerError("internal server error")))
    }

    func testURLError_networkTransport_isRetryable() {
        XCTAssertTrue(LLMRetryPolicy.isRetryable(URLError(.timedOut)))
        XCTAssertTrue(LLMRetryPolicy.isRetryable(URLError(.notConnectedToInternet)))
        XCTAssertTrue(LLMRetryPolicy.isRetryable(URLError(.networkConnectionLost)))
    }

    func testGenericNSError_isRetryable() {
        XCTAssertTrue(LLMRetryPolicy.isRetryable(NSError(domain: "x", code: 1)))
    }

    func testCancellationError_isRetryable_butHandledUpstream() {
        // CancellationError is caught separately in the lifecycle loop and never
        // reaches the generic catch where isRetryable is consulted. Defaulting it
        // to retryable is harmless and documents the non-LLMClientError fall-through.
        XCTAssertTrue(LLMRetryPolicy.isRetryable(CancellationError()))
    }

    // MARK: - Boundaries

    func test499_isNotRetryable_but500_isRetryable() {
        XCTAssertFalse(LLMRetryPolicy.isRetryable(LLMClientError.badHTTPStatus(499, nil)))
        XCTAssertTrue(LLMRetryPolicy.isRetryable(LLMClientError.badHTTPStatus(500, nil)))
    }

    func test400_isRetryable_but401_isNotRetryable() {
        XCTAssertTrue(LLMRetryPolicy.isRetryable(LLMClientError.badHTTPStatus(400, nil)))
        XCTAssertFalse(LLMRetryPolicy.isRetryable(LLMClientError.badHTTPStatus(401, nil)))
    }

    func testBelow400_fallsThroughToRetryable() {
        // Only 4xx are treated as permanent; anything below 400 (a 3xx surfaced as
        // badHTTPStatus, or a defensive 200) falls through to retryable. Pinned so
        // the `(400..<500)` lower bound is a deliberate choice, not an accident.
        XCTAssertTrue(LLMRetryPolicy.isRetryable(LLMClientError.badHTTPStatus(302, nil)))
        XCTAssertTrue(LLMRetryPolicy.isRetryable(LLMClientError.badHTTPStatus(200, nil)))
    }

    // MARK: - Status-code boundary corners

    func testTeapot418_arbitrary4xx_isNotRetryable() {
        // Any 4xx outside the {400,408,429} recoverable set is permanent.
        XCTAssertFalse(LLMRetryPolicy.isRetryable(LLMClientError.badHTTPStatus(418, nil)))
        XCTAssertFalse(LLMRetryPolicy.isRetryable(LLMClientError.badHTTPStatus(451, nil)))
    }

    func test599_topOf5xx_isRetryable() {
        XCTAssertTrue(LLMRetryPolicy.isRetryable(LLMClientError.badHTTPStatus(599, nil)))
    }

    func test600_above5xx_isRetryable() {
        // Above the 5xx band still falls through `(400..<500)` to retryable.
        XCTAssertTrue(LLMRetryPolicy.isRetryable(LLMClientError.badHTTPStatus(600, nil)))
    }

    func testZeroAndNegativeStatus_areRetryable() {
        XCTAssertTrue(LLMRetryPolicy.isRetryable(LLMClientError.badHTTPStatus(0, nil)))
        XCTAssertTrue(LLMRetryPolicy.isRetryable(LLMClientError.badHTTPStatus(-1, nil)))
    }


    // MARK: - Native tool call rejected (2026-09-13)

    /// The MODEL wrote a call the server's grammar could not read; a byte-identical resend
    /// re-rolls the same dice. The step's malformed-call branch nudges instead.
    func testNativeToolCallRejected_isNotRetryable() {
        XCTAssertFalse(LLMRetryPolicy.isRetryable(
            LLMClientError.nativeToolCallRejected("tool call does not match the expected peg-native format")))
        XCTAssertFalse(LLMRetryPolicy.isRetryable(LLMClientError.nativeToolCallRejected("")))
    }

    // MARK: - Provider error model-load failures (P0.6)

    func testProviderError_modelLoadFailure_isNotRetryable() {
        XCTAssertFalse(LLMRetryPolicy.isRetryable(
            LLMClientError.providerError(#"{"error":{"type":"model_load_failed","message":"Failed to load LLM"}}"#)))
        XCTAssertFalse(LLMRetryPolicy.isRetryable(
            LLMClientError.providerError("Failed to load model: insufficient VRAM")))
        XCTAssertFalse(LLMRetryPolicy.isRetryable(
            LLMClientError.providerError("Could not load model: out of memory")))
        XCTAssertFalse(LLMRetryPolicy.isRetryable(
            LLMClientError.providerError("Could not load model: not enough memory")))
    }

    // MARK: - Conversation repair requirement (P0.6)

    func testRequiresConversationRepair_onlyForHTTP400() {
        XCTAssertTrue(LLMRetryPolicy.requiresConversationRepair(LLMClientError.badHTTPStatus(400, "bad request")))
        XCTAssertTrue(LLMRetryPolicy.requiresConversationRepair(LLMClientError.badHTTPStatus(400, nil)))
        XCTAssertFalse(LLMRetryPolicy.requiresConversationRepair(LLMClientError.badHTTPStatus(500, nil)))
        XCTAssertFalse(LLMRetryPolicy.requiresConversationRepair(LLMClientError.badHTTPStatus(503, nil)))
        XCTAssertFalse(LLMRetryPolicy.requiresConversationRepair(LLMClientError.providerError("boom")))
        XCTAssertFalse(LLMRetryPolicy.requiresConversationRepair(URLError(.timedOut)))
    }

    // MARK: - Exponential backoff + jitter (P1.5)

    func testDelaySeconds_exponentialBackoffSequence_cappedAtMaxSeconds() {
        let error = URLError(.cannotConnectToHost)
        let delays = (1...7).map { attempt in
            LLMRetryPolicy.delaySeconds(
                after: error,
                attempt: attempt,
                default: 2,
                maxSeconds: 60,
                jitter: { _ in 0 })
        }
        XCTAssertEqual(delays, [2, 4, 8, 16, 32, 60, 60])
    }

    func testDelaySeconds_addsBoundedJitterWithoutExceedingCap() {
        let error = URLError(.timedOut)
        // Base 10: attempt 1 -> 10 + maxJitter(2) = 12; attempt 2 -> 20 + 5 = 25; attempt 4 -> 60 (capped)
        XCTAssertEqual(
            LLMRetryPolicy.delaySeconds(after: error, attempt: 1, default: 10, maxSeconds: 60, jitter: { $0 }),
            12)
        XCTAssertEqual(
            LLMRetryPolicy.delaySeconds(after: error, attempt: 2, default: 10, maxSeconds: 60, jitter: { $0 }),
            25)
        XCTAssertEqual(
            LLMRetryPolicy.delaySeconds(after: error, attempt: 4, default: 10, maxSeconds: 60, jitter: { $0 }),
            60)
        // Even an out-of-range jitter callback is clamped to the bound.
        XCTAssertEqual(
            LLMRetryPolicy.delaySeconds(after: error, attempt: 1, default: 10, maxSeconds: 60, jitter: { _ in 999 }),
            12)
    }

    func testDelaySeconds_withAttempt_honorsServerRetryAfterClamped() {
        XCTAssertEqual(
            LLMRetryPolicy.delaySeconds(
                after: LLMClientError.rateLimited(retryAfter: 7.1),
                attempt: 5,
                default: 2,
                jitter: { $0 }),
            8)
        XCTAssertEqual(
            LLMRetryPolicy.delaySeconds(
                after: LLMClientError.rateLimited(retryAfter: 500),
                attempt: 1,
                default: 2,
                jitter: { $0 }),
            60)
        XCTAssertEqual(
            LLMRetryPolicy.delaySeconds(
                after: URLError(.timedOut),
                attempt: 3,
                default: 0,
                jitter: { $0 }),
            0)
    }
}
