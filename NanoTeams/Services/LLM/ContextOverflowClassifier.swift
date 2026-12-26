import Foundation

/// Pure classifier for "the prompt didn't fit" errors — by a typed refusal's own field, or by
/// LM Studio's and Ollama's wording. Read by the step loop (compaction, the retry gate, the
/// failure text) and by `WorkFolderContextService`, which retries once with a smaller prompt.
///
/// The verbatim message observed in production (folder CastleSurvivors) is:
/// *"The number of tokens to keep from the initial prompt is greater than the
/// context length. Try to load the model with a larger context length, or
/// provide a shorter input"*. It arrives either mid-stream as an SSE `error`
/// event (`LLMClientError.providerError`) or, if the server rejects before the
/// stream opens, as a non-2xx body (`LLMClientError.badHTTPStatus`).
nonisolated enum ContextOverflowClassifier {

    /// A strong, unambiguous signature — the exact LM Studio phrasing.
    private static let strongSignature = "context overflow"

    /// A weaker signal ("context length") that we only trust when paired with
    /// one of these qualifiers, so unrelated errors mentioning "context"
    /// (e.g. "context deadline exceeded") are NOT misclassified.
    private static let contextLengthMarker = "context length"
    private static let qualifiers = [
        "greater than",
        "exceed",
        "larger",
        "shorter input",
        "tokens to keep",
    ]

    static func isContextOverflow(_ error: Error) -> Bool {
        // A typed refusal says so itself: its client read the server's `code` where the
        // envelope was decoded (`LLMServerRefusal.overflow`). Wording is the fallback for the
        // servers that send only a sentence — and is still tried here, so a typed server that
        // one day reuses another's phrase under a code this app has not learned is caught too.
        if case LLMClientError.serverRefused(let refusal) = error, refusal.overflow != nil {
            return true
        }
        guard let message = extractMessage(error) else { return false }
        return matches(message)
    }

    /// Which limit a TYPED refusal named, when the failure is one. Nil for every other overflow,
    /// which is recognised by its wording and says nothing about which limit — and for anything
    /// that is not an overflow at all.
    ///
    /// Read by every consumer that has to say WHY a prompt did not fit, not only whether: the
    /// two limits take different remedies (`LLMServerRefusal.Overflow`), and a consumer that
    /// asked only `isContextOverflow` told a person whose server ran out of memory to raise the
    /// context — the work-folder summary did, until 2026-11-30.
    static func typedOverflow(of error: Error) -> LLMServerRefusal.Overflow? {
        guard case LLMClientError.serverRefused(let refusal) = error else { return nil }
        return refusal.overflow
    }

    /// Exposed for direct message testing (the SSE/HTTP text arrives here).
    static func matches(_ rawMessage: String) -> Bool {
        matchesSignature(
            rawMessage,
            strongSignature: strongSignature,
            marker: contextLengthMarker,
            qualifiers: qualifiers)
    }

    static func matchesSignature(
        _ rawMessage: String,
        strongSignature: String,
        marker: String,
        qualifiers: [String]
    ) -> Bool {
        let message = rawMessage.lowercased()
        if message.contains(strongSignature) { return true }
        guard message.contains(marker) else { return false }
        return qualifiers.contains { message.contains($0) }
    }

    private static func extractMessage(_ error: Error) -> String? {
        switch error {
        case let LLMClientError.providerError(message):
            return message
        case let LLMClientError.badHTTPStatus(_, body):
            return body
        case let LLMClientError.serverRefused(refusal):
            return refusal.message
        default:
            return nil
        }
    }
}
