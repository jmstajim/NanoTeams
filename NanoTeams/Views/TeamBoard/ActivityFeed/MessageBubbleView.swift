import SwiftUI

/// Renders a single LLM message bubble with optional thinking section.
/// Handles both streaming and committed messages — the parent resolves content before passing.
///
/// Composition (top to bottom — chronological within a turn):
/// - `ActivityFeedRoleAvatar` — leading avatar (or clear spacer when header is hidden).
/// - `MessageBubbleHeader` — role name, author mark, `(context)` label, timestamp.
/// - `MessageThinkingSection` (top) — compact "Thinking" row that opens a
///   window. Animates only while reasoning is the live tail (no content yet);
///   goes static once prose starts.
/// - Content bubble — the message text.
/// - `MessageThinkingSection` (trailing) — a second, animated "Thinking…"
///   row BELOW the content while a tool-call envelope streams into the
///   thinking preview after prose froze at the marker. The live activity is
///   chronologically after the content, so the indicator sits under it.
/// - `MessageBubbleStreamingIndicator` — status row: Processing X% /
///   Generating / Waiting (hidden once visible thinking/content is the live
///   indicator; the tool-call fallback keeps "Generating" up while prose is
///   frozen and the thinking preview is empty). Placed after the content for
///   the same chronology reason — every text-returning state with visible
///   content describes activity that happens after that content.
/// - `ReadOnlyAttachmentGrid` — attachment/clip cards for `.supervisorMessage`
///   turns.
struct MessageBubbleView: View {
    let message: LLMMessage
    let role: Role
    let roleDefinition: TeamRoleDefinition?
    let content: String
    let thinking: String?
    let processingStatus: PromptProcessingStatus?
    /// True when the streaming pipeline has observed at least one delta of
    /// any kind for this step (thinking, content, tool-call, harmony).
    /// Drives the "Waiting" → "Generating" status flip in
    /// `MessageBubbleStreamingIndicator` for the case where tokens are
    /// flowing into invisible buffers (e.g. tool-call argument JSON).
    var hasStreamActivity: Bool = false
    /// True once the live stream has committed to tool-call emission
    /// (harmony envelope marker / OpenAI tool-call deltas). The envelope
    /// text is piped into the thinking preview, so this keeps the
    /// "Thinking…" loader animating even though visible prose froze at
    /// the marker (`isThinkingStreaming` includes it), and serves as the
    /// indicator's "Generating" fallback when the thinking preview is
    /// still empty.
    var isStreamingToolCall: Bool = false
    /// This bubble is a context-compaction epoch's live summary. The epoch writes ONLY the
    /// thinking preview (`LLMExecutionService.summarizeWithLiveBubble`), so `content` is
    /// structurally empty for the bubble's whole life and it has exactly two states: the
    /// status row before the first delta, the animated disclosure row after. Relabels both;
    /// also decides which window the row opens (`MessageThinkingSection.detailWindow`). The
    /// bubble is discarded when the epoch ends — it only ever existed to show the write
    /// happening.
    var isCompacting: Bool = false
    let isStreaming: Bool
    var isImplicitStreamTarget: Bool = false
    let showHeader: Bool
    var onAvatarTap: (() -> Void)? = nil
    /// Override role display name (e.g. role.name from a child team's roster
    /// when the active team's roles don't match). `nil` falls back to the
    /// resolved role definition name.
    var roleLabelOverride: String? = nil
    /// Optional team suffix rendered as ` from <Team>` after the role name in
    /// secondary gray. Set for delegated child-team items so the user sees
    /// which team the item came from. `nil` for active-team items.
    var roleTeamSuffix: String? = nil
    /// Non-embedded attachment file paths (relative to `workFolderURL`) to
    /// render as thumbnail cards via `ReadOnlyAttachmentGrid` below the bubble.
    /// Populated by the caller for `.supervisorMessage` turns after running
    /// `ActivityFeedBuilder.stripAttachedFiles` on `displayContent`. Empty for
    /// every other surface — same component as `SupervisorTaskItemView` and
    /// `SupervisorInputCard` so all three supervisor-input bubbles share one
    /// rendering path.
    var attachmentPaths: [String] = []
    /// Clipped-text snippets extracted alongside `attachmentPaths`.
    var clippedTexts: [String] = []
    /// Resolution base for `attachmentPaths` (typically `store.workFolderURL`).
    var workFolderURL: URL? = nil

