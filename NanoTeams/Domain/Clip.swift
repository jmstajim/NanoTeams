import Foundation

// MARK: - Clip

/// A clipped text snippet with a stable identity.
///
/// ## Why the identity is a stored property and not a computed one
///
/// Clips are rendered in `ForEach` and deleted positionally. Every identity derivable
/// from the CONTENT fails one of the two jobs an id has to do: `\.offset` is the
/// position, so deleting index 0 renumbers every survivor and the wrong row animates
/// out; `text` collides whenever the user clips the same snippet twice; and
/// `hashValue` is randomized per process, so it is not even stable across a relaunch
/// (CLAUDE.md #22/#23). The only thing that survives an insert, a delete and a
/// reorder is an id assigned once, at insertion, and carried in the data.
///
/// ## Two ways in, on purpose
///
/// `init(text:)` mints a fresh id and is for the MUTABLE, persisted path — the
/// composer's clip list, `NTMSTask.clippedTexts`. `derived(text:ordinal:seed:)` is
/// for the READ-ONLY path, where clips are re-parsed out of a message body on every
/// feed rebuild and there is no insertion event to hang an id on. A minted id there
/// would be worse than `\.offset`, not better: a new UUID per rebuild churns identity
/// on every event, where the offset at least stayed put. The derived form hashes
/// (seed, ordinal, text) so the same message yields the same ids forever, and two
/// identical clips in one message stay distinct.
///
/// The `text` is carried VERBATIM. It is not always prose: `SkillsPickerButton`
/// appends `SkillClip.encoded()` sentinel strings — a zero-width-space header plus a
/// body — into the same list, and `SkillClip.parse` / `ClipCellPresentation` branch on
/// exactly those bytes. Trimming or normalizing here would silently un-skill a clip.
nonisolated struct Clip: Identifiable, Codable, Hashable, Sendable {

    let id: UUID
    var text: String

    /// A clip the user just added. Fresh identity, carried from here on.
    init(text: String) {
        self.id = UUID()
        self.text = text
    }

    init(id: UUID, text: String) {
        self.id = id
        self.text = text
    }

    /// A clip re-derived from immutable content, with an id that is a pure function of
    /// its inputs — so the same message rebuilds to the same identities.
    ///
    /// `seed` should name the thing the clip was parsed out of (a message id, a step
    /// id). `ordinal` disambiguates two identical clips inside one seed, which is the
    /// case a content-only id gets wrong.
    static func derived(text: String, ordinal: Int, seed: String) -> Clip {
        Clip(id: deterministicID(for: "\(seed)\u{1}\(ordinal)\u{1}\(text)"), text: text)
    }

    /// A UUID that is a pure function of `input`.
    ///
    /// FNV-1a over UTF-8, run twice with different offset bases to fill 16 bytes.
    /// Deliberately not `hashValue`: Swift seeds that per process, which is the exact
    /// property #22 names. Deliberately not CryptoKit either — this is an identity for
    /// a view diff, not a security boundary, and keeping `Domain/` on Foundation alone
    /// is a house rule.
    private static func deterministicID(for input: String) -> UUID {
        var bytes = [UInt8]()
        for base in [UInt64(0xcbf2_9ce4_8422_2325), UInt64(0x9dc5_bb1a_1f4f_2e17)] {
            var hash = base
            for byte in Array(input.utf8) {
                hash ^= UInt64(byte)
                hash = hash &* 0x0000_0100_0000_01B3
            }
            for shift in stride(from: 56, through: 0, by: -8) {
                bytes.append(UInt8(truncatingIfNeeded: hash >> UInt64(shift)))
            }
        }
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3],
                           bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11],
                           bytes[12], bytes[13], bytes[14], bytes[15]))
    }
}

