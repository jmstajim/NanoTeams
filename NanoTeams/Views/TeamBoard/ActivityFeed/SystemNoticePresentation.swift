import Foundation

/// Classifies a conversation turn as a SYSTEM-AUTHORED notice and derives the
/// one-line form the activity feed collapses it into.
///
/// Nine `MessageSourceContext` cases are written by the runtime itself rather
/// than by a human or a model: the retry nudges (every `handleNoToolCalls`
/// site and the repetition warning), the correction appended after a thinking
/// loop was discarded, the transient server-error retry note, the
/// `update_scratchpad` acknowledgement, a failure in the app's own work, and the
/// Autovisor's mid-review event notice — the app reporting that folder state
/// moved while the manager was reviewing, and the record of a context-compaction
/// epoch. The event notice used to borrow `.supervisorMessage` and therefore
/// rendered as a crowned Supervisor bubble the human never typed; it is the reason
/// this table has a sixth row. The seventh is the compaction record, whose
/// substance — the summary the model wrote — belongs in the detail window rather
/// than the feed: it is the model's memory, not news for the human, and it is
/// already on the wire where it is read. The eighth is the `[ Ask as form ]`
/// directive, and it is the one row the human ASKED for: it travels the answer
/// channel because a parked step has no other, and wearing `.supervisorAnswer`
/// it rendered as the human checkmarking "The question was not answered" to the
/// role that had just asked. The asked card yields to this row entirely —
/// `ActivityFeedBuilder` emits none for a park the directive resolved. The ninth is
/// the app's notice to the PERSON (`.personNotice`, the role-override pre-flight's
/// "LLM server (…) unavailable" and invalid-URL notes): until it had a context those
/// were untagged `.system` turns, which the feed does not draw, so the server a step
/// skipped was on screen nowhere.
/// The steering appended after a failed TOOL call used to be a sixth and is not:
/// it comments on one event the feed already draws as a card, so it is persisted
/// unattributed and never reaches this table — see `ToolErrorNotePolicy`.
/// `.screenDescription` is runtime-generated too but is deliberately absent — it
/// is CONTENT, the only record of what the model was shown, and a one-line row
/// would hide the substance it then acted on. Rendered as ordinary prose they are
/// indistinguishable from the working role's own turns — the feed attributes
/// them to that role (`ActivityFeedBuilder` sets `displayRole = step.role`) and
/// the `(retry)` header label only appears on a section boundary, which a nudge
/// between two turns of the same role never is. `MessageBubbleView` routes them
/// through `SystemNoticeRow` instead: a dim one-liner that opens the full text
/// in a standalone window.
///
/// Pure and `nonisolated` so the classification is unit-testable without
/// standing up a view — same shape as `ArtifactContentDecoder` next door.
nonisolated enum SystemNoticePresentation {

    /// The collapsed form of one system notice.
    struct Notice: Equatable {
        /// Row text: `"system: retry"`. Carries the `system:` prefix because the
        /// row usually renders header-less under the working role's avatar,
        /// where a bare `retry` would read as the ROLE retrying.
        ///
        /// A colon rather than the house `" · "`: that separator JOINS two
        /// independent facts (`team · run`, `role · team`, the n-ary
        /// `joined(separator: " · ")` sites), whereas here `system` QUALIFIES the
        /// kind. It also survives the two multi-word kinds — `system: loop
        /// correction` keeps the author/kind boundary that an unpunctuated
        /// `system loop correction` would lose.
        ///
        /// The single space after it is the FLOOR, not a preference. The row is
        /// 11pt SF Mono, whose cell is 1266/2048 em = 6.7998pt and is the same
        /// for every glyph, so the gap can only be a whole number of cells; the
        /// face contains no narrow space to spend less (U+2000/2002/2005/2006/
        /// 2009/200A/202F/205F are all absent from its `cmap` and fall back to a
        /// proportional face — the off-grid defect `MonoCell` exists to contain,
        /// and a monospaced face would render one as a full cell regardless).
        /// Tighter than one cell means this stops being a single `Text`.
        let rowLabel: String
        /// Detail-window title: the bare kind, `"retry"`.
        let windowTitle: String
        /// Single-line preview of the content. May be empty — see `resolve`.
        let preview: String
        /// Only `.serverError`. Drives the row's red label so a failing LLM call
        /// stays noticeable after losing its full-width red card.
        let isError: Bool
    }

    /// Character ceiling for `previewLine`. A guard on layout/`Equatable` cost
    /// for pathological single-line content, NOT a semantic cap — the row is cut
    /// visually by `.lineLimit(1)` long before this.
    static let previewCharacterLimit = 160

    /// The single membership-and-wording table: adding or removing a context is
    /// a one-line change here and nowhere else.
    ///
    /// Labels are local rather than sourced from `MessageSourceContext.displayLabel`
    /// because `.serverError` is deliberately absent from `displayLabelMap` — that
    /// omission is pinned in `LLMMessageSourceContextTests` with the rationale that
    /// its red bubble carried the meaning. Adding an entry there would create a
    /// value with exactly one reader (this file), since `sourceContextDisplayLabel`
    /// keeps returning nil for it. `SystemNoticePresentationTests` drift-guards the
    /// two kinds that DO have a Domain label.
    private static let kinds: [MessageSourceContext: (label: String, isError: Bool)] = [
        .retryNudge: ("retry", false),
        .loopCorrection: ("loop correction", false),
        .serverError: ("server error", true),
        .toolAcknowledgement: ("note", false),
        .runtimeWarning: ("warning", true),
        .autovisorEvent: ("event", false),
        .compaction: ("compaction", false),
        .questionnaireRequest: ("form request", false),
        .personNotice: ("notice", false),
    ]

    /// Leading lines a kind's PREVIEW skips — self-describing banners that the row
    /// label already states, so the one-liner shows the news instead of the headline.
    ///
    /// Only the notice's own opening line qualifies, and only where the row would
    /// otherwise be pure duplication: `system: event  Event update while you are
    /// reviewing…` says nothing twice, where `system: event  - Task #35 "…" is waiting
    /// for a supervisor answer.` is the fact the Supervisor is scanning for. Same defect
    /// the `.loopCorrection` delimiter strip already fixed one row up.
    ///
    /// Skipping happens in the PREVIEW only. `content` keeps the line — it was sent, it
    /// is what identifies an unmarked turn on a flattened wire, and the detail window
    /// opens the full text.
    private static let previewSkippedHeaders: [MessageSourceContext: String] = [
        .autovisorEvent: MessageSourceContext.autovisorEventNoticeHeader,
    ]

    private static let rowLabelPrefix = "system: "

    /// Returns the collapsed form, or `nil` when the turn is ordinary content.
    ///
    /// **The verdict depends on `context` ALONE, never on the content.**
    /// `.serverError` rewrites its content in place on the same message id as
    /// attempts accumulate (`TaskMutationService.appendOrReplaceRetryNotice`);
    /// letting emptiness or length flip the answer would swap the bubble's
    /// `_ConditionalContent` arm mid-update. An empty body yields a notice with
    /// an empty `preview`.
    ///
    /// The PREVIEW does read the content — it always has — and since
    /// `previewSkippedHeaders` it reads it per kind. That is not a crack in the
    /// rule above: WHETHER a notice exists still comes from `context` alone, so
    /// no content edit can swap the arm.
    static func resolve(context: MessageSourceContext?, content: String) -> Notice? {
        guard let context, let kind = kinds[context] else { return nil }
        return Notice(
            rowLabel: rowLabelPrefix + kind.label,
            windowTitle: kind.label,
            preview: previewLine(
                from: content,
                skippingLeadingLine: previewSkippedHeaders[context]
            ),
            isError: kind.isError
        )
    }

    /// Reduces a notice body to one displayable line.
    ///
    /// Takes the first non-empty line rather than flattening the whole body:
    /// several nudges follow their opening sentence with a literal envelope
    /// example on its own line, and smearing that into the label row is noise.
    /// For the single-line nudges — most of them, since the `"""` templates use
    /// `\` continuations — the two rules agree.
    ///
    /// `maxLength` is cut by `Character`, not by UTF-16 units or bytes, so an
    /// emoji ZWJ sequence or a CJK glyph can't be split; a non-positive value
    /// disables the cap. The ellipsis is appended by us: once the string is cut
    /// it fits the row, so `.lineLimit(1)` would render it as if nothing had
    /// been dropped.
    ///
    /// `skippingLeadingLine` drops ONE leading line equal to it (compared
    /// trimmed), then proceeds as usual — for a notice whose first line is a
    /// banner the row label already states. Deliberately narrow: only the FIRST
    /// non-empty line can be skipped and only once, so a body that repeats the
    /// banner later, or opens with something else entirely, is untouched. A body
    /// consisting of nothing BUT the banner yields an empty preview, which
    /// `resolve` already permits.
    static func previewLine(
        from content: String,
        maxLength: Int = previewCharacterLimit,
        skippingLeadingLine: String? = nil
    ) -> String {
        let skipTarget = skippingLeadingLine?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        var mayStillSkip = !(skipTarget?.isEmpty ?? true)
        var firstLine = ""
        for raw in content.components(separatedBy: .newlines) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if mayStillSkip, trimmed == skipTarget {
                mayStillSkip = false
                continue
            }
            firstLine = trimmed
            break
        }
        guard !firstLine.isEmpty else { return "" }

        let collapsed = firstLine.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        guard maxLength > 0, collapsed.count > maxLength else { return collapsed }
        return String(collapsed.prefix(maxLength)) + "…"
    }
}