    // MARK: - Derived

    private var roleName: String { roleLabelOverride ?? roleDefinition?.name ?? role.displayName }
    private var tintColor: Color { roleDefinition?.resolvedTintColor ?? role.tintColor }

    /// Whether the "Thinking…" loader animates: while reasoning streams (no
    /// content yet) OR while a tool-call envelope is being assembled — the
    /// envelope text is piped into the thinking preview, so the thinking row
    /// stays the live indicator even though the visible prose froze at the
    /// marker. `nonisolated static` (pure math) so the truth table is pinned
    /// against the PRODUCTION symbol by `TeamActivityFeedLogicTests`, not a
    /// test-local copy — same pattern as
    /// `MessageBubbleStreamingIndicator.resolveStatusText`.
    nonisolated static func isThinkingStreaming(
        isStreaming: Bool,
        hasMessageContent: Bool,
        isStreamingToolCall: Bool
    ) -> Bool {
        isStreaming && (!hasMessageContent || isStreamingToolCall)
    }

    /// Whether the trailing (below-content) animated "Thinking…" row shows:
    /// content already streamed, the thinking preview is non-empty, and the
    /// thinking is the live tail of the stream (tool-call envelope assembly —
    /// the pipeline's only deliberate post-prose thinking pipe; raw
    /// `thinkingDelta`s are appended ungated, but reasoning precedes content
    /// in practice). The top section goes static in this state so there is
    /// exactly one live indicator, placed in chronological order. Pinned by
    /// `TeamActivityFeedLogicTests`.
    ///
    /// The 2 pt `statusRowTopSpacing` between the frozen prose and this row is
    /// the only gap there is: the content preview never ends in whitespace
    /// (`StreamingPreviewManager` holds a delta's trailing run until the next
    /// visible delta), so the template newlines a native tool call leaves in
    /// the content channel cannot sit between the two as empty line fragments.
    nonisolated static func showsTrailingThinkingRow(
        isStreaming: Bool,
        hasMessageContent: Bool,
        isStreamingToolCall: Bool,
        hasThinkingContent: Bool
    ) -> Bool {
        hasThinkingContent && hasMessageContent
            && isThinkingStreaming(
                isStreaming: isStreaming,
                hasMessageContent: hasMessageContent,
                isStreamingToolCall: isStreamingToolCall
            )
    }

    /// Whether the TOP thinking section's loader animates: reasoning is the
    /// live tail of the stream — no content yet. Once prose exists, any
    /// further live thinking belongs to the trailing row below the content
    /// (`showsTrailingThinkingRow`) and the top section goes static. Do NOT
    /// "simplify" the body back to plain `isThinkingStreaming` — that
    /// resurrects the double-animated-row state during tool-call assembly.
    /// Mutual exclusivity with the trailing row is pinned by
    /// `TeamActivityFeedLogicTests.testThinkingRows_neverBothAnimate`.
    nonisolated static func topThinkingRowAnimates(
        isStreaming: Bool,
        hasMessageContent: Bool,
        isStreamingToolCall: Bool
    ) -> Bool {
        isThinkingStreaming(
            isStreaming: isStreaming,
            hasMessageContent: hasMessageContent,
            isStreamingToolCall: isStreamingToolCall
        ) && !hasMessageContent
    }

