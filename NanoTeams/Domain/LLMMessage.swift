import Foundation

// MARK: - Message Source Context

/// Context indicating how an injected message was produced.
///
/// `CaseIterable` is load-bearing for presentation policies that classify a
/// SUBSET of contexts (today: `SystemNoticePresentation`, which collapses the
/// system-authored ones into a one-line feed row). Their truth-table tests
/// iterate `allCases`, so a context added later is automatically asserted to
/// fall on the default side rather than being silently missed by a
/// hand-maintained list.
nonisolated enum MessageSourceContext: String, Codable, CaseIterable {
    case consultation
    case meeting
    case changeRequest
    case supervisorAnswer
    /// Unsolicited Supervisor message injected mid-iteration from the queued-chat
    /// pipeline (see `NTMSOrchestrator.consumeQueuedSupervisorMessage`). Distinct
    /// from `.supervisorAnswer` — those are paired with `ask_supervisor` tool calls
    /// and rendered separately by `ActivityFeedBuilder`.
    case supervisorMessage
    /// Revision feedback the Supervisor typed against a role — "Request changes" and the
    /// mid-stream "Correct role", plus the `## AMENDMENT REQUEST` block an approved
    /// `request_changes` vote produces. Written where the feedback reaches the LLM, in
    /// `LLMExecutionService+StepLifecycle`'s revision-continuation branch, carrying
    /// ``supervisorFeedbackPrefix``.
    ///
    /// **Why not `.supervisorMessage`,** which it borrowed the styling of and looks
    /// identical on screen: that context is `mayEmbedAttachmentMarkers`, and the extraction
    /// it enables TRUNCATES the body at the first line-anchored `## Attached Files`
    /// (`ActivityFeedBuilder.stripAttachedFiles`). A revision comment can legitimately
    /// contain that heading — the Autovisor's `manage_role(comment:)` schema tells the
    /// manager to draw the text from the task's brief, and `effectiveSupervisorBrief`
    /// composes exactly that heading — while no `revisionCommentAttachmentPaths` field
    /// exists to make the markers real. Sharing the case would silently eat the tail of
    /// those comments. The revision sheets are text-only, so the honest answer is a case
    /// that renders as the Supervisor WITHOUT the marker pass.
    ///
    /// **Why not `.changeRequest`,** which it used to wear: that case is also written by
    /// `request_changes`'s team-vote outcome, attributed to the REQUESTING role (TPM /
    /// Code Reviewer / SRE) — two unrelated facts in one case, so neither could be
    /// labelled without lying about the other. It was chosen defensively, to dodge the
    /// generic `"(consultation)"` fallback in ``LLMMessage/sourceAttribution``,
    /// not because a Supervisor's correction is a change request.
    ///
    /// Discriminating on `sourceRole == .supervisor` instead of a case of its own is not
    /// available: `ask_teammate`'s `teammate` argument is a raw model-supplied string that
    /// `ToolResultDispatching` resolves through `Role.builtInRole(for:) ?? .custom(id:)`,
    /// so a model can already mint `sourceRole == .supervisor` at will.
    case supervisorFeedback
    /// Question that arrived from a delegated child team's `ask_supervisor` call
    /// while this role's `delegate_to_team` handler was awaiting completion. The
    /// question is appended to this role's `step.llmConversation` for activity-feed
    /// visibility; the actual answering happens in
    /// `DelegatedSupervisorAnswerService`, which seeds a one-shot side exchange
    /// from that same conversation.
    case delegatedQuestion
    /// Question that bubbled up the delegation chain (a delegated team's role asked
    /// `ask_supervisor`, the immediate parent role couldn't answer and itself called
    /// `ask_supervisor`, escalating to its own supervisor). Tagged so the activity
    /// feed of each ancestor can show the escalation chain.
    case delegationEscalation
    /// Transient retry-status note written while a recoverable LLM error keeps
    /// retrying (server unreachable, 5xx, …). Rendered as a red error bubble in the
    /// activity feed and collapsed in place across attempts (see
    /// `TaskMutationService.appendOrReplaceRetryNotice`). Display-only — never sent
    /// to the model.
    case serverError
    /// Correction appended after an in-stream thinking loop broke the stream and the
    /// looping generation was discarded (`LoopRecoveryPolicy.retryWithNudge`).
    /// Unlike `.serverError` this one IS sent — it is the entire recovery, since a
    /// stateless resend without it is byte-identical to the request that looped. The
    /// context exists so the turn survives the activity feed's `.user`-with-no-context
    /// filter; without it the only record of a loop break would be a `cancelled` row
    /// in `network_log.json`, which is off by default in Release.
    case loopCorrection
    /// A retry nudge the runtime appended after a turn produced no usable tool call —
    /// the drift reminder, the repetition warning, the malformed-envelope retry, the
    /// missing-artifacts reminder, the planning-phase plan note, the generic
    /// "you replied with text" nudge. Like `.loopCorrection` these ARE sent; the context
    /// exists so they survive the activity feed's `.user`-with-no-context filter.
    ///
    /// Without it the user watches a role emit the same reply N times with nothing on
    /// screen explaining why it is being asked again — which is exactly how the wedged
    /// Autovisor pass presented: identical bubbles, no visible cause. A nudge is the
    /// app talking to the model on the user's behalf, so it belongs on the record.
    ///
    /// Deliberately NOT `.loopCorrection`: that one means "the stream looped and was
    /// discarded", and labelling a tokens-only retry with it would be a new lie.
    ///
    /// **NOT carried by the recovery steering appended after a tool call FAILED**
    /// (`ToolErrorNotePolicy`), which it briefly was. Same act — the runtime telling the
    /// model its attempt did not land — but a different answer to the question above,
    /// because that steering comments on ONE event the feed already draws: the failed
    /// call's own card. Every arm that still emits is a constant keyed on the error code —
    /// one sentence per CODE, spent per INCIDENT — so the row said the same thing under
    /// every red arrow. That is also why the card stopped rendering the reason inline: the
    /// full envelope opens on tap instead, and neither surface pays for a constant twice.
    /// The turn is persisted unattributed, behind a `feed-invisible-by-design:` note at its
    /// call site.
    ///
    /// So the discriminator for this context is ORIGIN, not "is the runtime speaking":
    /// does the turn comment on something already on screen? The nudges above follow a
    /// BARE assistant turn and the loop warning spans SEVERAL cards — nothing else records
    /// either, which is what makes their rows the whole point.
    case retryNudge
    /// The runtime's acknowledgement of a tool call that SUCCEEDED — today the
    /// `update_scratchpad` note, composed by `ScratchpadNotePolicy`.
    ///
    /// **Display-only, and no longer emitted on every write.** It used to ship on the wire too,
    /// carrying a "continue with the next step" directive; both halves are gone. The note now
    /// appears only when there is a fact the tool card's `→ ok` cannot carry — the Autovisor's
    /// memory write-through, or the planning phase's fresh-conversation boundary. The one
    /// remaining model-facing turn on that path (the manager's blank write, which does NOT clear
    /// standing memory) is appended to the wire untagged, so a turn carrying THIS context was
    /// never sent.
    ///
    /// Deliberately NOT `.retryNudge`: nothing went wrong, and mislabelling it "retry" would be
    /// the same kind of new lie that keeps `.loopCorrection` off the nudges. Its own doc comment
    /// has claimed since it was written that it "exists so the activity feed reads coherently";
    /// without a context it never reached the feed at all.
    case toolAcknowledgement
    /// A failure in the APP'S OWN work that the model has to know about, raised while servicing
    /// a call the model made — today the Autovisor's memory-write-to-disk failure.
    ///
    /// Not `.serverError`: that one is display-only and rewritten in place across retry
    /// attempts, whereas this warning really is sent. It is the one runtime-authored context
    /// that renders RED, because the remedy (a full disk, a permissions problem) belongs to the
    /// human reading the feed, not to the model reading the turn.
    case runtimeWarning
    /// The app's own notice that folder state moved WHILE the Autovisor manager was
    /// mid-review — composed by `NTMSOrchestrator.composeAutovisorEventNotice` and injected
    /// into the live pass through the queued-message pipeline.
    ///
    /// Split off from `.supervisorMessage`, which it used to borrow, and the split is the
    /// whole point: that context means a Supervisor SPOKE (a human steering the run, or the
    /// automated Supervisor's own `message_task`), and wearing it made the app's bookkeeping
    /// render as a crowned Supervisor bubble the human never typed. Both still ride the same
    /// queue — `QueuedChatMessage.Kind` is what the drain reads to tell them apart.
    ///
    /// The one system-authored context that is `carriesUnsolicitedInformation` — see there
    /// for why it does not self-immunize the way `.toolAcknowledgement` does.
    ///
    /// Sent to the model UNMARKED, like every other system notice: no `Supervisor:` badge, no
    /// delimiters. What identifies it on a flattened wire is its own opening line, which is
    /// why that line is a shared constant (``autovisorEventNoticeHeader``) rather than a
    /// literal at the compose site.
    case autovisorEvent
    /// Text description of a screenshot, produced by the Vision model for a main model that
    /// cannot see images (`+ComputerUse`'s describe-then-tell path).
    ///
    /// Ordinary CONTENT rather than a system notice — it is the only record of what the model
    /// was actually shown, so it renders as a normal bubble instead of a one-line row.
    case screenDescription
    /// The app's own record that a context-compaction epoch happened on this step: the
    /// wire was replaced by its pinned head plus a summary seed
    /// (`CompactionPolicy.compactedWire`), and this row says by how much.
    ///
    /// **Display-only, and structurally so.** The seed itself is a `.user` turn on the
    /// WIRE, written by the policy; this context never reaches a wire at all. The two
    /// must stay separate: the model reads the summary as its own memory, while the
    /// human needs a row that names the before/after numbers and holds the summary text
    /// for inspection — a fact the model has no use for and would only re-narrate.
    ///
    /// Rendered as a collapsed one-line system notice
    /// (`SystemNoticePresentation`), the shape already used for every other
    /// app-authored bookkeeping row.
    case compaction
    /// The app's directive sent in PLACE of an answer: the Supervisor pressed
    /// `[ Ask as form ]`, and the parked role was told to re-ask its question as a
    /// questionnaire (`SupervisorQuestionnaireRequest.directive`).
    ///
    /// It travels the answer channel because that is the only channel a parked step has —
    /// the tool result of its own `ask_supervisor` — and it RESOLVES the park
    /// (`resolvesSupervisorAsk`). What it is not is the Supervisor speaking: the words are
    /// the app's, and wearing `.supervisorAnswer` made the feed draw "The question was not
    /// answered" as a checkmarked human reply inside the asked card, i.e. the human telling
    /// the role its own question went unanswered.
    ///
    /// So it renders as a one-line system notice instead, and the asked card yields to it
    /// entirely (`ActivityFeedBuilder` emits no Q&A card for a park this resolved) — the
    /// `$ ask_supervisor` row plus a `# system: form request` row is the whole record, and
    /// the second is the one that says what happened.
    case questionnaireRequest
    /// The app's own notice to the PERSON about how a step is running — today the role-override
    /// pre-flight's two notes: the override's server did not answer as itself and the step runs
    /// on the global config (`LLMExecutionService.preflightFallbackNote`), or the override's
    /// address is not a URL (`preflightInvalidURLNote`). Both name the address, which is exactly
    /// what the person needs to see and what a model must never read.
    ///
    /// **Never sent, and dropped wherever a model's conversation is rebuilt from the display
    /// record** (`isForThePersonOnly`). Until 2026-11-30 the notes were untagged `.system` turns:
    /// the activity feed shows no `.system` turn, so the person saw them only in
    /// `conversation_log.md`, while the degraded replay (`ConversationReplay`) and the delegated
    /// Supervisor exchange's seed (`DelegatedSupervisorAnswerService.buildSeed`) handed them —
    /// address included — to a model (DEBTS D-B42).
    ///
    /// Rendered as a collapsed one-line system notice (`SystemNoticePresentation`), the row the
    /// feed draws for every other app-authored bookkeeping turn.
    case personNotice

    /// Is a turn carrying this context text the app wrote for the PERSON and for no model — never
    /// sent, and dropped by every reader that hands a model the display record (the degraded
    /// replay, `ConversationReplay.rebuildFromDisplayRecord`; the delegated Supervisor exchange's
    /// seed, `DelegatedSupervisorAnswerService.buildSeed`)? One answer both readers take, so a
    /// person-only context added later cannot reach a model through the one that forgot it.
    ///
    /// `true` for the retry-status note (`.serverError`, display-only by its own contract), the
    /// compaction record (its wire counterpart is the seed the policy wrote INTO the transcript),
    /// the `update_scratchpad` acknowledgement (display-only since it stopped shipping), and the
    /// app's notices to the person (`.personNotice`). Not the delegation Q/A pairs: they are an
    /// exchange a model took part in, which the delegated exchange's seed keeps on purpose — the
    /// degraded replay drops them for a reason of its own.
    ///
    /// Exhaustive on purpose — no `default`: a missed member hands a model the person's text; a
    /// spurious one takes from a model a turn it was sent.
    var isForThePersonOnly: Bool {
        switch self {
        case .serverError, .compaction, .toolAcknowledgement, .personNotice:
            return true
        case .consultation, .meeting, .changeRequest, .supervisorAnswer, .supervisorMessage,
             .supervisorFeedback, .delegatedQuestion, .delegationEscalation,
             .loopCorrection, .retryNudge, .runtimeWarning, .autovisorEvent,
             .screenDescription, .questionnaireRequest:
            return false
        }
    }

    /// Did this turn PUSH information at the model that no tool call of its own asked for?
    ///
    /// The loop detectors treat such a turn as an INFORMATION BOUNDARY: a repeat the model
    /// returns to after being told something is a reaction, a repeat with nothing between is
    /// a loop. The in-step half marks it on the next tracked call
    /// (`ToolCallTracker.TrackedCall.informationEpoch`); the committed half folds its
    /// timestamp into the tool-call scan's cutoff (`LoopScanner.scanCommitted`). Without it,
    /// the prescribed reaction to being told a task changed — re-checking it — read as
    /// "identical arguments N times and the state isn't changing" one turn after the model
    /// was told the state changed.
    ///
    /// **The discriminator is UNSOLICITED, not "the world moved".** Two contexts qualify, and
    /// both arrive through the queued-message pipeline: `.supervisorMessage` — a queued
    /// Supervisor turn (human steering, `message_task`) or a parent role's `forward_to_team`
    /// injected into a child — and `.autovisorEvent`, the app's mid-review notice that folder
    /// state moved while the manager was reviewing. Nobody in the conversation asked for
    /// either.
    ///
    /// `.autovisorEvent` is the one SYSTEM-authored context on this side, and it does not
    /// self-immunize the way the others would: the app composes it from folder state on a
    /// cadence the manager does not control, so a manager spinning on `task_status` cannot
    /// manufacture a boundary by spinning. That is exactly the property the paragraph below
    /// demands of anything counted here, and exactly what `.toolAcknowledgement` and
    /// `.runtimeWarning` lack — each of those is stamped strictly after the call that
    /// produced it.
    ///
    /// Every other content-bearing context is the ANSWER TO A TOOL CALL THE MODEL MADE, and
    /// `commitCollaborationOutcome` / `recordAutoSupervisorAnswer` append it to the same
    /// step's conversation stamped strictly AFTER that call. Counting those would be
    /// self-immunizing: a model spinning on `ask_teammate` with identical arguments produces
    /// a fresh `.consultation` boundary with every repeat, the committed scan then drops
    /// every call before the newest one, and the trailing run is pinned at 1 — i.e. the
    /// detector could never fire again for `ask_teammate`, `request_team_meeting`,
    /// `request_changes` or an auto-answered `ask_supervisor`. Their own tool call already
    /// sits in the sequence; when the repeat is some OTHER tool it breaks the run there, and
    /// when the repeat IS that tool there is nothing to excuse.
    ///
    /// `.delegatedQuestion` / `.delegationEscalation` are excluded for the same reason from
    /// the other side: they are stamped into the PARENT's conversation by a delegated CHILD,
    /// at a cadence the parent does not control, and would mask a parent looping on
    /// `delegate_to_team`.
    ///
    /// **`.supervisorFeedback` is `false` even though a human wrote it**, which is the answer
    /// most likely to be re-derived wrongly, so: the discriminator above is the ARRIVAL
    /// MECHANISM, not the speaker. `.supervisorAnswer` is a human too and is `false`; the
    /// `true` pair is defined by "came through the queued-message pipeline", and a revision
    /// comment does not — it is appended by the step's own re-entry. It is the
    /// `.delegatedQuestion` shape: a third party stamps it into the watched role's
    /// conversation. That third party is very often the Autovisor manager
    /// (`AutovisorHandlers`' `manage_role` → `NTMSOrchestrator.requestRevision`), which
    /// matters because the boundary has TWO consumers and the second one is not a log line:
    /// `ConversationInformationBoundary.lastArrival` is read by `NTMSOrchestrator+Streaming`
    /// (the in-run detector) AND by `AutovisorStuckEvaluator`, whose verdict drives
    /// `restart_role`. Counting it `true` would let a manager reset its own managed role's
    /// loop cutoff by re-requesting changes — the cross-agent form of the self-immunization
    /// this list exists to prevent. It also buys nothing: `resetStepForRevision` retains the
    /// pre-revision history, which `LoopScanner.scanCommitted`'s cutoff already excludes by
    /// recency.
    ///
    /// **`.retryNudge` on the `false` side is load-bearing**: the repetition warning is
    /// persisted with exactly that context, so calling it unsolicited information would let
    /// the detector reset itself with its own warning — it would fire once and then never
    /// again for as long as the model kept looping.
    ///
    /// `.toolAcknowledgement` / `.runtimeWarning` / `.screenDescription` are `false` for the
    /// self-immunizing reason above: each is stamped strictly AFTER the call that produced it
    /// (`update_scratchpad`, `screen_capture`), so counting one would let a model spinning on
    /// that very tool refresh its own cutoff with every repeat.
    ///
    /// Exhaustive on purpose — no `default`. A context added later must be classified by
    /// whoever adds it; the compiler asks, because either answer is silently wrong for the
    /// other kind (a missed boundary blames the model for reacting to news; a spurious one
    /// lets a real spin run forever — and if it is spurious on a context the model itself
    /// produces, it disables the detector for that tool permanently).
    var carriesUnsolicitedInformation: Bool {
        switch self {
        case .supervisorMessage, .autovisorEvent:
            return true
        case .consultation, .meeting, .changeRequest, .supervisorAnswer,
             .supervisorFeedback,
             .delegatedQuestion, .delegationEscalation,
             .serverError, .loopCorrection, .retryNudge,
             .toolAcknowledgement, .runtimeWarning, .screenDescription,
             .compaction, .questionnaireRequest, .personNotice:
            return false
        }
    }

    /// Does this turn RESOLVE a parked supervisor ask — the durable record that the question
    /// is no longer owed?
    ///
    /// `StepExecution.activeAskCall` reads "answered" as "a turn like this landed AFTER the
    /// trailing ask", and the feed pairs answer k with park k off the same membership. Both
    /// asked `== .supervisorAnswer` until the app itself gained a way to resolve a park
    /// without answering it (`.questionnaireRequest`), and an equality check there left the
    /// step reading as waiting forever — composer chip, Watchtower inbox and sidebar
    /// indicator all owed an answer nobody could give twice.
    ///
    /// Membership in a SET, then, and not "is it the Supervisor's". Exhaustive on purpose —
    /// no `default`: a context added later must be classified by whoever adds it, because a
    /// missed member wedges the park and a spurious one dismisses a live question.
    var resolvesSupervisorAsk: Bool {
        switch self {
        case .supervisorAnswer, .questionnaireRequest:
            return true
        case .consultation, .meeting, .changeRequest, .supervisorMessage,
             .supervisorFeedback,
             .delegatedQuestion, .delegationEscalation,
             .serverError, .loopCorrection, .retryNudge,
             .toolAcknowledgement, .runtimeWarning, .autovisorEvent,
             .screenDescription, .compaction, .personNotice:
            return false
        }
    }

    private static let displayLabelMap: [MessageSourceContext: String] = [
        .consultation: "consultation",
        .meeting: "meeting",
        .changeRequest: "change request",
        .supervisorAnswer: "supervisor answer",
        .supervisorMessage: "message",
        // Suppressed on the bubble by `rendersAsSupervisorUtterance`, so this entry never
        // reaches the feed. It is here because `displayLabel` falls back to `?? rawValue`,
        // and the fallback is not display-only: `ConversationTranscriptRenderer` writes the
        // label into `conversation_log.md`, a per-run audit artifact diffed against
        // `network_log.jsonl`. A missing row would put camelCase on disk.
        .supervisorFeedback: "supervisor feedback",
        .delegatedQuestion: "delegated question",
        .delegationEscalation: "escalation",
        .loopCorrection: "loop correction",
        .retryNudge: "retry",
        .toolAcknowledgement: "note",
        .runtimeWarning: "warning",
        .autovisorEvent: "event",
        .screenDescription: "screen description",
        .compaction: "compaction",
        .questionnaireRequest: "form request",
        .personNotice: "notice",
    ]

    var displayLabel: String { Self.displayLabelMap[self] ?? rawValue }

    /// Does this turn render in the activity feed as the Supervisor's OWN utterance —
    /// `› Supervisor` header with no secondary `(source)` label, and the filled bubble
    /// (`Colors.surfaceElevated`) that matches the initial task brief?
    ///
    /// Covers all three Supervisor-authored contexts (`.supervisorMessage`,
    /// `.supervisorFeedback`, `.supervisorAnswer`) so every Supervisor bubble that reaches
    /// `MessageBubbleView` shares one visual treatment — including already-persisted
    /// `.supervisorAnswer` turns from Autovisor idle parks (`wait_for_events`) and
    /// re-parked escalations. Exhaustive so any new context is classified explicitly.
    ///
    /// ``LLMMessage/sourceAttribution`` still retains `"supervisor answer"` for
    /// `.supervisorAnswer` so `conversation_log.md` audit transcripts keep distinguishing
    /// answer turns from queued messages; `MessageBubbleView.headerAttribution` suppresses
    /// the context word in the feed header while preserving the author mark.
    var rendersAsSupervisorUtterance: Bool {
        switch self {
        case .supervisorMessage, .supervisorFeedback, .supervisorAnswer:
            return true
        case .consultation, .meeting, .changeRequest,
             .delegatedQuestion, .delegationEscalation,
             .serverError, .loopCorrection, .retryNudge,
             .toolAcknowledgement, .runtimeWarning, .autovisorEvent,
             .screenDescription, .compaction, .questionnaireRequest, .personNotice:
            return false
        }
    }

    /// May this turn's body carry `## Attached Files` / `## Clipped Text` marker sections
    /// that the feed should lift into thumbnail cards?
    ///
    /// Only the surfaces that COMPOSE such markers qualify — the Quick Capture composer
    /// (queued chat, `forward_to_team`) and the Supervisor answer sheet. It is not a
    /// cosmetic flag: `ActivityFeedBuilder.stripAttachedFiles` truncates the body at the
    /// first marker, so turning it on for a context whose text merely QUOTES the heading
    /// deletes everything after it. `.supervisorFeedback` is off for exactly that reason —
    /// `RevisionSheet` / `CorrectRoleSheet` are text-only and there is no
    /// `revisionCommentAttachmentPaths` to make a marker mean anything.
    ///
    /// Both readers — the feed (`TeamActivityFeedView+Streaming.resolveBubbleInputs(message:streaming:)`) and
    /// `conversation_log.md` (`ConversationTranscriptRenderer`) — go through this property.
    /// They used to disagree: the feed covered `.supervisorAnswer`, the transcript did not,
    /// so an answer carrying markers rendered as cards on screen and as raw marker text on
    /// disk.
    var mayEmbedAttachmentMarkers: Bool {
        switch self {
        case .supervisorMessage, .supervisorAnswer:
            return true
        default:
            return false
        }
    }

    /// Attribution markers this context prepends to its WIRE content, longest-lived form
    /// first. Empty for contexts that send their body bare.
    ///
    /// The markers exist for the model — on a flattened wire (both providers merge
    /// consecutive user-side turns) they are what separates a Supervisor turn from the tool
    /// result above it. The bubble already names the speaker, so `displayContent` strips
    /// them; driving that from one table is what keeps a new prefix from reaching the feed
    /// just because someone forgot an arm.
    var attributionPrefixes: [String] {
        switch self {
        case .supervisorMessage:
            // Legacy forms after the live one: the colon-label line (until 2026-09-06) and
            // the single-line form before it. Messages persisted by earlier builds still
            // render cleanly after upgrade.
            return [Self.supervisorMessagePrefix, "Supervisor:\n", "Supervisor: "]
        case .supervisorAnswer:
            // Composed form FIRST, and it is not hypothetical: `correctRole` Branch A (the
            // role was waiting on `ask_supervisor` when it paused) routes the correction
            // through `answerSupervisorQuestion` with the feedback marker already attached,
            // so the persisted body reads `Supervisor answer: Supervisor Feedback: …`.
            // Stripping only the outer one left the inner marker on screen — the same leak
            // this table exists to close, one branch over.
            return [Self.supervisorAnswerPrefix + Self.supervisorFeedbackPrefix,
                    Self.supervisorAnswerPrefix]
        case .supervisorFeedback:
            return [Self.supervisorFeedbackPrefix]
        default:
            return []
        }
    }

    /// Shared attribution marker prepended to queued Supervisor turns and to a restart
    /// comment. Single source of truth so the write sides
    /// (`NTMSOrchestrator.consumeQueuedSupervisorMessage`, `restartRole`) and the read side
    /// (`LLMMessage.displayContent`) can't drift on rename.
    ///
    /// A `## ` heading, not a `Supervisor:` label line: every system prompt this turn is
    /// injected under sections with `## `, and R1.3.2 allows one marker family per rendered
    /// conversation — the colon line was the one bare label left on the wire (2026-09-06).
    static let supervisorMessagePrefix = "## Supervisor\n"

    /// Attribution marker prepended to supervisor ANSWER turns (`.supervisorAnswer`).
    /// Single source of truth across the write sides
    /// (`StepMessagingService.answerSupervisorQuestion`, the auto-answer append in
    /// `LLMExecutionService+ToolLoopState`, the stateless rebuild in `PromptBuilder`)
    /// and the read sides (`LLMMessage.displayContent`, the answered-notification
    /// extraction in `ActivityFeedBuilder.emitItems`).
    static let supervisorAnswerPrefix = "Supervisor answer: "

    /// Attribution marker for revision/correction feedback turns. `step.revisionComment`
    /// holds the RAW text; this prefix is attached exactly once where the feedback
    /// reaches the LLM — at the stateful send site (`LLMExecutionService+StepLifecycle`)
    /// or baked into the single `StepMessage` copy that the stateless rebuild relays
    /// (`PromptBuilder` reads `step.messages`). Single source of truth across the
    /// write sites (`requestRevision`, `correctRole`) and the send site.
    ///
    /// The feedback text has THREE homes and only one of them is tagged: `revisionComment`
    /// holds it raw, `step.messages` holds the prefixed `StepMessage` the stateless rebuild
    /// relays (a `StepMessage` has no `sourceContext` field at all), and `llmConversation`
    /// holds the ``supervisorFeedback``-tagged `LLMMessage` the activity feed renders. So the
    /// case governs DISPLAY only — the marker itself still ships on the wire from both send
    /// sites, unchanged.
    static let supervisorFeedbackPrefix = "Supervisor Feedback: "

    /// Delimiters wrapping a `.loopCorrection` turn (`LoopRecoveryPolicy.retryWithNudge`).
    ///
    /// **Wire-side purpose.** Both providers FLATTEN consecutive user-side turns into one
    /// message (`OllamaClient.buildRequest` joins them with a blank line; the LM Studio
    /// builder renders the same flat shape), and the correction is appended where the
    /// looping generation was DISCARDED — so nothing assistant-side separates it from the
    /// preceding `[Tool Result]` block and it would arrive as a trailing paragraph of that
    /// block rather than as a turn of its own. Delimiting in the TEXT fixes both providers
    /// at once; changing the merge would not — many chat templates render or drop
    /// consecutive user messages badly, and diverging the two wire builders is its own bug
    /// source. (No `handleNoToolCalls` nudge needs delimiters: each is appended
    /// AFTER `processStreamingResult` has committed the assistant turn, which separates them.)
    ///
    /// **Why they live here** rather than on the policy that writes them: they are a
    /// contract between a wire writer and a display reader — `displayContent` strips them
    /// so the feed's one-line row is the correction's opening sentence and not a decorative
    /// separator. One constant, both sides derived from it (CLAUDE.md #117); Domain cannot
    /// reach into `Services/` for the writer's copy. Same reason `supervisorMessagePrefix`
    /// and `supervisorAnswerPrefix` are here.
    ///
    /// The PERSISTED content keeps them: `ConversationReplay.rebuildFromDisplayRecord` reads
    /// the raw `content` and `.loopCorrection` is the one system notice that really was sent,
    /// so stripping at the write side would make the replayed wire diverge from the live one.
    static let loopCorrectionBlockOpen = "--- LOOP CORRECTION ---"
    static let loopCorrectionBlockClose = "--- END LOOP CORRECTION ---"

    /// Opening line of an `.autovisorEvent` notice
    /// (`NTMSOrchestrator.composeAutovisorEventNotice`).
    ///
    /// **Wire-side purpose.** The notice ships UNMARKED — no `Supervisor:` badge, matching
    /// every other system notice — and both providers flatten consecutive user-side turns,
    /// so this line is the only thing telling the manager where the app stopped relaying a
    /// human and started reporting folder state. It is not decoration and is never stripped
    /// from `content`: `ConversationReplay` replays the persisted text verbatim, and unlike
    /// `.serverError` this notice really was sent.
    ///
    /// **Display-side purpose.** `SystemNoticePresentation` skips it when building the
    /// collapsed row's one-line preview, so the glance shows the first bullet (what actually
    /// happened) instead of a banner the row's own `system: event` label already states.
    ///
    /// One constant, both sides derived from it (CLAUDE.md #117) — same reason
    /// `supervisorMessagePrefix` and the loop-correction delimiters live here rather than on
    /// the `Services/` type that writes them, which `Domain` cannot reach.
    static let autovisorEventNoticeHeader =
        "Event update while you are reviewing — new since this pass started:"

    /// Normalizes incoming feedback to its RAW form: trims whitespace and strips a
    /// leading ``supervisorFeedbackPrefix`` if the author already included one — the
    /// Autovisor's LLM sees the prefixed pattern in conversation history and can emit
    /// it inside the `comment` argument; legacy `revisionComment` values persisted by
    /// pre-fix builds carry it too. Idempotent, so every prefix-attaching site can
    /// apply it unconditionally without double-stripping user text.
    static func rawFeedback(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // Match the marker without its trailing space: the outer trim can eat that
        // space when the prefix arrives bare ("Supervisor Feedback:"), and model
        // emissions sometimes omit it ("Supervisor Feedback:text").
        let bareMarker = supervisorFeedbackPrefix.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix(bareMarker) else { return trimmed }
        return String(trimmed.dropFirst(bareMarker.count))
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - LLM Role

/// OpenAI-compatible role for LLM conversation messages.
nonisolated enum LLMRole: String, Codable, Hashable {
    case system
    case user
    case assistant
    case tool
}

// MARK: - LLM Message

/// Represents a single message in the LLM conversation (full prompts sent to the model).
nonisolated struct LLMMessage: Codable, Identifiable, Hashable {
    var id: UUID
    var createdAt: Date
    var role: LLMRole
    var content: String
    /// Reasoning / thinking content from the LLM (e.g. reasoning_content from DeepSeek/QwQ).
    var thinking: String?
    /// The originating role for injected messages (e.g. teammate consultation responses).
    /// When set, views use this for avatar/title instead of inferring from ``role``.
    var sourceRole: Role?
    /// How this message was produced (consultation, meeting, etc.).
    var sourceContext: MessageSourceContext?
    /// Display label of the external agent that authored this message via hosted MCP
    /// (`message_task`, `answer_task_question`, `manage_role(action: "request_changes" | "correct")`).
    /// `nil` for human utterances, built-in Autovisor manager turns, and runtime/role turns.
    /// UI and `conversation_log.md` only — never included in wire prompts sent to local models.
    var authorLabel: String?
    /// Who wrote a Supervisor turn (`.supervisorAnswer`, `.supervisorMessage`,
    /// `.supervisorFeedback`), recorded on the turn itself (DEBTS D-M15): `true` — an automated
    /// path standing in for the person (the Autovisor — the built-in manager, or an external
    /// agent named by `authorLabel` — the team's auto-answer under `.autonomous`, a delegating
    /// parent role); `false` — the person.
    ///
    /// `nil` on every other turn, and on a Supervisor turn persisted before 2026-11-07, which did
    /// not record its author. Readers resolve that case the way they did before
    /// (`StepExecution.supervisorTurnWasAutomated`), so an old run renders as it always did.
    /// The step-level fields (`supervisorAnswerWasAuto`,
    /// `revisionCommentIsFromAutomatedSupervisor`) describe only the latest answer or revision,
    /// and a step's history mixes answerers — which is why the fact lives here. UI and
    /// `conversation_log.md` only, like `authorLabel`: never on the wire.
    var isFromAutomatedSupervisor: Bool?

    enum CodingKeys: String, CodingKey {
        case id, createdAt, role, content, thinking, sourceRole, sourceContext, authorLabel
        case isFromAutomatedSupervisor
    }

    /// The empty `.assistant` turn `beginStreaming` puts at the tail before every attempt, until
    /// the attempt commits what it streamed: not yet anything the model said. A failed attempt
    /// leaves it behind (`TaskMutationService.applyRetryNotice` drops it), and while a retry is in
    /// flight it stands after the retry notice.
    var isStreamingPlaceholder: Bool {
        role == .assistant && content.isEmpty && (thinking?.isEmpty ?? true)
    }

    /// What the feed and `conversation_log.md` call an automated Supervisor turn that no external
    /// agent signed — the built-in Autovisor manager, the team's auto-answer, a delegating parent.
    /// The word inside the header's agent mark (`AUTO`), the answer card's `answered by auto`
    /// byline, the transcript's `answer (auto)`, and the author of a task the built-in Autovisor
    /// created (`TaskOrigin.authorLabel`).
    static let automatedSupervisorLabel = "auto"

    init(
        id: UUID = UUID(),
        createdAt: Date = MonotonicClock.shared.now(),
        role: LLMRole,
        content: String,
        thinking: String? = nil,
        sourceRole: Role? = nil,
        sourceContext: MessageSourceContext? = nil
    ) {
        self.init(
            id: id,
            createdAt: createdAt,
            role: role,
            content: content,
            thinking: thinking,
            sourceRole: sourceRole,
            sourceContext: sourceContext,
            authorLabel: nil
        )
    }

    init(
        id: UUID = UUID(),
        createdAt: Date = MonotonicClock.shared.now(),
        role: LLMRole,
        content: String,
        thinking: String? = nil,
        sourceRole: Role? = nil,
        sourceContext: MessageSourceContext? = nil,
        authorLabel: String?,
        isFromAutomatedSupervisor: Bool? = nil
    ) {
        self.id = id
        self.createdAt = createdAt
        self.role = role
        self.content = content
        self.thinking = thinking
        self.sourceRole = sourceRole
        self.sourceContext = sourceContext
        self.authorLabel = authorLabel
        self.isFromAutomatedSupervisor = isFromAutomatedSupervisor
    }

    /// The two facts a turn's header states about where it came from, kept apart: what kind of
    /// turn it is (`context` — `consultation`, `supervisor answer`, …) and who wrote it when that
    /// was not the person (`author` — an external agent's label, or `auto`).
    ///
    /// Apart because the feed draws them differently — the context in parentheses, the author as
    /// the agent mark `TerminalStatusBadge.agent` that the Supervisor's task card wears. Until
    /// 2026-11-08 the two were one string, and a header handed one string could only print it one
    /// way: a signed turn read `Supervisor (Claude Code)` under a task card marked
    /// `[CLAUDE CODE]`. Text output joins them again through ``merged`` (CLAUDE.md #389).
    nonisolated struct SourceAttribution: Equatable, Sendable {
        let context: String?
        let author: String?

        static let none = SourceAttribution(context: nil, author: nil)

        /// The single string `conversation_log.md` prints in parentheses: the context, then the
        /// author, joined by ` · `.
        var merged: String? {
            switch (context, author) {
            case let (context?, author?): return "\(context) · \(author)"
            case let (context?, nil): return context
            case let (nil, author?): return author
            case (nil, nil): return nil
            }
        }
    }

    /// Where this turn came from, for its header — see ``SourceAttribution``. The only place
    /// these rules live; ``sourceContextDisplayLabel`` is this, joined.
    var sourceAttribution: SourceAttribution {
        let author = resolvedAuthorLabel
        // Unprompted Supervisor utterances carry no secondary "(message)" /
        // "(supervisor feedback)" label in either the feed or `conversation_log.md` — the
        // avatar + role name already convey the context; only the author when not the person.
        // Derived from `rendersAsSupervisorUtterance && !resolvesSupervisorAsk` (both exhaustive
        // switches on `MessageSourceContext`) so the decision stays on the enum value instead of
        // a hand-written `==` list (CLAUDE.md #51): `.supervisorAnswer` retains
        // `"supervisor answer"` here for `conversation_log.md`, while
        // `MessageBubbleView.headerAttribution` suppresses it in the feed bubble.
        if let context = sourceContext {
            return attribution(for: context, author: author)
        }
        if role == .user && sourceRole == nil {
            // A bare user turn is the person's `input` unless someone else signed it.
            return author.map { SourceAttribution(context: nil, author: $0) }
                ?? SourceAttribution(context: "input", author: nil)
        }
        if sourceRole != nil { return SourceAttribution(context: "consultation", author: nil) }
        return SourceAttribution(context: nil, author: author)
    }

    private var resolvedAuthorLabel: String? {
        let trimmedAuthor = authorLabel?.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedAuthor?.isEmpty == false { return trimmedAuthor }
        // An automated Supervisor turn no agent signed still says it was not the person.
        return isFromAutomatedSupervisor == true ? Self.automatedSupervisorLabel : nil
    }

    private func attribution(for context: MessageSourceContext, author: String?) -> SourceAttribution {
        if context.rendersAsSupervisorUtterance && !context.resolvesSupervisorAsk {
            return SourceAttribution(context: nil, author: author)
        }
        // The red bubble + self-describing content already convey "server error";
        // a "(serverError)" label would be redundant noise.
        if context == .serverError { return .none }
        return SourceAttribution(context: context.displayLabel, author: author)
    }

    /// ``sourceAttribution`` joined into one string (`supervisor answer · Claude Code`) — the
    /// form `conversation_log.md` prints in parentheses after the role name. Text output only:
    /// the feed reads the two halves apart, because it draws them differently.
    var sourceContextDisplayLabel: String? {
        sourceAttribution.merged
    }

    /// Content ready for rendering in the activity feed: the persisted body with its
    /// wire-side attribution marker removed.
    ///
    /// The markers exist so the LLM can identify the speaker when the turn lands in a
    /// combined `input` string alongside tool results and memory blocks, but the bubble
    /// already shows the role name above, so on screen they are redundant noise. Which
    /// marker belongs to which context is stated once, on
    /// ``MessageSourceContext/attributionPrefixes`` — a context that grows a marker and
    /// forgets an arm here is the defect that let `"Supervisor Feedback: "` render for as
    /// long as it did.
    ///
    /// `.loopCorrection` is the one context whose framing is not a leading prefix: it is
    /// wrapped in delimiters addressed to the provider, stripped by their own helper.
    var displayContent: String {
        if sourceContext == .loopCorrection {
            return Self.strippingLoopCorrectionBlock(content)
        }
        for prefix in sourceContext?.attributionPrefixes ?? [] {
            // `.anchored` match rather than `hasPrefix` + `dropFirst(prefix.count)`: the
            // range comes back from the same single pass, so the marker's length is never
            // counted. `String.count` walks graphemes, and these bodies are whole
            // conversation turns.
            guard let marker = content.range(of: prefix, options: .anchored) else { continue }
            return String(content[marker.upperBound...])
        }
        return content
    }

    /// Removes the wire-side framing from a `.loopCorrection` body.
    ///
    /// The markers are addressed to the PROVIDER (see
    /// ``MessageSourceContext/loopCorrectionBlockOpen``), and the feed row that renders this
    /// turn is already labelled `system: loop correction` — so leaving them in made
    /// `SystemNoticePresentation.previewLine`, which takes the first non-empty line, reduce the
    /// row to `--- LOOP CORRECTION ---`: a preview that duplicated its own label and carried
    /// nothing else.
    ///
    /// Each marker is dropped on its own merit rather than as a pair: a body carrying only one
    /// of them should lose that one. Line-based, so a body of nothing but markers collapses to
    /// empty (the row then renders label-only) and a body carrying neither is returned
    /// unchanged — which is also what makes it idempotent, and what keeps corrections persisted
    /// before the block existed rendering as they always did.
    private static func strippingLoopCorrectionBlock(_ content: String) -> String {
        var lines = content.components(separatedBy: .newlines)
        if lines.first?.trimmingCharacters(in: .whitespaces)
            == MessageSourceContext.loopCorrectionBlockOpen {
            lines.removeFirst()
        }
        if lines.last?.trimmingCharacters(in: .whitespaces)
            == MessageSourceContext.loopCorrectionBlockClose {
            lines.removeLast()
        }
        return lines.joined(separator: "\n")
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(UUID.self, forKey: .id)
        self.createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? MonotonicClock.shared.now()
        // Decode as String for backward compatibility, then convert to LLMRole
        let roleString = try c.decode(String.self, forKey: .role)
        self.role = LLMRole(rawValue: roleString) ?? .user
        self.content = try c.decode(String.self, forKey: .content)
        self.thinking = try c.decodeIfPresent(String.self, forKey: .thinking)
        self.sourceRole = try c.decodeIfPresent(Role.self, forKey: .sourceRole)
        // Decode tolerantly (string + rawValue lookup, same as `role` above): an
        // unknown context raw — e.g. a case added by a newer build, read after a
        // downgrade — degrades to `nil` instead of throwing and failing the whole
        // message (and the step / task) to decode.
        let sourceContextRaw = try c.decodeIfPresent(String.self, forKey: .sourceContext)
        let decodedContext = sourceContextRaw.flatMap(MessageSourceContext.init(rawValue:))
        self.sourceContext = Self.normalizingLegacyContext(
            decodedContext, sourceRole: self.sourceRole, content: self.content)
        self.authorLabel = try c.decodeIfPresent(String.self, forKey: .authorLabel)
        self.isFromAutomatedSupervisor = try c.decodeIfPresent(Bool.self, forKey: .isFromAutomatedSupervisor)
    }

    /// Re-tags revision feedback persisted before ``MessageSourceContext/supervisorFeedback``
    /// existed, so an already-recorded run re-renders as the Supervisor's own utterance
    /// instead of keeping the `(change request)` label and the leaked `Supervisor Feedback: `
    /// prefix. Re-encoding persists the corrected tag, so it converts on first mutation.
    ///
    /// **Three gates, not one.** `.changeRequest` alone is wrong — the case is still live for
    /// the `request_changes` team-vote outcome. `sourceRole == .supervisor` alone is not
    /// enough either, and the reason is worth stating: the field is reachable by the MODEL
    /// (`ask_teammate`'s `teammate` argument is a raw string resolved through
    /// `Role.builtInRole(for:) ?? .custom(id:)`), and `Role.fromDefinition` carries a legacy
    /// `id == "supervisor"` branch that diverges from the `isSupervisor` predicate the engine
    /// actually excludes on (CLAUDE.md #91). The content gate removes the dependency on both:
    /// the vote outcome's body is prose ("Change request APPROVED by team vote…") and never
    /// carries this marker, while the revision branch always writes it.
    ///
    /// Scope: LIVE runs re-render `conversation_log.md` on their next turn; a frozen run's
    /// log on disk keeps the old label, since nothing re-renders it without a mutation.
    private static func normalizingLegacyContext(
        _ context: MessageSourceContext?,
        sourceRole: Role?,
        content: String
    ) -> MessageSourceContext? {
        guard context == .changeRequest,
              sourceRole == .supervisor,
              content.hasPrefix(MessageSourceContext.supervisorFeedbackPrefix)
        else { return context }
        return .supervisorFeedback
    }
}
