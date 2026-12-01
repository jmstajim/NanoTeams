import Foundation

/// What each of Splash's refusals MEANS — the one place this app holds that knowledge.
///
/// Splash (1.7.4) answers every failure with `{"error":{"message","type","code"}}`: on a
/// non-2xx response, and — once its first keep-alive has opened the response with 200 — as a
/// `data:` frame with the same member and no status. So the verdicts here key on `code` and
/// `type` and treat the status as optional (CLAUDE.md #410). Pure: the chat stream, the model
/// surface and the connection check all read a refusal through it.
nonisolated enum SplashErrorMapper {

    /// Codes whose meaning the table below names. Everything else is decided by `type` and
    /// status.
    private enum Code {
        /// The engine stopped for good; the server's own table calls it final. Arrives as 500,
        /// the status every other rule reads as "transient".
        static let engineFailed = "engine_failed"
        /// The request outlived `--request-timeout`. A resend is the same request against the
        /// same limit, and each attempt costs the whole timeout before failing again.
        static let requestTimeout = "request_timeout"
    }

    /// The capacity form of `context_length_exceeded` opens with these words (`errors.py`); the
    /// window form opens "prompt exceeds the context window". Same code, different limit.
    private static let serverMemoryPrefix = "prompt does not fit in"

    // MARK: - Entry points

    /// A non-2xx response. `body` is the response text as read; `nil` when there was none.
    ///
    /// 401 keeps the shape every provider's auth failure has (`.badHTTPStatus`), so the one
    /// "add your API token" routing in `LLMClientError.errorDescription` covers Splash too. 403
    /// does NOT join it: on Splash that is a Host or Origin the server was not started to
    /// accept, and its sentence says which flag fixes it.
    static func error(status: Int, body: String?, retryAfterSeconds: Double?) -> LLMClientError {
        if status == 401 { return .badHTTPStatus(status, body) }
        return .serverRefused(refusal(
            status: status, detail: detail(fromBody: body), body: body,
            retryAfterSeconds: retryAfterSeconds))
    }

    /// A `data: {"error": …}` frame on a response that had already opened with 200.
    static func error(frame detail: OpenAIChatWire.ErrorDetail) -> LLMClientError {
        .serverRefused(refusal(status: nil, detail: detail, body: nil, retryAfterSeconds: nil))
    }

    /// Whether a refusal is "this server does not serve that model" — the one refusal whose
    /// useful answer needs a second request (what it serves instead), which the caller makes.
    static func isModelNotFound(_ error: LLMClientError) -> Bool {
        if case .serverRefused(let refusal) = error {
            return refusal.code == OpenAIChatWire.ErrorCode.modelNotFound
        }
        return false
    }

    // MARK: - The table

    static func refusal(
        status: Int?, detail: OpenAIChatWire.ErrorDetail?, body: String?, retryAfterSeconds: Double?
    ) -> LLMServerRefusal {
        let message = [detail?.message, body, status.map { "HTTP \($0)" }]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty } ?? "The server sent no reason."
        let code = detail?.code
        let type = detail?.type

        if code == OpenAIChatWire.ErrorCode.contextLengthExceeded {
            // Refused, never truncated — and never worth a resend: the same bytes cannot fit
            // the second time. The step loop's compaction arm runs on this before the gate.
            return LLMServerRefusal(
                status: status, message: message, type: type, code: code, disposition: .permanent,
                overflow: message.lowercased().hasPrefix(serverMemoryPrefix) ? .serverMemory : .contextWindow)
        }

        return LLMServerRefusal(
            status: status, message: message, type: type, code: code,
            disposition: disposition(status: status, type: type, code: code, retryAfterSeconds: retryAfterSeconds))
    }

    private static func disposition(
        status: Int?, type: String?, code: String?, retryAfterSeconds: Double?
    ) -> LLMServerRefusal.Disposition {
        if code == Code.engineFailed || (code == Code.requestTimeout && status != 408) {
            return .permanent
        }
        guard let status else {
            // A frame. `server_error` is the 5xx class and transient; `invalid_request_error`
            // is the request itself. A frame with no type gets the benefit of the doubt, as an
            // untyped provider error always has (`LLMRetryPolicy`).
            return type == OpenAIChatWire.ErrorType.invalidRequest ? .permanent : .retry(afterSeconds: nil)
        }
        switch status {
        case 408:
            // The UPLOAD stalled — transport, not the request.
            return .retry(afterSeconds: nil)
        case 503, 529:
            // Overload, a memory wait, an engine restarting, the server stopping: each one
            // carries the wait the server wants (1…59 s).
            return .retry(afterSeconds: retryAfterSeconds)
        case 400..<500:
            // The request itself: an invalid field, a tool schema, a refused Host, a body too
            // large, a quarantined request. Deterministic — and there is no poisoned response
            // chain to recover from here, which is the only reason another provider's bare 400
            // is retried.
            return .permanent
        default:
            return .retry(afterSeconds: nil)
        }
    }

    // MARK: - Decoding

    /// The envelope's `error` member, or nil when the body is not one (a proxy's HTML page, a
    /// truncated line). A body that does not decode still becomes a refusal — its text is the
    /// message, and its status decides the verdict.
    static func detail(fromBody body: String?) -> OpenAIChatWire.ErrorDetail? {
        guard let body, !body.isEmpty else { return nil }
        return (try? JSONCoderFactory.makeWireDecoder().decode(
            OpenAIChatWire.ErrorEnvelope.self, from: Data(body.utf8)))?.error
    }
}