    /// Whether EITHER thinking row is animating — the live row the bubble already has, which
    /// the streaming indicator yields to (`MessageBubbleStreamingIndicator.resolveStatusText`).
    /// A static row is not a live signal. The union of `topThinkingRowAnimates` and
    /// `showsTrailingThinkingRow`, stated once so the indicator cannot drift from the rows it
    /// mirrors.
    nonisolated static func thinkingRowAnimates(
        isStreaming: Bool,
        hasMessageContent: Bool,
        hasThinkingContent: Bool,
        isStreamingToolCall: Bool
    ) -> Bool {
        hasThinkingContent
            && (topThinkingRowAnimates(
                isStreaming: isStreaming,
                hasMessageContent: hasMessageContent,
                isStreamingToolCall: isStreamingToolCall)
                || showsTrailingThinkingRow(
                    isStreaming: isStreaming,
                    hasMessageContent: hasMessageContent,
                    isStreamingToolCall: isStreamingToolCall,
                    hasThinkingContent: hasThinkingContent))
    }

    /// Top spacing for a status row — `Thinking…` / `Thinking` from
    /// `MessageThinkingSection`, or `Waiting…` / `Processing 42%` /
    /// `Generating…` from `MessageBubbleStreamingIndicator`.
    ///
    /// ONE function for both, because they are the same row taking turns: as a
    /// turn progresses the indicator's caption is replaced by the thinking row
    /// and back. When the two used different rules the swap moved the line by
    /// the difference — measured at 2pt, on a row that changes several times
    /// per turn, which is exactly the jump this whole change exists to remove.
    ///
    /// 2pt when something inside the bubble precedes the row; 0 when it is the
    /// bubble's FIRST row, because the feed's own row gap already supplies that
    /// space and stacking both is what made the row visibly float.
    static func statusRowTopSpacing(hasRowAbove: Bool) -> CGFloat {
        hasRowAbove ? ActivityCardTokens.statusRowTopSpacing : 0
    }

    /// What the header states about where the turn came from: the `(context)` word and the
    /// author's agent mark (`LLMMessage.SourceAttribution`). A collapsed system notice already
    /// spells its kind out in the row (`system: retry`), so repeating it beside the role name
    /// says the same thing twice — both halves are suppressed by this one gate. Supervisor
    /// utterance bubbles (`rendersAsSupervisorUtterance`) suppress the `(context)` word here
    /// while preserving `author`, so `.supervisorAnswer` renders with the same clean
    /// `› Supervisor` header as `.supervisorMessage`, `.supervisorFeedback`, and the initial
    /// task card. Suppressed HERE rather than in `LLMMessage.sourceAttribution` because
    /// `ConversationTranscriptRenderer` reads the same value (joined) for
    /// `conversation_log.md`, where the label is the only attribution there is.
    /// `nonisolated static` (pure) so the rule is pinned against the PRODUCTION symbol —
    /// same pattern as `isThinkingStreaming` above.
    nonisolated static func headerAttribution(
        for message: LLMMessage,
        role: Role = .supervisor,
        isSystemNotice: Bool
    ) -> LLMMessage.SourceAttribution {
        if isSystemNotice { return .none }
        let attribution = message.sourceAttribution
        if role == .supervisor, message.sourceContext?.rendersAsSupervisorUtterance == true {
            return LLMMessage.SourceAttribution(context: nil, author: attribution.author)
        }
        return attribution
    }

    // MARK: - Body

