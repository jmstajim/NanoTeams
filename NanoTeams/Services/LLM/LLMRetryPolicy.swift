import Foundation

/// Decides whether a thrown LLM error is worth retrying, or is permanent and
/// should fail the step immediately.
///
/// The step-execution retry loop ([`LLMExecutionService+StepLifecycle`]) used to
/// retry *every* thrown error, bounded only by `maxLLMRetries` (default `0` =
/// unlimited). A permanent error — a wrong model identifier (HTTP 404
/// `model_not_found`), an auth failure (401/403), or an invalid base URL — would
/// then spin forever, appending a noisy "attempt N" bubble each pass and never
/// reaching `.failed`, so the user never got an error bubble. This policy lets
/// the loop short-circuit those: permanent → throw now → step fails → bubble.
///
/// Stateless on purpose (mirrors `LLMAuthErrorClassifier` / `LoopRecoveryPolicy`)
/// so the retry loop can consult it without plumbing.
nonisolated enum LLMRetryPolicy {

    /// `false` for permanent errors that cannot recover by retrying (wrong model,
    /// auth, malformed URL). `true` for transient/recoverable errors (network,
    /// rate limit, 5xx, poisoned-chain 400). Non-`LLMClientError` errors
    /// (URLError, transport) default to retryable.
    static func isRetryable(_ error: Error) -> Bool {
        // Checked before every other rule: the prompt that did not fit is resent
        // byte-identical on every attempt — the wire is append-only and cannot shrink
        // between them — so the answer cannot change. Ollama's MLX runner reports it as
        // an HTTP 400 body and LM Studio as a mid-stream `providerError`, both of which
        // the rules below would call transient; with `maxLLMRetries = 0` that was an
        // unbounded retry loop of the one error that is honest about its cause
        // (playbook R2.7.4; `ContextOverflowClassifier` was wired only into the
        // work-folder-context generation until 2026-09-07).
        if ContextOverflowClassifier.isContextOverflow(error) { return false }
        guard let clientError = error as? LLMClientError else {
            return true // network / transport / unknown → transient, retry
        }
        switch clientError {
        case .invalidBaseURL:
            // A malformed/empty server URL won't fix itself by retrying — the
            // user has to correct the configuration.
            return false
        case .rateLimited:
            // Throttling is transient; the loop backs off and retries.
            return true
        case .missingResponse:
            // Could be a transient server hiccup — retry.
            return true
        case .providerError(let message):
            // Model-load failures ("no free memory to load", "failed to load model", …)
            // arrive as mid-stream provider errors too — never spin on them.
            return !ModelLoadFailureClassifier.matches(message)
        case .nativeToolCallRejected:
            // The MODEL wrote a call the server's grammar could not read. A byte-identical
            // resend re-rolls the same dice; the step's malformed-call branch nudges instead
            // and escalates on the third strike (`handleNoToolCalls`).
            return false
        case .serverRefused(let refusal):
            // Decided where the envelope was decoded, by the client that knows what its
            // server means by each code — this policy knows no server (CLAUDE.md #410).
            switch refusal.disposition {
            case .permanent: return false
            case .retry: return true
            }
        case .modelNotServed:
            // The server will not start serving another model because it was asked twice.
            return false
        case .badHTTPStatus(let code, let body):
            // Checked BEFORE the 4xx/5xx split: "LM Studio has no free memory
            // to load this model" arrives as a 500, which the rule below would
            // call transient. It is not — it cannot clear by waiting, and with
            // `maxLLMRetries = 0` (unlimited) it produced an unbounded retry
            // loop that never reached `.failed`, so the user got "attempt N"
            // forever and never an error bubble.
            if let body, ModelLoadFailureClassifier.matches(body) { return false }
            // 4xx are client errors and permanent EXCEPT:
            //   400 — poisoned-chain recovery: the loop clears the session and
            //         rebuilds the conversation statelessly, which can succeed.
            //   408 — request timeout (transient).
            //   429 — rate limit (normally surfaced as `.rateLimited`, guarded here too).
            // Everything else 4xx (401/403/404/405/409/410/422/…) is permanent.
            // 5xx are transient server errors → retry.
            if (400..<500).contains(code) {
                return code == 400 || code == 408 || code == 429
            }
            return true
        }
    }

    /// `true` for errors whose ONLY recoverable path is repairing a poisoned conversation
    /// tail (HTTP 400). If `ConversationRepairService.repairConversationIfNeeded` found
    /// nothing to repair, resending the byte-identical wire cannot succeed — throw instead
    /// of looping forever.
    static func requiresConversationRepair(_ error: Error) -> Bool {
        guard case .badHTTPStatus(400, _)? = error as? LLMClientError else {
            return false
        }
        return true
    }

    /// The longest a server's own `Retry-After` is honoured for, and the shortest. A server
    /// that names a wait is believed — it knows how long its engine takes to come back — but
    /// within bounds: an absurd value must not park a step for an hour, and zero must not turn
    /// the loop into a spin. Splash sends 1…59 s (`supervision.py`, 1.7.4).
    static let serverNamedDelayRange: ClosedRange<Double> = 1...60

    private static func serverNamedDelay(for error: Error) -> UInt64? {
        let named: Double?
        switch error as? LLMClientError {
        case .rateLimited(let retryAfter)?:
            named = retryAfter
        case .serverRefused(let refusal)?:
            if case .retry(let afterSeconds) = refusal.disposition { named = afterSeconds } else { named = nil }
        default:
            named = nil
        }
        guard let named, named.isFinite else { return nil }
        let clamped = min(max(named, serverNamedDelayRange.lowerBound), serverNamedDelayRange.upperBound)
        return UInt64(clamped.rounded(.up))
    }

    /// How long to wait before the retry of `error`: the server's own figure when the failure
    /// carried one, else `defaultSeconds`.
    ///
    /// Until 2026-11-30 the loop slept `defaultSeconds` whatever the server said — a
    /// `.rateLimited(retryAfter:)` carried its figure all the way here and nothing read it.
    /// Rounded UP to whole seconds: the notice shows whole seconds, and retrying a moment
    /// early is the one way to waste the attempt.
    static func delaySeconds(after error: Error, default defaultSeconds: UInt64) -> UInt64 {
        serverNamedDelay(for: error) ?? defaultSeconds
    }

    /// Exponential backoff with bounded jitter for repeated retry attempts.
    /// Honors a server-named `Retry-After` (clamped to `1...60`) verbatim when present;
    /// otherwise scales `defaultSeconds * 2^min(max(0, attempt - 1), 6)` capped at `maxSeconds`
    /// plus bounded jitter (injectable RNG for deterministic tests).
    static func delaySeconds(
        after error: Error,
        attempt: Int,
        default defaultSeconds: UInt64,
        maxSeconds: UInt64 = 60,
        jitter: (UInt64) -> UInt64 = { maxJitter in
            maxJitter > 0 ? UInt64.random(in: 0...maxJitter) : 0
        }
    ) -> UInt64 {
        if let named = serverNamedDelay(for: error) {
            return named
        }
        guard defaultSeconds > 0 else { return 0 }
        let shift = min(max(0, attempt - 1), 6)
        let scaled = defaultSeconds.multipliedReportingOverflow(by: UInt64(1) << shift)
        let backoff = scaled.overflow ? maxSeconds : min(maxSeconds, scaled.partialValue)
        let jitterBound = min(backoff / 4, maxSeconds > backoff ? maxSeconds - backoff : 0)
        let addedJitter = jitterBound > 0 ? min(jitter(jitterBound), jitterBound) : 0
        return backoff + addedJitter
    }
}
