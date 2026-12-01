import Foundation

/// The row a model field shows when its server CHOSE another model — "Splash serves 'Y' now" with
/// one action beside it — or nothing.
///
/// The model switch is strict: the configured name is always sent, and a name the server does not
/// serve fails the request (`ModelNotServed`). Nothing here follows the server on its own; the row
/// is how the person learns of the switch BEFORE a step fails on it, and the action writes the
/// served name into the one slot the row sits under.
nonisolated enum ServedModelMismatch {

    struct Notice: Equatable, Sendable {
        /// The sentence before the quoted name — "Splash serves " — and after it — " now.".
        /// Apart so the row can set the name off from the words around it.
        let lead: String
        let tail: String
        /// The name the action writes — `ServedModel.suggestedName`.
        let suggestedModel: String

        /// What the person reads: the sentence, naming the served model once.
        var message: String { "\(lead)'\(suggestedModel)'\(tail)" }

        /// A short fixed label, not "Use <name>": real names run to ~40–70 characters
        /// (`unsloth/Qwen3.6-35B-A3B-GGUF:UD-Q4_K_M`), and a pill repeating the whole name beside
        /// the sentence that already names it squeezed the sentence to four lines in the Settings
        /// card (rendered 2026-11-30). "This model" is the one the sentence names.
        var actionTitle: String { "Use this model" }

        /// What the action writes, and where — the tooltip, where the full name fits.
        var actionHelp: String { "Set the model field above to '\(suggestedModel)'." }

        /// The action's whole effect: the slot's model name becomes the served one. Nothing else
        /// is written — not the address, not the provider, not another slot.
        func apply(to modelName: inout String) {
            modelName = suggestedModel
        }
    }

    /// The notice for a slot configured with `configuredModel` on a `provider` server that, by the
    /// monitor's last reading, serves `served` — or `nil`:
    ///
    /// - for a provider whose request names the model (the server loads what it is asked for),
    ///   whatever the listing says;
    /// - when nothing is known about what the server serves (`served == nil` — unreachable, not
    ///   polled, not its own listing): a notice is never built from absence of data;
    /// - when the configured name is the served model's name or one of its aliases.
    ///
    /// Otherwise one of two sentences, by whether a name was configured at all, naming the served
    /// model's own name (`ServedModel.suggestedName` holds the tie rule for several).
    static func notice(
        provider: LLMProvider, configuredModel: String, served: ServedModel?
    ) -> Notice? {
        guard provider.modelChosenByServer, let served, !served.answers(to: configuredModel)
        else { return nil }
        let name = served.suggestedName
        let isBlank = configuredModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return isBlank
            ? Notice(lead: "No model is selected. \(provider.displayName) serves ", tail: ".", suggestedModel: name)
            : Notice(lead: "\(provider.displayName) serves ", tail: " now.", suggestedModel: name)
    }

    /// Which reading of a server's served model a field's row takes.
    ///
    /// The status monitor's, and only its, for the server the monitor POLLS — `nil` there means
    /// the server went silent or answered as something else, and a silent server says nothing
    /// about what it serves. The catalog's — the reading the field asked for when it appeared,
    /// on an address commit and on Refresh — for every other server, which nobody polls.
    ///
    /// Until 2026-11-30 the row took `monitor ?? catalog` for every server, so once the polled
    /// server went silent its row fell back to an older catalog reading of the same address and
    /// offered a model the server no longer served — while the pill beside it said offline.
    static func reading(
        monitorPolls: Bool, monitor: ServedModel?, catalog: ServedModel?
    ) -> ServedModel? {
        monitorPolls ? monitor : catalog
    }
}
