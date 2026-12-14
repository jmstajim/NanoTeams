import Foundation

// MARK: - LLMServerRefusal

/// A request the server answered with a TYPED refusal — an OpenAI-shaped
/// `{"error":{"message","type","code"}}` — read once, by the client of the server that sent it.
///
/// It exists because the two things the step loop asks of a failure — "will a resend change the
/// answer?" and "is this the prompt not fitting?" — were being answered from an HTTP status and
/// a substring of the body, and a server with a typed vocabulary breaks both. Splash answers a
/// prompt that does not fit with `400 context_length_exceeded` in words `ContextOverflowClassifier`
/// did not know, and `LLMRetryPolicy` treated every 400 as a poisoned chain worth retrying,
/// without bound. Worse, after its first keep-alive (2 s) the response is already open with 200,
/// so a later refusal arrives as a `data:` frame with no status at all (CLAUDE.md #410).
///
/// So the verdicts are FIELDS, set where the envelope is decoded, by the one type that knows
/// what its server means by each code (`SplashErrorMapper`). `LLMRetryPolicy` and
/// `ContextOverflowClassifier` read them and know no server.
nonisolated struct LLMServerRefusal: Equatable, Sendable {

    /// Whether sending the same request again can change the answer.
    enum Disposition: Equatable, Sendable {
        /// The server will say the same thing to the same bytes.
        case permanent
        /// Transient. `afterSeconds` is the server's own `Retry-After`, when it sent one.
        case retry(afterSeconds: Double?)
    }

    /// Which limit a prompt that did not fit ran into. The two need different remedies, and
    /// the server's own source is emphatic that they are not interchangeable.
    enum Overflow: Equatable, Sendable {
        /// Longer than the context the server is serving.
        case contextWindow
        /// Fits the context, but not the memory the server holds for one request right now.
        /// Its sentence already names the remedy; a bigger context is not it.
        case serverMemory
    }

    /// The HTTP status, or nil when the refusal arrived as a frame on an already-open 200.
    var status: Int?
    /// The server's sentence, verbatim.
    var message: String
    var type: String?
    var code: String?
    var disposition: Disposition
    var overflow: Overflow?

    init(
        status: Int?, message: String, type: String? = nil, code: String? = nil,
        disposition: Disposition, overflow: Overflow? = nil
    ) {
        self.status = status
        self.message = message
        self.type = type
        self.code = code
        self.disposition = disposition
        self.overflow = overflow
    }

    /// What the person reads: the server's sentence, with enough around it to say which request
    /// failed and how. No Settings pane is named — this type does not know which slot the
    /// request was configured in.
    var userDescription: String {
        let label = [status.map { "HTTP \($0)" }, code].compactMap { $0 }.joined(separator: ", ")
        let lead = status == nil
            ? "The LLM server ended the response with an error"
            : "The LLM server refused the request"
        return label.isEmpty ? "\(lead): \(message)" : "\(lead) (\(label)): \(message)"
    }

    /// What a MODEL reads when this failure lands in its conversation (a consultation, a judge
    /// call, `analyze_image`): which class of refusal it was, and whether trying again is worth
    /// a turn — in this app's sentences only.
    ///
    /// The server's own sentence never reaches a model. It is written for whoever started the
    /// server, and measured on Splash 1.7.4 it says so: a refused Host answers «Host
    /// example.invalid is not allowed; restart the server with --allowed-host example.invalid
    /// to accept it» — the request's address, and an operator instruction a role holding `bash`
    /// could try to carry out. Until 2026-11-30 this forwarded it verbatim, under a comment
    /// claiming it "names nothing private", and glued the verdict onto a sentence that carries
    /// no closing period («…not found This will not succeed on retry.»). The person still reads
    /// it whole (`userDescription`).
    /// runtime-prompt
    var modelFacingDescription: String {
        switch overflow {
        case .contextWindow?:
            return "The request is longer than the context window the LLM server serves. "
                + "This will not succeed on retry."
        case .serverMemory?:
            return "The request does not fit in the memory the LLM server holds for one request. "
                + "This will not succeed on retry."
        case nil:
            break
        }
        let label = modelFacingCode.map { " (\($0))" } ?? ""
        switch disposition {
        case .permanent:
            return "The LLM server refused this request\(label). This will not succeed on retry."
        case .retry:
            return "The LLM server could not answer this request right now\(label). A later attempt may succeed."
        }
    }

    /// The `code`, when it is an identifier (`engine_failed`, `forbidden`) — the server's
    /// vocabulary, which a model can repeat to whoever asks it. A code that is a sentence, or
    /// carries an address, is the server's text like its message, and is not quoted.
    private var modelFacingCode: String? {
        guard let code, (1...64).contains(code.count),
              code.unicodeScalars.allSatisfy({ Self.identifierScalars.contains($0) })
        else { return nil }
        return code
    }

    private static let identifierScalars = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.-")
}