nonisolated extension Array where Element == Clip {

    /// The clip texts, in order — what the prompt builder, the conversation-log
    /// renderer and every other wire-facing consumer actually want. Identity stops at
    /// the view layer on purpose: nothing downstream of the UI has any use for it, and
    /// widening the wire types would have made this a 339-site change instead of a
    /// model one.
    var texts: [String] { map(\.text) }

    /// Wraps plain strings, minting identities. The entry point for legacy decode and
    /// for callers that genuinely have only text.
    static func minting(_ texts: [String]) -> [Clip] { texts.map { Clip(text: $0) } }
}

// MARK: - Source Context

/// Metadata about the source location of a clipboard capture from a code editor.
nonisolated struct SourceContext {
    let filePath: String
    let lineStart: Int?
    let lineEnd: Int?

    /// Derived, not stored — pure string manipulation with no filesystem semantics.
    var fileName: String { (filePath as NSString).lastPathComponent }

    /// Zero-width space sentinel prevents false positives on user code containing `// Source: `.
    private static let headerPrefix = "\u{200B}// Source: "

    /// Splits an enriched clip back into its `// Source: path:start-end` label and its body.
    /// Returns nil if the text doesn't start with the sentinel header, or has no body.
    static func parse(_ text: String) -> (source: String, body: String)? {
        guard text.hasPrefix(headerPrefix) else { return nil }
        guard let newlineIndex = text.firstIndex(where: \.isNewline) else { return nil }
        let sourceStart = text.utf8.index(text.startIndex, offsetBy: headerPrefix.utf8.count)
        let source = String(text[sourceStart..<newlineIndex])
        let body = String(text[text.index(after: newlineIndex)...])
        guard !body.isEmpty else { return nil }
        return (source: source, body: body)
    }
}

nonisolated extension Clip {
    /// Renders staged clip strings into prompt sections. Skill clips (`SkillClip`) become
    /// `## Skill: <name>` sections first, then plain / `SourceContext`-enriched clips become
    /// `## Clipped Text` sections. Single source of truth shared by `AnswerTextBuilder.build`
    /// and `NTMSTask.effectiveSupervisorBrief`.
    static func sections(from clips: [String]) -> [String] {
        var skillSections: [String] = []
        var textClips: [(source: String?, body: String)] = []
        // Both sentinels are a zero-width space, and `.whitespacesAndNewlines` removes U+200B on
        // macOS 26 — parse on the raw string before trimming only the body.
        for raw in clips {
            classifyClip(raw, into: &skillSections, textClips: &textClips)
        }
        guard !skillSections.isEmpty || !textClips.isEmpty else { return [] }
        let clipTextSections = textClips.enumerated().map { index, clip in
            formatTextClipSection(index: index, total: textClips.count, clip: clip)
        }
        return skillSections + clipTextSections
    }

    private static func classifyClip(
        _ raw: String,
        into skillSections: inout [String],
        textClips: inout [(source: String?, body: String)]
    ) {
        if let skill = SkillClip.parse(raw) {
            let body = skill.body.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !body.isEmpty else { return }
            skillSections.append(
                SkillConstants.promptHeader(name: skill.name) + "\n"
                    + SkillConstants.nestedBody(body, under: SkillConstants.promptHeaderLevel))
            return
        }
        if let parsed = SourceContext.parse(raw) {
            let body = parsed.body.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !body.isEmpty else { return }
            textClips.append((parsed.source, body))
            return
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        textClips.append((nil, trimmed))
    }

    private static func formatTextClipSection(
        index: Int,
        total: Int,
        clip: (source: String?, body: String)
    ) -> String {
        let header: String
        if let source = clip.source {
            header = total == 1
                ? "## Clipped Text — \(source)"
                : "## Clipped Text — \(index + 1) of \(total), \(source)"
        } else {
            header = total == 1
                ? "## Clipped Text"
                : "## Clipped Text — \(index + 1) of \(total)"
        }
        return header + "\n"
            + SkillConstants.nestedBody(clip.body, under: SkillConstants.promptHeaderLevel)
    }
}
