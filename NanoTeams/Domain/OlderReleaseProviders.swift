import Foundation

/// The LLM providers NanoTeams 2.0.0 can decode — the one list that decides where a stored setting
/// naming a provider goes (DEBTS Q-20, 2026-11-30).
///
/// 2.0.0 is the last release before Splash. It reads the provider slots from fixed keys and files
/// and has no way to keep a value it cannot decode: it decodes an unknown provider as its fallback
/// and keeps the address beside it (so its wire goes to a Splash server), and its next write of
/// the slot drops the unknown value for good. So a setting that names a provider outside this set
/// is stored where 2.0.0 never looks (`OlderReleaseSlotStorage`, the history store's own files,
/// the work folder's `teams.newer-providers.json`), and the place 2.0.0 reads keeps 2.0.0's own
/// last value.
///
/// FROZEN — a fact about a released binary, not about this build. A provider added later is
/// outside it too and needs no change here: it goes where Splash goes, and a build that does not
/// know it keeps it there unread (`LLMOverride.unreadable`, `StoreConfiguration.UnreadableProviderSlot`).
/// The set never grows. It retires as a whole when going back to 2.0.0 stops being protected —
/// and retiring is not deleting it: every side value has to be folded into the place 2.0.0 reads
/// once, and the side keys and files purged (CLAUDE.md "Retiring one is not the reverse").
/// TODO(2027-Q2): decide whether a downgrade to 2.0.0 is still protected; retire the split or move this date with the reason in DEBTS.md §1.
nonisolated enum OlderReleaseProviders {

    static let decodable: Set<LLMProvider> = [.lmStudio, .ollama]

    /// The provider 2.0.0 runs its global slot on when the slot stores none, or one it does not
    /// decode — `52e4397a:NanoTeams/Services/Store/StoreConfiguration.swift:1083-1085`
    /// (`?? .lmStudio`). 2.0.0 writes that key only when the person picks a provider or resets
    /// (`:71-73`, `:1419`), so a slot 2.0.0 has run on with its picker untouched stores no
    /// provider at all — its most common state.
    static let globalSlotFallback: LLMProvider = .lmStudio

    /// The provider 2.0.0 runs its global slot on, given the provider key as stored.
    static func globalSlotProvider(storedRawValue rawValue: String?) -> LLMProvider {
        guard let rawValue, let provider = LLMProvider(rawValue: rawValue), decodable.contains(provider) else {
            return globalSlotFallback
        }
        return provider
    }

    /// Whether 2.0.0 decodes `rawValue` as the provider it names. `nil` — no provider stored, the
    /// slot inherits one — is decodable; a value this build does not know is not, since 2.0.0
    /// knows only a subset of what this build knows.
    static func decodes(providerRawValue rawValue: String?) -> Bool {
        guard let rawValue else { return true }
        return LLMProvider(rawValue: rawValue).map(decodable.contains) ?? false
    }
}