    var body: some View {
        // Treat whitespace-only reasoning as "no thinking" so a disclosure
        // doesn't render with nothing inside (older persisted messages and
        // mid-stream previews can hold a lone `\n` if the model emitted an
        // empty [reasoning] block).
        let hasThinkingContent = thinking.map {
            !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        } ?? false
        let hasMessageContent = !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        // System-authored turn (retry nudge / loop correction / server-error
        // note)? Then the body collapses to a one-line row. Resolved once so
        // the header and the body agree on it. Depends on `sourceContext`
        // alone — see `SystemNoticePresentation.resolve` for why content
        // emptiness must not flip this.
        let systemNotice = SystemNoticePresentation.resolve(
            context: message.sourceContext, content: content
        )
        let isSupervisorUtterance = role == .supervisor
            && message.sourceContext?.rendersAsSupervisorUtterance == true

        // `spacing: 0` — every gap in this stack is stated by the child that
        // needs it. A uniform gap made the `Thinking` row float: it sat the
        // same distance from the message it describes as from whatever was
        // above, so the reasoning read as belonging to the wrong item.
        // Status rows now take `statusRowTopSpacing` above and nothing
        // below, which attaches them to their own content.
        VStack(alignment: .leading, spacing: 0) {
            if showHeader {
                let attribution = Self.headerAttribution(
                    for: message, role: role, isSystemNotice: systemNotice != nil
                )
                MessageBubbleHeader(
                    roleName: roleName,
                    teamSuffix: roleTeamSuffix,
                    tintColor: tintColor,
                    role: role,
                    roleDefinition: roleDefinition,
                    onAvatarTap: onAvatarTap,
                    contextLabel: attribution.context,
                    authorLabel: attribution.author,
                    timestamp: message.createdAt,
                    isStreaming: isStreaming,
                    showsPromptMarker: isSupervisorUtterance
                )
            }

            if hasThinkingContent, let thinking {
                // Top section animates only while reasoning is the live
                // tail (no content yet). Once prose exists, any further
                // live thinking (tool-call envelope assembly) is
                // chronologically AFTER the content — the trailing row
                // below carries the animation instead.
                MessageThinkingSection(
                    thinking: thinking,
                    messageID: message.id,
                    roleName: roleName,
                    isStreaming: Self.topThinkingRowAnimates(
                        isStreaming: isStreaming,
                        hasMessageContent: hasMessageContent,
                        isStreamingToolCall: isStreamingToolCall
                    ),
                    isCompacting: isCompacting
                )
                // Only the header can precede the top thinking row.
                .padding(.top, Self.statusRowTopSpacing(hasRowAbove: showHeader))
            }

            if hasMessageContent {
                // A Supervisor utterance matches the Supervisor's other
                // feed turns (initial-task-brief styling). See
                // `SelectableMessageText` for streaming/append-only
                // and `LazyVStack` height-stability rationale.
                let contentText = SelectableMessageText(content: content)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Group {
                    if let systemNotice {
                        // The runtime talking to the model on the user's behalf.
                        // Collapsed to a dim one-liner that opens the full text
                        // in a window — including in debug mode, where the only
                        // extra turns are context-LESS ones, which resolve to
                        // nil and keep rendering as prose.
                        //
                        // `.serverError` used to be a full-width red card here;
                        // its urgency now lives in this row's red label, and the
                        // row stays live because in-place content rewrites fail
                        // `MessageBubbleView.==` and force a re-render.
                        SystemNoticeRow(
                            notice: systemNotice,
                            messageID: message.id,
                            fullText: content
                        )
                    } else if isSupervisorUtterance {
                        contentText
                            .padding(.vertical, Spacing.xsPlus)
                            .padding(.leading, Spacing.small)
                            .padding(.trailing, Spacing.xs)
                            .background(
                                Rectangle()
                                    .fill(Colors.surfaceElevatedSubtle)
                            )
                            .overlay(alignment: .leading) {
                                Rectangle()
                                    .fill(Colors.accent)
                                    .frame(width: 2)
                            }
                    } else {
                        contentText
                    }
                }
                // Zero above the content when a thinking row precedes it —
                // that pairing is the whole point of the status row's
                // asymmetric spacing. With no thinking row the content
                // takes the ordinary gap under the header instead.
                .padding(.top, (!hasThinkingContent && showHeader) ? Spacing.xs : 0)
            }

            if Self.showsTrailingThinkingRow(
                isStreaming: isStreaming,
                hasMessageContent: hasMessageContent,
                isStreamingToolCall: isStreamingToolCall,
                hasThinkingContent: hasThinkingContent
            ), let thinking {
                // Trailing live row: the tool-call envelope is being typed
                // into the thinking preview after the prose froze at the
                // marker. Same tap target as the top section (same
                // `detailWindow` value — dedupKey focuses one window, never
                // two). Unreachable for an epoch, which has no prose.
                MessageThinkingSection(
                    thinking: thinking,
                    messageID: message.id,
                    roleName: roleName,
                    isStreaming: true,
                    isCompacting: isCompacting
                )
                // Always below the content, so always something above it.
                .padding(.top, Self.statusRowTopSpacing(hasRowAbove: true))
            }

            // Gated on `rendersRow`: this view is instantiated on every
            // bubble and renders `EmptyView` most of the time, so an
            // unconditional padding would leave a permanent strip under
            // every quiet message. Same rule as the thinking row above —
            // they occupy the same slot and must not differ, or the line
            // moves each time the status changes.
            let indicatorHasRow = MessageBubbleStreamingIndicator.rendersRow(
                isStreaming: isStreaming,
                isImplicitStreamTarget: isImplicitStreamTarget,
                hasMessageContent: hasMessageContent,
                hasThinkingContent: hasThinkingContent,
                processingStatus: processingStatus,
                hasStreamActivity: hasStreamActivity,
                isStreamingToolCall: isStreamingToolCall,
                isCompacting: isCompacting
            )
            let indicatorTop = indicatorHasRow
                ? Self.statusRowTopSpacing(hasRowAbove: showHeader || hasThinkingContent || hasMessageContent)
                : 0

            MessageBubbleStreamingIndicator(
                isStreaming: isStreaming,
                isImplicitStreamTarget: isImplicitStreamTarget,
                hasMessageContent: hasMessageContent,
                hasThinkingContent: hasThinkingContent,
                processingStatus: processingStatus,
                hasStreamActivity: hasStreamActivity,
                isStreamingToolCall: isStreamingToolCall,
                isCompacting: isCompacting
            )
            // Load-bearing: skips this subtree on streaming ticks when
            // its stored inputs are unchanged (Waiting/Generating/
            // Processing steady state). Drift-guarded by
            // `MessageBubbleStreamingIndicatorEquatableTests`.
            .equatable()
            .padding(.top, indicatorTop)

            if !attachmentPaths.isEmpty || !clippedTexts.isEmpty {
                ReadOnlyAttachmentGrid(
                    attachmentPaths: attachmentPaths,
                    clippedTexts: clippedTexts,
                    clipSeed: "message-\(message.id.uuidString)",
                    workFolderURL: workFolderURL
                )
                .padding(.top, Spacing.xs)
            }
        }
    }
}

