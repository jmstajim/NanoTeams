import Foundation

// Attachment/clip stripping, artifact-content loading, and ask_supervisor
// question parsing. Pure static string helpers split out of ActivityFeedBuilder.
nonisolated extension ActivityFeedBuilder {

    /// Strips the `## Attached Files` section from an answer string.
    /// Returns the cleaned text (nil if empty after stripping) and extracted file paths.
    /// All header patterns are line-anchored — bare phrases inside body text don't trigger.
    static func stripAttachedFiles(from text: String) -> (text: String?, paths: [String], clippedTexts: [String]) {
        let attachedSection = extractAttachedFilePaths(from: text)
        let withoutEmbedded = stripEmbeddedFileSection(from: attachedSection.remaining)
        let clipSection = extractClippedSections(from: withoutEmbedded)
        let skillSection = extractSkillSections(from: clipSection.remaining)
        let trimmed = skillSection.remaining.trimmingCharacters(in: .whitespacesAndNewlines)
        return (trimmed.isEmpty ? nil : trimmed, attachedSection.paths, clipSection.clips + skillSection.clips)
    }

    private static func matches(pattern: String, in text: String) -> (nsText: NSString, matches: [NSTextCheckingResult]) {
        let nsText = text as NSString
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.anchorsMatchLines]) else {
            return (nsText, [])
        }
        let found = regex.matches(in: text, range: NSRange(location: 0, length: nsText.length))
        return (nsText, found)
    }

    private static func extractAttachedFilePaths(from text: String) -> (remaining: String, paths: [String]) {
        let scanned = matches(pattern: "^## Attached Files$", in: text)
        guard let firstMatch = scanned.matches.first else { return (text, []) }
        let after = scanned.nsText.substring(from: firstMatch.range.upperBound)
        let remaining = scanned.nsText.substring(to: firstMatch.range.location)
        let paths = after
            .components(separatedBy: .newlines)
            .compactMap { line -> String? in
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                guard trimmed.hasPrefix("- ") else { return nil }
                let path = String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespaces)
                return path.isEmpty ? nil : path
            }
        return (remaining, paths)
    }

    private static func stripEmbeddedFileSection(from text: String) -> String {
        let scanned = matches(pattern: "^## Attached File: [^\n]+$", in: text)
        guard let firstMatch = scanned.matches.first else { return text }
        return scanned.nsText.substring(to: firstMatch.range.location)
    }

    private static func extractClippedSections(from text: String) -> (remaining: String, clips: [String]) {
        let scanned = matches(pattern: "^## Clipped Text(?: \u{2014} [^\n]+)?$", in: text)
        guard let firstMatch = scanned.matches.first else { return (text, []) }
        let headerRanges = scanned.matches.map(\.range)
        let clips = sectionBodies(in: scanned.nsText, headerRanges: headerRanges).compactMap { body -> String? in
            let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        return (scanned.nsText.substring(to: firstMatch.range.location), clips)
    }

    private static func extractSkillSections(from text: String) -> (remaining: String, clips: [String]) {
        let scanned = matches(pattern: SkillConstants.stripPattern, in: text)
        guard let firstMatch = scanned.matches.first else { return (text, []) }
        let headerRanges = scanned.matches.map(\.range)
        let bodies = sectionBodies(in: scanned.nsText, headerRanges: headerRanges)
        var clips: [String] = []
        for (headerRange, rawBody) in zip(headerRanges, bodies) {
            let headerLine = scanned.nsText.substring(with: headerRange)
            let name = String(headerLine.dropFirst(SkillConstants.promptHeaderPrefix.count))
                .trimmingCharacters(in: .whitespaces)
            let body = rawBody.trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty, !body.isEmpty {
                clips.append(SkillClip(name: name, body: body).encoded())
            }
        }
        return (scanned.nsText.substring(to: firstMatch.range.location), clips)
    }

    private static func sectionBodies(in nsText: NSString, headerRanges: [NSRange]) -> [String] {
        headerRanges.enumerated().map { position, headerRange in
            let contentStart = headerRange.upperBound
            let contentEnd = position + 1 < headerRanges.count
                ? headerRanges[position + 1].location
                : nsText.length
            return nsText.substring(with: NSRange(location: contentStart, length: contentEnd - contentStart))
        }
    }

    /// Reads a step's persisted artifact file contents into a set (untruncated, raw
    /// `String(contentsOf:)`). Shared by the live feed's
    /// `TeamActivityFeedViewModel.refreshStepArtifactContentCacheAsync` and the
    /// conversation-log render path (`NTMSOrchestrator+ConversationLog`) so the
    /// message↔artifact dedup matches in both. NOT `ArtifactService.readContent` (it
    /// truncates at 50 KB, which would break content-equality dedup). `nonisolated` so
    /// it runs off the main actor.
    /// Per-file memo keyed by (relativePath, updatedAt): both callers — the feed
    /// view model per rebuild and `renderConversationLog` per committed turn —
    /// used to re-read EVERY artifact file of every step from disk on every
    /// invocation, O(turns x artifacts) reads across a run for bytes that only
    /// change when a revision bumps `updatedAt` (which changes the key). An
    /// external edit that rewrites the file WITHOUT a model mutation serves
    /// stale content until the next revision — acceptable for a dedup input and
    /// a debug artifact; the alternative re-reads everything per turn forever.
    /// NSCache: thread-safe, evicts under pressure (CLAUDE.md's sanctioned
    /// `nonisolated(unsafe)` static shape).
    private nonisolated(unsafe) static let artifactContentCache = NSCache<NSString, NSString>()

    /// Injectable read/write seam over `artifactContentCache` so tests can verify per-(path,
    /// updatedAt) memoization deterministically without `NSCache` eviction under memory pressure (D-B16).
    nonisolated struct ArtifactContentMemo {
        var get: (String) -> String?
        var set: (String, String) -> Void

        static var shared: ArtifactContentMemo {
            ArtifactContentMemo(
                get: { artifactContentCache.object(forKey: $0 as NSString) as String? },
                set: { value, key in artifactContentCache.setObject(value as NSString, forKey: key as NSString) }
            )
        }
    }

    static func loadArtifactContentsForStepSync(
        _ step: StepExecution,
        workFolderURL: URL?,
        memo: ArtifactContentMemo = .shared
    ) -> Set<String> {
        guard let projectURL = workFolderURL else { return [] }
        var contents: Set<String> = []
        for artifact in step.artifacts {
            guard let relativePath = artifact.relativePath else { continue }
            let cacheKey = "\(relativePath)|\(artifact.updatedAt.timeIntervalSinceReferenceDate)"
            if let cached = memo.get(cacheKey) {
                contents.insert(cached)
                continue
            }
            let fileURL = projectURL
                .appendingPathComponent(".nanoteams")
                .appendingPathComponent(relativePath)
            if let content = try? String(contentsOf: fileURL, encoding: .utf8) {
                // Only a successful read is memoized — an unreadable file must
                // stay retryable (it may simply not have landed yet).
                memo.set(content, cacheKey)
                contents.insert(content)
            } else {
                #if DEBUG
                print("[ActivityFeed] Failed to load artifact content at \(fileURL.path)")
                #endif
            }
        }
        return contents
    }

    /// Resolves the bubble inputs for a message turn. When the caller says the turn's
    /// context can embed them (`MessageSourceContext.mayEmbedAttachmentMarkers`) it strips
    /// the embedded `## Attached Files` / `## Clipped Text` markers and returns the cleaned
    /// text alongside the extracted paths/clips. For all other turns it returns `raw`
    /// verbatim with empty paths/clips.
    ///
    /// The flag is not cosmetic and must not be passed `true` speculatively: `stripAttachedFiles`
    /// TRUNCATES at the first line-anchored marker, so a turn that merely quotes the heading
    /// loses everything after it.
    ///
    /// The non-obvious bit: when `isSupervisorMessage` is true and the user
    /// attached a file but typed nothing, `stripAttachedFiles` returns
    /// `text == nil`. The caller (and this helper) must treat that as
    /// "the cleaned text is empty" — falling back to `raw` here would
    /// re-render the marker section the strip just removed.
    static func bubbleDisplayInputs(
        raw: String,
        isSupervisorMessage: Bool
    ) -> (text: String, paths: [String], clippedTexts: [String]) {
        guard isSupervisorMessage else { return (raw, [], []) }
        let stripped = stripAttachedFiles(from: raw)
        return (stripped.text ?? "", stripped.paths, stripped.clippedTexts)
    }

    /// Whether a `.supervisorMessage` turn has nothing committed-side to
    /// render — no body, no thinking, no attachments, no clips. The C4
    /// atomicity race (queued chat / `forward_to_team`) can briefly emit
    /// a turn whose raw `content` is just `MessageSourceContext.supervisorMessagePrefix` plus an empty
    /// marker section; after `displayContent` strips the prefix and
    /// `stripAttachedFiles` removes the section, every channel resolves
    /// to empty.
    ///
    /// Predicate is narrowed to `.supervisorMessage` on purpose: empty
    /// content from any other source context indicates a real bug
    /// upstream and should surface as a visible avatar-only bubble so
    /// the regression doesn't get swallowed.
    ///
    /// That includes `.supervisorFeedback`, which shares the bubble styling but not this
    /// suppression, and the narrowing is the reason: the C4 race below is a property of the
    /// QUEUED-CHAT delivery, and revision feedback does not come through it. Its trigger
    /// sites reject a whitespace-only comment (`rawFeedback` + an `isEmpty` guard) and
    /// `resetStepForRevision` substitutes a canned sentence rather than nothing, so an empty
    /// one is a genuine defect and must stay visible.
    ///
    /// Filtering at the builder (rather than the dispatcher) keeps the
    /// feed dispatcher's `MessageBubbleView` slot at one structural
    /// position — preserving SwiftUI view identity for the underlying
    /// `NSTextView` across the streaming → committed flip. Branching at
    /// the dispatcher between `EmptyView()` and `MessageBubbleView` would
    /// cross `_ConditionalContent` arms and remount the text view.
    static func shouldSuppressEmptySupervisorMessage(_ message: LLMMessage) -> Bool {
        guard message.sourceContext == .supervisorMessage else { return false }
        let hasThinking = message.thinking
            .map { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            ?? false
        if hasThinking { return false }
        let inputs = bubbleDisplayInputs(raw: message.displayContent, isSupervisorMessage: true)
        let textEmpty = inputs.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return textEmpty && inputs.paths.isEmpty && inputs.clippedTexts.isEmpty
    }
}