// MARK: - ModelNotServed

/// The server was reached and does not serve the model the request names.
///
/// A type of its own rather than a `LLMServerRefusal` because it carries what the server serves
/// INSTEAD. On a provider whose model is chosen by the server (`LLMProvider.modelChosenByServer` —
/// Splash serves one model per process and changes it by restarting), runtime callers auto-select
/// the served model up front, so this surfaces on a mid-step restart (`404 model_not_found`), a
/// blank name whose listing could not be read, or a stale planned benchmark target.
nonisolated struct ModelNotServed: Equatable, Sendable {
    var provider: LLMProvider
    var baseURLString: String
    /// The configured name. Blank when no model was selected at all — auto-resolved when the
    /// listing can be read, and refused otherwise (or on planned benchmarks) so no request runs
    /// under an empty label.
    var requested: String
    /// What the server lists now. `nil` when the listing could not be read — distinct from
    /// `[]`, a server that answered and lists nothing.
    var served: [String]?

    /// No model was selected at all, so nothing was sent.
    var requestedIsBlank: Bool {
        requested.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var servedList: String? {
        guard let served, !served.isEmpty else { return nil }
        return served.map { "'\($0)'" }.joined(separator: ", ")
    }

    /// What the person reads. The remedy that names a Settings pane is added by the surface
    /// that knows which slot the request came from (`remedy(slot:)`).
    var userDescription: String {
        let server = "\(provider.displayName) at \(baseURLString)"
        if requestedIsBlank {
            if let servedList { return "No model is selected for \(server). It serves \(servedList) now." }
            return "No model is selected for \(server)."
        }
        if let servedList {
            return "\(server) does not serve '\(requested)'. It serves \(servedList) now."
        }
        if served == nil {
            return "\(server) does not serve '\(requested)', and its model list could not be read."
        }
        return "\(server) does not serve '\(requested)', and lists no model."
    }

    /// Where the failing request's model was configured.
    enum Slot: Equatable, Sendable {
        /// Settings → LLM.
        case global
        /// A role's own LLM override.
        case roleOverride
    }

    /// The one-sentence remedy for a person, naming the place this slot is edited.
    func remedy(slot: Slot) -> String {
        let place: String
        switch slot {
        case .global: place = "Settings → LLM"
        case .roleOverride: place = "the role's LLM tab"
        }
        guard let first = served?.first else {
            return "Check the server, then select a model in \(place)."
        }
        if requestedIsBlank { return "Select '\(first)' in \(place)." }
        return "Select '\(first)' in \(place), or restart \(provider.displayName) with '\(requested)'."
    }

    /// The whole text a person reads when a request configured in `slot` meets this — what the
    /// server serves, then where to change it. What a step's failure records.
    func userDescription(slot: Slot) -> String {
        userDescription + " " + remedy(slot: slot)
    }

    /// What a MODEL reads. It can neither open a Settings pane nor restart a server.
    /// runtime-prompt
    var modelFacingDescription: String {
        "The LLM server does not serve the model this request was configured for. "
            + "Only the supervisor can change that; this will not succeed on retry."
    }
}