// MARK: - Equatable

/// `Equatable` lets `TeamActivityFeedView`'s dispatcher wrap this view in
/// `.equatable()` for committed bubbles — SwiftUI's diff fast-path skips
/// the entire subtree when nothing in the inputs has changed. This is the
/// load-bearing optimization for steady-state `DisplayList.append`
/// pressure described in the plan file's Phase 2 follow-up.
///
/// **Hand-rolled (not synthesized) for two reasons:**
/// 1. Excludes `onAvatarTap` (closure — closures are never `Equatable`).
///    The closure is treated as identity-stable per parent body — as long
///    as every value it captures is also in `==`, the captured copy stays
///    correct across cache hits. The captured values here are `role` and
///    `originTaskID`; both feed `roleDefinition?.id` / `roleTeamSuffix`,
///    which ARE in `==`.
/// 2. Compares `roleDefinition` by `renderIdentity` — its presentation
///    fields — rather than by `id` or by the full struct.
///    `TeamRoleDefinition.==` IS available (it is `Hashable`), but it is an
///    identity shortcut, `lhs.id == rhs.id` (CLAUDE.md #42), so it answers
///    "same role", never "would this draw differently"; and the full struct
///    would walk `prompt` / `toolIDs` on every diff pass and over-fire on
///    `updatedAt`. Until 2026-08-25 this compared `id` alone and justified
///    it with "if the role's content ever changes, parent state updates
///    regenerate the view" — which is backwards, and is why the bug
///    survived being copied to five cards: regenerating the view is exactly
///    when `==` runs, and `==` then said equal, so `.equatable()` skipped
///    the update. A rename or a recolour in the Team editor left the open
///    feed showing the old label and the old avatar (CLAUDE.md #111).
///
/// **DRIFT GUARD.** Any new prop added to `MessageBubbleView` must be
/// added to `==` here, otherwise updates to that prop are silently
/// dropped under `.equatable()`. The companion test
/// `MessageBubbleEquatableTests` pins each prop's contribution.
extension MessageBubbleView: Equatable {
    static func == (lhs: MessageBubbleView, rhs: MessageBubbleView) -> Bool {
        lhs.message == rhs.message
            && ActivityFeedRoleHeaderEquality.matches(
                role: lhs.role, rhs.role,
                roleDefinition: lhs.roleDefinition, rhs.roleDefinition,
                showHeader: lhs.showHeader, rhs.showHeader,
                roleLabelOverride: lhs.roleLabelOverride, rhs.roleLabelOverride,
                roleTeamSuffix: lhs.roleTeamSuffix, rhs.roleTeamSuffix
            )
            && lhs.content == rhs.content
            && lhs.thinking == rhs.thinking
            && lhs.processingStatus == rhs.processingStatus
            && lhs.hasStreamActivity == rhs.hasStreamActivity
            && lhs.isStreamingToolCall == rhs.isStreamingToolCall
            && lhs.isCompacting == rhs.isCompacting
            && lhs.isStreaming == rhs.isStreaming
            && lhs.isImplicitStreamTarget == rhs.isImplicitStreamTarget
            && lhs.attachmentPaths == rhs.attachmentPaths
            && lhs.clippedTexts == rhs.clippedTexts
            && lhs.workFolderURL == rhs.workFolderURL
    }
}

