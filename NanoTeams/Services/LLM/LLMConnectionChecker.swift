import Foundation

/// Outcome of probing an LLM server. Distinguishes the various
/// connection-level failure modes so the UI can give an actionable hint
/// ("hostname not found" vs. "connection refused" vs. "timed out") instead of
/// the historical generic "could not reach server".
nonisolated enum LLMProbeOutcome: Equatable {
    /// A 2xx from this provider's own server, with what its body says about the model the server
    /// CHOSE (`LLMProvider.servedModel(fromProbeBody:)`) — `nil` on a provider whose request names
    /// the model, so the probe that judged reachability is also the one that states the served
    /// model, with no second request.
    case http(Int, served: ServedModel?)
    /// A non-2xx, read by the provider's own rules (`LLMProvider.probeFailure`) — what the
    /// person is told, and whether it is a credential, is that reading's, never the status's.
    case refused(status: Int, LLMClientError)
    /// A 2xx whose body is not the configured provider's answer
    /// (`LLMProvider.isOwnReachabilityAnswer`) — another server on that address. Not an
    /// HTTP failure, so it carries no status: the request did reach a server, just not one
    /// this slot can talk to.
    case foreignServer
    case dnsLookupFailed
    case connectionRefused
    case timedOut
    case offline
    case otherTransport(String)
    case invalidURL

    var statusCode: Int? {
        switch self {
        case .http(let code, _), .refused(let code, _): code
        case .foreignServer, .dnsLookupFailed, .connectionRefused, .timedOut, .offline,
             .otherTransport, .invalidURL:
            nil
        }
    }
}

