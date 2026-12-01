import Foundation

/// The one calm line a settings surface shows while the slot it edits holds a setting a NEWER
/// build of NanoTeams wrote with a provider this build does not know (DEBTS D-B41).
///
/// Storage keeps such a setting whole and runs the slot on its fallback
/// (`StoreConfiguration.unreadableGlobalSlot` / `.unreadableVisionSlot` /
/// `.unreadableBenchmarkTarget`, `LLMOverride.unreadable`), and the person's first change writes
/// the slot from what this build runs on — by design: the change is their decision. What was
/// missing is telling them BEFORE they make it, since the screen otherwise shows only the
/// fallback (LM Studio where a newer build had another provider, an empty role override) and
/// gives no sign that anything else is stored.
///
/// One text for every surface, decided here so the six of them cannot word it six ways.
nonisolated enum UnreadableSettingNotice {

    /// The line for a slot holding a setting stored with provider `keptProvider`, or `nil`: when
    /// nothing is kept, and when the stored provider is one this build DOES know — a value that
    /// failed to decode for another reason is damage, not a newer build's setting, and this line
    /// would misdescribe it.
    static func text(keptProvider: String?) -> String? {
        guard let keptProvider, LLMProvider(rawValue: keptProvider) == nil else { return nil }
        let name = keptProvider.trimmingCharacters(in: .whitespacesAndNewlines)
        // Named only when it reads as a provider's identifier: a value of another shape was not
        // written by a build (a hand edit), and quoting it would turn the one line into its text.
        let isIdentifier = (1...Self.maxNamedLength).contains(name.count)
            && name.unicodeScalars.allSatisfy { Self.identifierScalars.contains($0) }
        let provider = isIdentifier
            ? "'\(name)', a provider this version does not know"
            : "a provider this version does not know"
        return "A newer version of NanoTeams saved this setting for \(provider). "
            + "This version keeps it but does not use it; any change here replaces it."
    }

    private static let maxNamedLength = 32
    private static let identifierScalars = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.-")
}