// MARK: - Preview

#Preview("All States") {
    ScrollView {
        VStack(alignment: .leading, spacing: 16) {
            messageBubblePreviewSectionLabel("1. Completed message")
            MessageBubbleView(
                message: LLMMessage(role: .assistant, content: "I'll implement the sorting algorithms now."),
                role: .softwareEngineer,
                roleDefinition: nil,
                content: "I'll implement the sorting algorithms now.",
                thinking: nil,
                processingStatus: nil,
                isStreaming: false,
                showHeader: true
            )

            Divider()

            messageBubblePreviewSectionLabel("2. Completed with thinking")
            MessageBubbleView(
                message: LLMMessage(role: .assistant, content: "Let me read the existing file first.", thinking: "I should check what's already there before writing."),
                role: .techLead,
                roleDefinition: nil,
                content: "Let me read the existing file first.",
                thinking: "I should check what's already there before writing.",
                processingStatus: nil,
                isStreaming: false,
                showHeader: true
            )

            Divider()

            messageBubblePreviewSectionLabel("3. Streaming — waiting")
            MessageBubbleView(
                message: LLMMessage(role: .assistant, content: ""),
                role: .productManager,
                roleDefinition: nil,
                content: "",
                thinking: nil,
                processingStatus: nil,
                isStreaming: true,
                showHeader: true
            )

            Divider()

            messageBubblePreviewSectionLabel("4. Streaming — processing 42%")
            MessageBubbleView(
                message: LLMMessage(role: .assistant, content: ""),
                role: .productManager,
                roleDefinition: nil,
                content: "",
                thinking: nil,
                processingStatus: .fraction(0.42),
                isStreaming: true,
                showHeader: true
            )

            Divider()

            messageBubblePreviewSectionLabel("5. Streaming — thinking")
            MessageBubbleView(
                message: LLMMessage(role: .assistant, content: ""),
                role: .softwareEngineer,
                roleDefinition: nil,
                content: "",
                thinking: "The user wants bubble sort and merge sort. I should check if there's an existing file first.",
                processingStatus: nil,
                isStreaming: true,
                showHeader: true
            )

            Divider()

            messageBubblePreviewSectionLabel("6. Streaming — writing")
            MessageBubbleView(
                message: LLMMessage(role: .assistant, content: "I'll start by creating the Sorting.swift file with"),
                role: .softwareEngineer,
                roleDefinition: nil,
                content: "I'll start by creating the Sorting.swift file with",
                thinking: "Need to implement both algorithms.",
                processingStatus: nil,
                isStreaming: true,
                showHeader: true
            )

            Divider()

            messageBubblePreviewSectionLabel("6b. Streaming — assembling tool call (static Thinking, frozen prose, trailing Thinking… below)")
            MessageBubbleView(
                message: LLMMessage(role: .assistant, content: ""),
                role: .softwareEngineer,
                roleDefinition: nil,
                content: "The file `src/main.js` already contains the integration. I will now implement the Save/Load system.",
                thinking: "The previous edit failed because the state was different...\n<|call|>{\"name\":\"edit_file\",\"arguments\":{\"path\":\"src/engine/Game.js\"",
                processingStatus: nil,
                hasStreamActivity: true,
                isStreamingToolCall: true,
                isStreaming: true,
                showHeader: true
            )

            Divider()

            messageBubblePreviewSectionLabel("6c. Streaming — tool call, thinking preview still empty (Generating fallback below prose)")
            MessageBubbleView(
                message: LLMMessage(role: .assistant, content: ""),
                role: .softwareEngineer,
                roleDefinition: nil,
                content: "Applying the change now.",
                thinking: nil,
                processingStatus: nil,
                hasStreamActivity: true,
                isStreamingToolCall: true,
                isStreaming: true,
                showHeader: true
            )

            Divider()

            messageBubblePreviewSectionLabel("7. Consultation source label")
            MessageBubbleView(
                message: LLMMessage(role: .user, content: "The API should use REST endpoints.", sourceRole: .techLead, sourceContext: .consultation),
                role: .techLead,
                roleDefinition: nil,
                content: "The API should use REST endpoints.",
                thinking: nil,
                processingStatus: nil,
                isStreaming: false,
                showHeader: true
            )

            Divider()

            messageBubblePreviewSectionLabel("7b. System notice — retry, continuation (the common case)")
            MessageBubbleView(
                message: LLMMessage(
                    role: .user,
                    content: "Your previous tool call had malformed JSON and could not be parsed "
                        + "(parser error: No string key for value in object around line 1, column 1.). "
                        + "Retry with valid JSON.",
                    sourceContext: .retryNudge
                ),
                role: .softwareEngineer,
                roleDefinition: nil,
                content: "Your previous tool call had malformed JSON and could not be parsed "
                    + "(parser error: No string key for value in object around line 1, column 1.). "
                    + "Retry with valid JSON.",
                thinking: nil,
                processingStatus: nil,
                isStreaming: false,
                showHeader: false
            )

            Divider()

            messageBubblePreviewSectionLabel("7c. System notice — server error, with header (no duplicate label)")
            MessageBubbleView(
                message: LLMMessage(
                    role: .assistant,
                    content: "LLM server error (attempt 2/3): The request timed out. Retrying in 10s…",
                    sourceContext: .serverError
                ),
                role: .softwareEngineer,
                roleDefinition: nil,
                content: "LLM server error (attempt 2/3): The request timed out. Retrying in 10s…",
                thinking: nil,
                processingStatus: nil,
                isStreaming: false,
                showHeader: true
            )

            Divider()

            messageBubblePreviewSectionLabel("8. No header (continuation)")
            MessageBubbleView(
                message: LLMMessage(role: .assistant, content: "Here is the second part of my response."),
                role: .softwareEngineer,
                roleDefinition: nil,
                content: "Here is the second part of my response.",
                thinking: nil,
                processingStatus: nil,
                isStreaming: false,
                showHeader: false
            )
        }
        .padding()
    }
    .frame(width: 520, height: 1100)
    .background(Colors.surfacePrimary)
}

