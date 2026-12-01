import Foundation

/// One provider's server as the sweep screen sees it: where it was looked for, what it answered,
/// and whether the user wants it touched.
///
/// There is exactly one row per `LLMProvider`, always — including a provider the app has never
/// been pointed at, which is listed at its usual address as a PROPOSAL the person confirms
/// before anything is sent there (`AddressStanding`). A provider absent from the list could never
/// be found; a proposal on screen costs one press.
nonisolated struct BenchmarkSweepServer: Identifiable, Equatable, Sendable {

    /// One row per provider, so the id is the provider. The endpoint is editable and must not be
    /// part of the identity — retyping an address would otherwise destroy and recreate the row
    /// mid-edit, taking its scan result with it.
    var id: String { provider.rawValue }

    var provider: LLMProvider
    /// Where to look. Seeded from what the app knows and, failing that, from the provider's
    /// documented default — shown in an editable field, and never asked until it is NAMED
    /// (`standing`).
    var baseURLString: String
    /// Whether this provider takes part. Untoggling means it literally, on both counts: none of
    /// its models are measured, AND nothing on it is unloaded.
    var isIncluded: Bool = true
    /// Whether a setting names `baseURLString` — the one condition under which this row may be
    /// asked anything (rule #411).
    var standing: AddressStanding = .named

    /// Where `baseURLString` came from, as far as the app's settings are concerned.
    ///
    /// Stored, not inferred: the row is built knowing which it is, and a typed address is known
    /// to be typed. Comparing the address with `defaultBaseURL` at scan time would call a person's
    /// own server at the default address a proposal, and a proposal retyped away from the
    /// default a choice.
    nonisolated enum AddressStanding: Equatable, Sendable {
        /// A setting holds it: what the app knows for this provider, or an address the person
        /// confirmed on this screen (`StoreConfiguration.confirmLLMEndpoint`, which persists
        /// it). Scanned, measured, and — once it has answered — cleared.
        case named
        /// The provider's documented default, which nothing names. On screen with "Use this
        /// address", and never dialled until the person confirms it: until 2026-11-30 the
        /// screen's appearance scanned it, so opening the tab sent a request to — and reserved
        /// the port of — a server nobody configured.
        case proposed
        /// Typed on this screen and not confirmed yet. The same rule as a proposal: a typed
        /// address is a draft, and the field writes on every keystroke.
        case typed
    }

    /// The row may be asked what it has, measured and cleared: it is switched on and its
    /// address is named.
    var takesPart: Bool { isIncluded && standing == .named }

    /// What the last scan got back. `nil` = never scanned.
    var outcome: BenchmarkDiscoveryOutcome?

    var server: BenchmarkServer {
        BenchmarkServer(provider: provider, baseURLString: baseURLString)
    }

    /// Models this server offered, empty when it has not been scanned or did not answer.
    var models: [String] {
        if case .answered(let models) = outcome { return models }
        return []
    }

    /// The server ANSWERED a read this session, so the app may write to it — the one condition
    /// under which an unload command is allowed to leave the process.
    ///
    /// Deliberately true for a server that answered with an EMPTY list. That is not a degenerate
    /// case: `fetchModels` filters out embedding-only models on both providers, so a server whose
    /// only resident model is an embedder answers `[]` while holding real memory. Deriving this
    /// from "has at least one model to measure" would silently exempt exactly the server most
    /// likely to be poisoning the numbers.
    var isVerified: Bool {
        if case .answered = outcome { return takesPart }
        return false
    }
}