/// Checks LLM server reachability, on each provider's own probe path. Extracted from views to
/// eliminate duplicated HTTP logic.
nonisolated enum LLMConnectionChecker {

    struct ConnectionResult {
        let isReachable: Bool
        let message: String
        /// Raw HTTP status when the request reached the server. `nil` for
        /// connection-level failures (DNS, connect refused, timeout). Lets the
        /// settings UI show "Authentication required" specifically for 401
        /// instead of generic "Server returned error".
        let statusCode: Int?
        /// What the reachable server's body says it serves, on a provider whose server CHOOSES its
        /// model (`LLMProbeOutcome.http(_, served:)`) — `nil` otherwise. Carried so Test
        /// Connection hands the status monitor the reading it just made
        /// (`LLMStatusMonitor.noteServed`) and auto-selects the served model immediately instead
        /// of waiting for the next poll.
        var served: ServedModel? = nil
    }

    /// Probes the server, returning a typed outcome the caller can map to a
    /// user-facing message. Replaces the older `Int?` API which collapsed
    /// every transport error into "nil" and gave users no way to tell DNS
    /// failure from a closed port.
    ///
    /// `bearerToken` lets the UI Test-Connection button send the value the user
    /// just typed into the SecureField (not yet committed to Keychain). When
    /// `nil`, the resolver consults Keychain.
    static func probeOutcome(
        baseURL: String,
        provider: LLMProvider = .lmStudio,
        bearerToken: String? = nil,
        timeout: TimeInterval = 5.0,
        session: any NetworkSession = URLSession.shared,
        resolver: any LLMTokenResolver = DefaultLLMTokenResolver()
    ) async -> LLMProbeOutcome {
        guard let url = URL(string: baseURL)?
            .appendingPathComponent(provider.reachabilityProbePath) else { return .invalidURL }
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        if let bearerToken {
            request.applyLLMServerBearer(literal: bearerToken)
        } else {
            request.applyLLMServerBearer(baseURL: baseURL, resolver: resolver)
        }
        do {
            let (body, response) = try await session.sessionData(for: request)
            guard let http = response as? HTTPURLResponse else {
                return .otherTransport("non-HTTP response")
            }
            guard (200...299).contains(http.statusCode) else {
                return .refused(
                    status: http.statusCode,
                    provider.probeFailure(status: http.statusCode, body: String(data: body, encoding: .utf8)))
            }
            if !provider.isOwnReachabilityAnswer(body) {
                return .foreignServer
            }
            return .http(http.statusCode, served: provider.servedModel(fromProbeBody: body))
        } catch let urlError as URLError {
            return classifyURLError(urlError)
        } catch {
            return .otherTransport(error.localizedDescription)
        }
    }

    private static func classifyURLError(_ urlError: URLError) -> LLMProbeOutcome {
        switch urlError.code {
        case .cannotFindHost, .dnsLookupFailed:
            return .dnsLookupFailed
        case .cannotConnectToHost:
            return .connectionRefused
        case .timedOut:
            return .timedOut
        case .notConnectedToInternet:
            return .offline
        default:
            return .otherTransport(urlError.localizedDescription)
        }
    }

    /// Back-compat wrapper: returns the HTTP status code if the server
    /// responded, or `nil` for any non-HTTP outcome.
    static func probe(
        baseURL: String,
        provider: LLMProvider = .lmStudio,
        bearerToken: String? = nil,
        timeout: TimeInterval = 5.0,
        session: any NetworkSession = URLSession.shared,
        resolver: any LLMTokenResolver = DefaultLLMTokenResolver()
    ) async -> Int? {
        await probeOutcome(
            baseURL: baseURL, provider: provider, bearerToken: bearerToken,
            timeout: timeout, session: session, resolver: resolver
        ).statusCode
    }

    /// Returns `true` if the server at `baseURL` responds with a 2xx status code.
    static func check(
        baseURL: String,
        provider: LLMProvider = .lmStudio,
        bearerToken: String? = nil,
        timeout: TimeInterval = 5.0,
        session: any NetworkSession = URLSession.shared,
        resolver: any LLMTokenResolver = DefaultLLMTokenResolver()
    ) async -> Bool {
        guard let status = await probe(
            baseURL: baseURL, provider: provider, bearerToken: bearerToken,
            timeout: timeout, session: session, resolver: resolver
        ) else { return false }
        return (200...299).contains(status)
    }

    /// Checks connection and returns a result with a user-facing message.
    static func checkWithMessage(
        baseURL: String,
        provider: LLMProvider = .lmStudio,
        bearerToken: String? = nil,
        session: any NetworkSession = URLSession.shared,
        resolver: any LLMTokenResolver = DefaultLLMTokenResolver()
    ) async -> ConnectionResult {
        let outcome = await probeOutcome(
            baseURL: baseURL, provider: provider, bearerToken: bearerToken,
            session: session, resolver: resolver
        )
        if case .http(let status, let served) = outcome {
            return ConnectionResult(
                isReachable: true,
                message: "Successfully connected to \(provider.displayName) server.",
                statusCode: status,
                served: served
            )
        }
        return failureConnectionResult(for: outcome, baseURL: baseURL, provider: provider)
    }

    private static func failureConnectionResult(
        for outcome: LLMProbeOutcome, baseURL: String, provider: LLMProvider
    ) -> ConnectionResult {
        switch outcome {
        case .http:
            return ConnectionResult(isReachable: true, message: "", statusCode: nil)
        case .refused(let status, let failure):
            return ConnectionResult(
                isReachable: false,
                message: Self.refusalMessage(failure, status: status),
                statusCode: status
            )
        case .foreignServer:
            return ConnectionResult(
                isReachable: false,
                message: provider.notThisServerMessage(baseURL: baseURL),
                statusCode: nil
            )
        default:
            return ConnectionResult(
                isReachable: false,
                message: transportFailureMessage(for: outcome, baseURL: baseURL, provider: provider),
                statusCode: nil
            )
        }
    }

    private static func transportFailureMessage(
        for outcome: LLMProbeOutcome, baseURL: String, provider: LLMProvider
    ) -> String {
        switch outcome {
        case .dnsLookupFailed:
            return "Hostname not found. Check the URL — `\(baseURL)` does not resolve."
        case .connectionRefused:
            return "Connection refused at \(baseURL). \(provider.displayName) is not listening on that port."
        case .timedOut:
            return "Server did not respond within 5s. Check that \(provider.displayName) is running and reachable."
        case .offline:
            return "Device is offline. Connect to a network and try again."
        case .otherTransport(let detail):
            return "Could not reach \(provider.displayName) at \(baseURL): \(detail)"
        case .invalidURL:
            return "Server address is not a valid URL: `\(baseURL)`."
        case .http, .refused, .foreignServer:
            return ""
        }
    }

    /// The person-facing text of a refused probe. An HTTP failure in the status-only shape
    /// keeps the probe's own wording — the token prompt for a credential, the status otherwise
    /// (the body is not shown: a probe's is a route listing or a page, not a reason). A typed
    /// refusal says what the server said, which on Splash names the fix.
    private static func refusalMessage(_ failure: LLMClientError, status: Int) -> String {
        if case .badHTTPStatus = failure {
            return LLMAuthErrorClassifier.message(forStatus: status, body: nil)
        }
        return failure.errorDescription ?? LLMAuthErrorClassifier.message(forStatus: status, body: nil)
    }

}