/// Who wrote a Supervisor turn, beside the task card that wears the same mark: an external
/// agent's signed revision feedback, an unsigned automated turn, a signed answer whose context
/// word stays in parentheses. At the feed's narrowest content column too, where the fixed-size
/// mark and the time compete for one line.
/// The pre-flight's note to the person in the feed, as the builder hands it over: a `.system` turn
/// tagged `.personNotice`, under the role whose override was skipped — header with avatar, then the
/// same turn without one (a notice between two turns of the same role).
#Preview("Person notice — pre-flight fallback") {
    let note = LLMExecutionService.preflightFallbackNote(baseURL: "http://127.0.0.1:8000")
    VStack(alignment: .leading, spacing: 16) {
        MessageBubbleView(
            message: LLMMessage(role: .system, content: note, sourceContext: .personNotice),
            role: .softwareEngineer,
            roleDefinition: nil,
            content: note,
            thinking: nil,
            processingStatus: nil,
            isStreaming: false,
            showHeader: true
        )
        MessageBubbleView(
            message: LLMMessage(role: .assistant, content: "Reading the project layout first."),
            role: .softwareEngineer,
            roleDefinition: nil,
            content: "Reading the project layout first.",
            thinking: nil,
            processingStatus: nil,
            isStreaming: false,
            showHeader: false
        )
    }
    .padding()
    .frame(width: 620)
    .background(Colors.surfaceCard)
}

#Preview("Supervisor authorship") {
    let samples: [(LLMMessage, String)] = [
        (LLMMessage(
            role: .user, content: "Three changes, then update Engineering Notes.",
            sourceRole: .supervisor, sourceContext: .supervisorFeedback,
            authorLabel: "Claude Code", isFromAutomatedSupervisor: true),
        "Three changes, then update Engineering Notes."),
        (LLMMessage(
            role: .user, content: "Continue with the plan.",
            sourceRole: .supervisor, sourceContext: .supervisorMessage,
            authorLabel: nil, isFromAutomatedSupervisor: true),
        "Continue with the plan."),
        (LLMMessage(
            role: .user, content: "Use the smaller model.",
            sourceRole: .supervisor, sourceContext: .supervisorAnswer,
            authorLabel: "An agent whose label runs far longer than any header has room for",
            isFromAutomatedSupervisor: true),
        "Use the smaller model."),
    ]
    HStack(alignment: .top, spacing: 24) {
        ForEach([420.0, 260.0, 172.0], id: \.self) { width in
            VStack(alignment: .leading, spacing: 16) {
                SupervisorTaskItemView(
                    createdAt: Date(),
                    supervisorTask: "Extend wordcount.py so that it accepts one or more file paths.",
                    clippedTexts: [],
                    attachmentPaths: [],
                    workFolderURL: nil,
                    roleDefinition: nil,
                    authorLabel: "Claude Code"
                )
                ForEach(samples, id: \.0.id) { message, content in
                    MessageBubbleView(
                        message: message,
                        role: .supervisor,
                        roleDefinition: nil,
                        content: content,
                        thinking: nil,
                        processingStatus: nil,
                        isStreaming: false,
                        showHeader: true
                    )
                }
            }
            .frame(width: width, alignment: .topLeading)
        }
    }
    .padding()
    .background(Colors.surfacePrimary)
}

// periphery:ignore - used in #Preview macros
@ViewBuilder
private func messageBubblePreviewSectionLabel(_ text: String) -> some View {
    Text(text)
        .font(Typography.caption2.weight(.bold))
        .lineLimit(1)
        .foregroundStyle(Colors.textTertiary)
        .padding(.leading, 4)
}
