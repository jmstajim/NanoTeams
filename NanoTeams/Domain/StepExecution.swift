import Foundation

nonisolated struct StepExecution: Codable, Identifiable, Hashable {
    /// Prefix used when a failure note is recorded into `messages` (see
    /// `LLMExecutionService.completeStepFailure`). The full line is
    /// `"\(llmErrorNotePrefix): <reason>"`. Single source of truth so the
    /// activity feed can reverse-extract the reason for the failed-step bubble
    /// without a drifting literal.
    static let llmErrorNotePrefix = "LLM error"

    /// The reason the step failed, read back out of its last `llmErrorNotePrefix` note
    /// (`completeStepFailure` writes it — the LLM-error, tool-failure and supervisor-persist-failure
    /// paths all share the prefix), prefix stripped; `nil` when no such note exists.
    ///
    /// The DURABLE record of a failure: the failed-step bubble reads it, and so does the headless
    /// runner's result, which until 2026-11-30 read `NTMSOrchestrator.lastErrorMessage` — a
    /// single-shot slot (CLAUDE.md Swift Style #5) that held nothing ("Engine failed") or an
    /// earlier, unrelated banner.
    var failureReason: String? {
        let prefix = "\(Self.llmErrorNotePrefix): "
        guard let note = messages.last(where: { $0.content.hasPrefix(prefix) }) else { return nil }
        let reason = String(note.content.dropFirst(prefix.count))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return reason.isEmpty ? nil : reason
    }

    /// The role ID that owns this step (e.g., "faang_team_software_engineer").
    var id: String
    var role: Role
    var title: String

    /// Lightweight expectation snapshot for this run (artifact names).
    var expectedArtifacts: [String]

    var status: StepStatus
    var createdAt: Date
    var updatedAt: Date
    /// Set exactly once when step transitions to `.done` or `.failed`. Never modified after.
    var completedAt: Date?

    var messages: [StepMessage]
    var artifacts: [Artifact]

    /// Structured tool calls captured from OpenAI-compatible responses.
    ///
    /// CLOSED writer list — `AskCallIndex` validates its cached positions by
    /// `(count, last id)` alone, which is sound only while every writer either
    /// APPENDS, changes the COUNT, or replays identical content. Today's writers:
    /// `TaskMutationService.appendToolCall` (the only appender);
    /// `StepExecution.reset()` (→ `[]`); `TaskStreamStore` log-desync truncation
    /// (`prefix(keep)`) and its hydrate replay (`replayByID` — appends an unseen
    /// id, overwrites a seen id in place with the later record for the SAME id);
    /// `NTMSRepository+StreamSplit` strip/hydrate (whole-array assignment of
    /// that replay). Four sites write FIELDS of an existing element —
    /// `TaskMutationService.updateToolCallResult` (`resultJSON`/`isError`/
    /// `argumentsJSON`), the delegation and team-generation envelope reflectors
    /// (`LLMExecutionService+DelegateToTeam`, `NTMSOrchestrator+TeamGeneration`)
    /// and `StatusRecoveryService`'s abandoned-delegation heal (`resultJSON`/
    /// `isError`) — none writes `name` or `id`, the two fields the index reads.
    /// `isError` is read too — a refused ask is not a park (`StepToolCall.isRefusedAsk`)
    /// — but off the LIVE array, never from the cache
    /// (`AskCallIndex.parkedPositions(in:)`), which is what keeps the field writers
    /// harmless. Adding a writer — revisit `AskCallIndex.isPrefix`. Both sets are pinned
    /// tree-wide by `AskCallIndexTests.testToolCallsWriterSet_isClosed`
    /// (CLAUDE.md #51): the array/element writers and `&…toolCalls` inout passes
    /// by recorded line, the field writers by written-field set and file set.
    var toolCalls: [StepToolCall]

    /// LLM-managed scratchpad for planning and tracking progress within a step.
    /// Updated via the update_scratchpad tool. Uses markdown with ~~strikethrough~~ for completed items.
    var scratchpad: String?

    /// Teammate consultations during this step (via ask_teammate tool).
    var consultations: [TeammateConsultation]

    /// IDs of team meetings initiated during this step.
    var meetingIDs: [UUID]

    /// Amendments applied to this step (from change requests by other roles).
    var amendments: [StepAmendment]

    /// Whether the assistant requested Supervisor input.
    var needsSupervisorInput: Bool
    var supervisorQuestion: String?
    /// The structured questionnaire behind `supervisorQuestion`, when the role asked one.
    ///
    /// `nil` for every plain `ask_supervisor` — which is every chat-mode turn — so the common
    /// path carries nothing new. `supervisorQuestion` remains the headline in both cases, and
    /// that is what keeps every existing surface (banner, chip label, sidebar preview,
    /// dismissal key) working without learning about forms.
    ///
    /// Stale after an answer, exactly as `supervisorQuestion` is: no surface may read it
    /// without the `hasActiveSupervisorInput` gate.
    var supervisorInquiry: SupervisorInquiry?
    var supervisorAnswer: String?
    /// What the Supervisor decided, per question, when the answer came from a form.
    ///
    /// The prose the model receives is rendered from this and stored in `supervisorAnswer`;
    /// this is the record the activity feed re-renders the answered card from, because prose
    /// cannot say which of three options was picked without being parsed back.
    var supervisorInquiryAnswer: SupervisorInquiryAnswer?

    /// Work-folder-root-relative file paths attached to the supervisor's answer.
    var supervisorAnswerAttachmentPaths: [String]

    /// Whether `supervisorAnswer` was produced by an automated path
    /// (`SupervisorAutoAnswerService`, a delegating parent role, the Autovisor)
    /// rather than typed by the human. Drives the activity feed's
    /// "Auto-answered" badge — the pre-flag heuristic ("team is autonomous ⇒
    /// auto-answered") mislabeled human answers to the Autovisor's idle park.
    var supervisorAnswerWasAuto: Bool = false

    /// Display label of the external agent that supplied `supervisorAnswer` via the
    /// hosted MCP `answer_task_question` tool (`nil` for human answers, the built-in
    /// Autovisor manager, or in-loop auto-answers). Paired with `SupervisorAnswerOrigin.automated`
    /// (`supervisorAnswerWasAuto == true`), so the wire continues to treat the answer as an
    /// automated Supervisor reply while `SupervisorInputCard` can render "Answered by <agent>"
    /// instead of the generic "Auto-answered" badge. Single writer: `StepMessagingService.answerSupervisorQuestion`;
    /// cleared alongside the other answer fields in `setNeedsSupervisorInput`, `recordAutoSupervisorAnswer`,
    /// and `reset()`.
    var supervisorAnswerAuthor: String?

    /// True while an answer is recorded but has NOT yet been handed to the wire.
    ///
    /// `supervisorAnswer` cannot carry this meaning: it is a DISPLAY field the activity
    /// feed reads for the whole life of the step (`ActivityFeedBuilder` renders the
    /// answered Q&A card from it), so it stays set long after the answer reached the
    /// model. Deriving "there is an undelivered answer" from it made
    /// `LLMExecutionService+StepLifecycle`'s supervisor-continuation branch fire on
    /// EVERY later re-entry of the same step — a pause/resume after an answered
    /// question re-appended the identical `ask_supervisor` result envelope, and the
    /// model dutifully executed the instruction a second time.
    ///
    /// Set by every writer of `supervisorAnswer` that expects the wire to receive it;
    /// deliberately NOT set by `recordAutoSupervisorAnswer`, whose in-loop path injects
    /// the answer into the live conversation itself. Consumed inside
    /// `persistWireTranscript` — atomically with the transcript that already contains
    /// the answer, so no crash window can spend the flag while the stored transcript
    /// still lacks it.
    var supervisorAnswerPendingDelivery: Bool = false

    /// Optional Supervisor comment that should be injected as an extra message into the next step.
    var supervisorCommentForNext: String?

    /// Cumulative token usage across all LLM iterations in this step.
    var tokenUsage: TokenUsage?

    /// How full the context window was at the last measurement — what the composer's
    /// indicator renders and what an automatic compaction trigger is derived from on
    /// re-entry. Persisted rather than recomputed because the number the app trusts is
    /// the SERVER's, and a suspended step has no request in flight to ask again.
    var contextFill: ContextFill?

    /// Full LLM conversation (all prompts and responses sent to/from the model).
    var llmConversation: [LLMMessage]

    /// Byte-faithful snapshot of the conversation as last SENT to the model.
    ///
    /// Deliberately NOT ``llmConversation``, which is the DISPLAY record and cannot
    /// double as a replay source: the feed filters it (`ActivityFeedBuilder` skips
    /// `.system` and `.tool`), it carries entries that were never sent (retry notices
    /// tagged `.serverError`, delegation Q/A pairs recorded for visibility), it stores
    /// tool turns in a readable `[CALL] … [RESULT] …` shape rather than the wire shape
    /// and with the RAW result where the wire got the `MemoryTagStore`-tagged form, and
    /// the streaming path mutates it in place.
    ///
    /// This exists so a step that SUSPENDS (Supervisor question, Autovisor idle park,
    /// pause) and later RE-ENTERS continues the same conversation instead of
    /// re-synthesizing one. Re-synthesis through `PromptBuilder` drops every tool call
    /// and tool result — on a stateless provider that means the model wakes with no
    /// memory of the work it already did, and on any provider it destroys the server's
    /// prompt-prefix cache because the resent prefix no longer matches.
    ///
    /// Written at every suspend/terminal arm; replayed append-only on re-entry.
    /// Empty for steps persisted before this field existed — those fall back to a
    /// best-effort reconstruction from ``llmConversation``.
    var wireTranscript: [ChatMessage]

    /// The tool-calling protocol this step's conversation was written under, pinned at the
    /// step's FIRST request and read on every re-entry — see `replayToolCallingMode`.
    ///
    /// `nil` for a step that has not sent anything yet: the next entry resolves the mode from
    /// the provider's capability report and pins it here. Cleared by `reset()` with the
    /// transcript it describes; preserved by the retry path, which keeps the transcript.
    ///
    /// A mode is persisted rather than re-resolved because the transcript is byte-faithful to
    /// ONE protocol: a wire holding `<|call|>` envelopes replayed as native `tool_calls` hands
    /// the model calls it never made in that syntax, and a native wire rendered as Harmony text
    /// does the reverse — either way the prefix the server cached is gone and the model's
    /// few-shot changes mid-step.
    var toolCallingMode: ToolCallingMode?

    /// Non-nil when the step is in revision mode (Supervisor requested changes).
    /// Contains the Supervisor's feedback. Cleared when LLM creates a new artifact via `create_artifact`.
    /// While set, `checkArtifactCompleteness` is skipped to prevent premature auto-completion
    /// from artifacts created in the prior execution.
    var revisionComment: String?

    /// Display label of the external agent that submitted `revisionComment` via hosted MCP
    /// `manage_role(action: "request_changes" | "correct")` (`nil` for human or built-in
    /// Autovisor manager). Forwarded to the `.supervisorFeedback` `LLMMessage.authorLabel`
    /// when the step resumes and cleared alongside `revisionComment`.
    var revisionCommentAuthor: String?

    /// Who wrote `revisionComment`: `true` — an automated path, the Autovisor (built-in manager
    /// or external agent); `false` — the person; `nil` — nobody recorded, which is what an
    /// amendment notice is (the team's vote, not a Supervisor's words) and what every revision
    /// persisted before 2026-11-07 is. Forwarded to the `.supervisorFeedback` turn's
    /// `LLMMessage.isFromAutomatedSupervisor` when the step re-enters, because the turn is built
    /// from these fields and not from the request that set them (DEBTS D-M15) — until then only
    /// the external agent's label reached the turn, and the built-in manager's
    /// `request_changes` and `correct` read as the person's words. Set with `revisionComment` by
    /// `requestRevision` and `correctRole`, reset to `nil` by the amendment writers, cleared with
    /// `revisionComment`.
    var revisionCommentIsFromAutomatedSupervisor: Bool?

    /// Written by the repository, read by the repository. Non-nil ⇔ this step's
    /// four stream collections live in `step_log.jsonl` (`NTMSPaths.stepLogJSONL`)
    /// and the embedded arrays in `task.json` are STRIPPED on write; nil ⇔ legacy
    /// task — the embedded arrays remain authoritative and are never migrated in
    /// place (reader-fallback, the `network_log.json` precedent). See
    /// `StepLogCommit` for the desync-resolution table.
    var logCommit: StepLogCommit?

    /// Bundled delegation state for this step. Two previously-flat fields
    /// (`activeDelegationChildID`, `delegationChildIDs`)
    /// were aggregated here so the cross-field invariant
    /// (`activeChildID == nil ∨ activeChildID ∈ history`) can be enforced
    /// structurally instead of by convention. Mutate via `setActiveDelegation` /
    /// `clearActiveDelegation` rather than touching
    /// the inner struct directly. The legacy field names are still available
    /// as read-only computed properties below for back-compat with the many
    /// existing read sites.
    private(set) var delegation: DelegationState

    /// Bundled ancillary-query state for the bottom-of-chain escalation flow.
    /// Only the `question` side is set live (via `setAncillaryQuestion`) when a
    /// delegation chain escalates a question that needs Supervisor input — it's
    /// recorded for diagnostics while the delegation aborts. The `answer` field
    /// persists only for backward-compatible Codable decode of legacy
    /// `ancillaryAnswer` keys; nothing writes it at runtime.
    private(set) var ancillary: AncillaryQuery

    // MARK: - Back-compat read accessors (computed, all delegate to bundles)

    /// Question that bubbled up from a delegated child team's `ask_supervisor`
    /// when the escalation chain bottomed out at the human Supervisor.
    var ancillaryQuestion: String? { ancillary.question }

    /// Human's answer to `ancillaryQuestion`. Legacy Codable field — no live
    /// writer; retained so old `task.json` with this key still round-trips.
    var ancillaryAnswer: String? { ancillary.answer }

    /// Child task ID of the in-flight `delegate_to_team` call from this
    /// step. Set when the handler creates the child task; cleared on any
    /// terminal outcome (success / failure / timeout / Supervisor cancel).
    /// Used by `pauseRun`/`resumeRun` to identify mid-delegation steps so
    /// they can be paused without cancelling the awaiting handler.
    var activeDelegationChildID: Int? { delegation.activeChildID }

    /// Append-only history of every child task this step has delegated to,
    /// in chronological order. Includes the in-flight delegation (if any)
    /// and every completed/failed/timed-out one. Preserved on terminal
    /// cleanup (only `activeChildID` is cleared).
    var delegationChildIDs: [Int] { delegation.history }

    // MARK: - Invariant-enforcing mutators (delegation)

    /// Begins a new active delegation. Appends the child id to history if
    /// not already present, ensuring the invariant `activeChildID ∈ history`.
    /// Idempotent on the same id.
    mutating func setActiveDelegation(childID: Int) {
        delegation.beginActive(childID: childID)
    }

    /// Marks the current delegation terminal: clears `activeChildID`
    /// while preserving the chronological `history`. Use this on
    /// every terminal exit path so the step is ready for a fresh delegation.
    mutating func clearActiveDelegation() {
        delegation.clearActive()
    }

    // MARK: - Invariant-enforcing mutators (ancillary)

    mutating func setAncillaryQuestion(_ question: String?) { ancillary.question = question }

    init(
        id: String,
        role: Role,
        title: String,
        expectedArtifacts: [String] = [],
        status: StepStatus = .pending,
        createdAt: Date = MonotonicClock.shared.now(),
        updatedAt: Date = MonotonicClock.shared.now(),
        completedAt: Date? = nil,
        messages: [StepMessage] = [],
        artifacts: [Artifact] = [],
        toolCalls: [StepToolCall] = [],
        scratchpad: String? = nil,
        consultations: [TeammateConsultation] = [],
        meetingIDs: [UUID] = [],
        amendments: [StepAmendment] = [],
        needsSupervisorInput: Bool = false,
        supervisorQuestion: String? = nil,
        supervisorAnswer: String? = nil,
        supervisorAnswerAttachmentPaths: [String] = [],
        supervisorAnswerWasAuto: Bool = false,
        supervisorAnswerAuthor: String? = nil,
        // `nil` = infer from the answer, the same rule `init(from:)` applies to a
        // `task.json` written before this key existed. Callers that construct a
        // mid-flight step (tests, previews) then keep today's semantics without
        // restating the flag; only an explicit `false` marks it already delivered.
        supervisorAnswerPendingDelivery: Bool? = nil,
        supervisorCommentForNext: String? = nil,
        tokenUsage: TokenUsage? = nil,
        contextFill: ContextFill? = nil,
        llmConversation: [LLMMessage] = [],
        wireTranscript: [ChatMessage] = [],
        revisionComment: String? = nil,
        revisionCommentAuthor: String? = nil,
        revisionCommentIsFromAutomatedSupervisor: Bool? = nil,
        toolCallingMode: ToolCallingMode? = nil,
        ancillaryQuestion: String? = nil,
        ancillaryAnswer: String? = nil,
        activeDelegationChildID: Int? = nil,
        delegationChildIDs: [Int] = []
    ) {
        self.id = id
        self.role = role
        self.title = title
        self.expectedArtifacts = expectedArtifacts
        self.status = status
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.completedAt = completedAt
        self.messages = messages
        self.artifacts = artifacts
        self.toolCalls = toolCalls
        self.scratchpad = scratchpad
        self.consultations = consultations
        self.meetingIDs = meetingIDs
        self.amendments = amendments
        self.needsSupervisorInput = needsSupervisorInput
        self.supervisorQuestion = supervisorQuestion
        self.supervisorAnswer = supervisorAnswer
        self.supervisorAnswerAttachmentPaths = supervisorAnswerAttachmentPaths
        self.supervisorAnswerWasAuto = supervisorAnswerWasAuto
        self.supervisorAnswerPendingDelivery =
            supervisorAnswerPendingDelivery
                ?? Self.inferPendingDelivery(
                    answer: supervisorAnswer,
                    attachmentPaths: supervisorAnswerAttachmentPaths)
        self.supervisorAnswerAuthor = supervisorAnswerAuthor
        self.supervisorCommentForNext = supervisorCommentForNext
        self.tokenUsage = tokenUsage
        self.contextFill = contextFill
        self.llmConversation = llmConversation
        self.wireTranscript = wireTranscript
        self.revisionComment = revisionComment
        self.revisionCommentAuthor = revisionCommentAuthor
        self.revisionCommentIsFromAutomatedSupervisor = revisionCommentIsFromAutomatedSupervisor
        self.toolCallingMode = toolCallingMode
        // Aggregate the four legacy delegation/ancillary parameters into the
        // two structs. The DelegationState init enforces
        // `activeChildID ∈ history`, so callers passing an active id without
        // mentioning it in `delegationChildIDs` get the id appended for free.
        self.delegation = DelegationState(
            activeChildID: activeDelegationChildID,
            history: delegationChildIDs
        )
        self.ancillary = AncillaryQuery(
            question: ancillaryQuestion,
            answer: ancillaryAnswer
        )
    }

    enum CodingKeys: String, CodingKey {
        case id
        case role
        case title
        case expectedArtifacts
        case status
        case createdAt
        case updatedAt
        case completedAt
        case messages
        case artifacts
        case toolCalls
        case scratchpad
        case consultations
        case meetingIDs
        case amendments
        case needsSupervisorInput
        case supervisorQuestion
        case supervisorInquiry
        case supervisorAnswer
        case supervisorInquiryAnswer
        case supervisorAnswerAttachmentPaths
        case supervisorAnswerWasAuto
        case supervisorAnswerAuthor
        case supervisorAnswerPendingDelivery
        case supervisorCommentForNext
        case tokenUsage
        case contextFill
        case llmConversation
        case wireTranscript
        case revisionComment
        case revisionCommentAuthor
        case revisionCommentIsFromAutomatedSupervisor
        case toolCallingMode
        case logCommit
        // New aggregated shape (preferred on encode + decode).
        case delegation
        case ancillary
        // Legacy flat keys (decode-only fallback for files written by
        // builds prior to the I7 refactor; never re-emitted on encode).
        case ancillaryQuestion
        case ancillaryAnswer
        case activeDelegationChildID
        case delegationChildIDs
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.role = try c.decode(Role.self, forKey: .role)
        self.title = try c.decode(String.self, forKey: .title)
        self.expectedArtifacts = try c.decodeIfPresent([String].self, forKey: .expectedArtifacts) ?? []
        self.status = try c.decodeIfPresent(StepStatus.self, forKey: .status) ?? .pending
        self.createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? MonotonicClock.shared.now()
        self.updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? MonotonicClock.shared.now()
        self.completedAt = try c.decodeIfPresent(Date.self, forKey: .completedAt)
        self.messages = try c.decodeIfPresent([StepMessage].self, forKey: .messages) ?? []
        self.artifacts = try c.decodeIfPresent([Artifact].self, forKey: .artifacts) ?? []
        self.toolCalls = try c.decodeIfPresent([StepToolCall].self, forKey: .toolCalls) ?? []
        self.scratchpad = try c.decodeIfPresent(String.self, forKey: .scratchpad)
        self.consultations = try c.decodeIfPresent([TeammateConsultation].self, forKey: .consultations) ?? []
        self.meetingIDs = try c.decodeIfPresent([UUID].self, forKey: .meetingIDs) ?? []
        self.amendments = try c.decodeIfPresent([StepAmendment].self, forKey: .amendments) ?? []
        self.needsSupervisorInput = try c.decodeIfPresent(Bool.self, forKey: .needsSupervisorInput) ?? false
        self.supervisorQuestion = try c.decodeIfPresent(String.self, forKey: .supervisorQuestion)
        self.supervisorInquiry = try c.decodeIfPresent(SupervisorInquiry.self, forKey: .supervisorInquiry)
        self.supervisorAnswer = try c.decodeIfPresent(String.self, forKey: .supervisorAnswer)
        self.supervisorInquiryAnswer = try c.decodeIfPresent(
            SupervisorInquiryAnswer.self, forKey: .supervisorInquiryAnswer)
        self.supervisorAnswerAttachmentPaths = try c.decodeIfPresent([String].self, forKey: .supervisorAnswerAttachmentPaths) ?? []
        self.supervisorAnswerWasAuto = try c.decodeIfPresent(Bool.self, forKey: .supervisorAnswerWasAuto) ?? false
        self.supervisorAnswerAuthor = try c.decodeIfPresent(String.self, forKey: .supervisorAnswerAuthor)
        // Absent in every `task.json` written before the flag existed. Defaulting to
        // `false` there would swallow the answer of a step that was answered but not
        // yet resumed at the moment of the upgrade, so absence INFERS from the answer:
        // legacy data gets exactly one delivery, and the flag governs from then on.
        self.supervisorAnswerPendingDelivery =
            try c.decodeIfPresent(Bool.self, forKey: .supervisorAnswerPendingDelivery)
                ?? Self.inferPendingDelivery(
                    answer: self.supervisorAnswer,
                    attachmentPaths: self.supervisorAnswerAttachmentPaths)
        self.supervisorCommentForNext = try c.decodeIfPresent(String.self, forKey: .supervisorCommentForNext)
        self.tokenUsage = try c.decodeIfPresent(TokenUsage.self, forKey: .tokenUsage)
        // Absent for every step written before the indicator existed. `nil` is the
        // honest answer there — the indicator hides rather than inventing a fill, and
        // the first server-reported count after re-entry fills it in.
        self.contextFill = try c.decodeIfPresent(ContextFill.self, forKey: .contextFill)
        self.llmConversation =
            try c.decodeIfPresent([LLMMessage].self, forKey: .llmConversation) ?? []
        // Absent in every `task.json` written before the transcript existed. An empty
        // value is the honest answer for those — the continuation seam falls back to a
        // best-effort reconstruction from `llmConversation` rather than pretending it
        // has a faithful record.
        self.wireTranscript =
            try c.decodeIfPresent([ChatMessage].self, forKey: .wireTranscript) ?? []
        self.revisionComment = try c.decodeIfPresent(String.self, forKey: .revisionComment)
        self.revisionCommentAuthor = try c.decodeIfPresent(String.self, forKey: .revisionCommentAuthor)
        self.revisionCommentIsFromAutomatedSupervisor =
            try c.decodeIfPresent(Bool.self, forKey: .revisionCommentIsFromAutomatedSupervisor)
        // Absent for every step written before the mode existed, and that absence is NOT
        // resolved here: `task.json` carries the stream arrays stripped (`logCommit`), so at
        // decode time the transcript this decision depends on is not yet hydrated.
        // `replayToolCallingMode` answers it at the read site, after hydration.
        self.toolCallingMode = try c.decodeIfPresent(ToolCallingMode.self, forKey: .toolCallingMode)
        self.logCommit = try c.decodeIfPresent(StepLogCommit.self, forKey: .logCommit)
        // Delegation/ancillary: prefer the new nested shape, fall back to
        // the legacy flat keys for files written by earlier builds.
        // Both decodes use `decodeIfPresent` so missing keys default to
        // empty/nil — `DelegationState.init(...)` enforces the
        // `activeChildID ∈ history` invariant in either branch.
        if let bundled = try c.decodeIfPresent(DelegationState.self, forKey: .delegation) {
            self.delegation = bundled
        } else {
            let legacyActive = try c.decodeIfPresent(Int.self, forKey: .activeDelegationChildID)
            let legacyHistory = try c.decodeIfPresent([Int].self, forKey: .delegationChildIDs) ?? []
            self.delegation = DelegationState(
                activeChildID: legacyActive,
                history: legacyHistory
            )
        }
        if let bundled = try c.decodeIfPresent(AncillaryQuery.self, forKey: .ancillary) {
            self.ancillary = bundled
        } else {
            self.ancillary = AncillaryQuery(
                question: try c.decodeIfPresent(String.self, forKey: .ancillaryQuestion),
                answer: try c.decodeIfPresent(String.self, forKey: .ancillaryAnswer)
            )
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(role, forKey: .role)
        try c.encode(title, forKey: .title)
        try c.encode(expectedArtifacts, forKey: .expectedArtifacts)
        try c.encode(status, forKey: .status)
        try c.encode(createdAt, forKey: .createdAt)
        try c.encode(updatedAt, forKey: .updatedAt)
        try c.encodeIfPresent(completedAt, forKey: .completedAt)
        try c.encode(messages, forKey: .messages)
        try c.encode(artifacts, forKey: .artifacts)
        try c.encode(toolCalls, forKey: .toolCalls)
        try c.encodeIfPresent(scratchpad, forKey: .scratchpad)
        try c.encode(consultations, forKey: .consultations)
        try c.encode(meetingIDs, forKey: .meetingIDs)
        try c.encode(amendments, forKey: .amendments)
        try c.encode(needsSupervisorInput, forKey: .needsSupervisorInput)
        try c.encodeIfPresent(supervisorQuestion, forKey: .supervisorQuestion)
        try c.encodeIfPresent(supervisorInquiry, forKey: .supervisorInquiry)
        try c.encodeIfPresent(supervisorAnswer, forKey: .supervisorAnswer)
        try c.encodeIfPresent(supervisorInquiryAnswer, forKey: .supervisorInquiryAnswer)
        if !supervisorAnswerAttachmentPaths.isEmpty {
            try c.encode(supervisorAnswerAttachmentPaths, forKey: .supervisorAnswerAttachmentPaths)
        }
        if supervisorAnswerWasAuto {
            try c.encode(supervisorAnswerWasAuto, forKey: .supervisorAnswerWasAuto)
        }
        try c.encodeIfPresent(supervisorAnswerAuthor, forKey: .supervisorAnswerAuthor)
        // Emitted only when it DISAGREES with what `init(from:)` infers from the answer.
        // Omitting a `false` beside a non-nil `supervisorAnswer` would decode back as
        // `true` — a delivered answer would be re-delivered on the next re-entry, which
        // is the exact defect this flag exists to close.
        if supervisorAnswerPendingDelivery
            != Self.inferPendingDelivery(
                answer: supervisorAnswer, attachmentPaths: supervisorAnswerAttachmentPaths)
        {
            try c.encode(supervisorAnswerPendingDelivery, forKey: .supervisorAnswerPendingDelivery)
        }
        try c.encodeIfPresent(supervisorCommentForNext, forKey: .supervisorCommentForNext)
        try c.encodeIfPresent(tokenUsage, forKey: .tokenUsage)
        try c.encodeIfPresent(contextFill, forKey: .contextFill)
        try c.encode(llmConversation, forKey: .llmConversation)
        // Skipped when empty so steps that never ran (and every pre-existing task on
        // disk re-encoded after a read) don't grow a `"wireTranscript":[]` key.
        if !wireTranscript.isEmpty { try c.encode(wireTranscript, forKey: .wireTranscript) }
        try c.encodeIfPresent(revisionComment, forKey: .revisionComment)
        try c.encodeIfPresent(revisionCommentAuthor, forKey: .revisionCommentAuthor)
        // Absent while nobody is recorded, so every step persisted without it re-encodes
        // byte-for-byte.
        try c.encodeIfPresent(
            revisionCommentIsFromAutomatedSupervisor, forKey: .revisionCommentIsFromAutomatedSupervisor)
        try c.encodeIfPresent(toolCallingMode, forKey: .toolCallingMode)
        try c.encodeIfPresent(logCommit, forKey: .logCommit)
        // Encode the new bundled shape only when non-empty (preserves the
        // pre-fix policy of omitting empty delegation/ancillary state from
        // the JSON for non-delegating roles — keeps `task.json` small).
        if !delegation.isEmpty {
            try c.encode(delegation, forKey: .delegation)
        }
        if !ancillary.isEmpty {
            try c.encode(ancillary, forKey: .ancillary)
        }
    }

    /// The role ID — same as `id` (kept for backward compatibility at call sites).
    var effectiveRoleID: String { id }

    /// Namespace of the SYNTHETIC step `runTeamGeneration` injects. It belongs to no team
    /// roster and the engine cannot execute it, so every surface that resolves a "role" by
    /// step id must recognise and refuse it (`resolveManagedRoleStep`, `restartRole`).
    ///
    /// Lives on `StepExecution`, not on `NTMSOrchestrator`: the id namespace is a property
    /// of the step, and `StatusRecoveryService` is a `nonisolated` type that must read it
    /// without reaching into a `@MainActor` class (the app target compiles with
    /// `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor`).
    static let teamGenerationIDPrefix = "team_generation_"

    /// True for the synthetic step `runTeamGeneration` injects. Prefer this over a
    /// hand-written `id.hasPrefix(...)` — same match, one place.
    var isTeamGenerationStep: Bool { id.hasPrefix(Self.teamGenerationIDPrefix) }

    /// The mode a RE-ENTRY must continue under, or `nil` when the step is genuinely fresh
    /// and the next entry is free to resolve one.
    ///
    /// A step that carries a conversation but no pinned mode was written by a build that
    /// knew only the prompt-taught protocol, and its transcript is Harmony text by
    /// construction — so the absence resolves to `.promptTaught`, never to a fresh probe.
    /// Read AFTER the stream arrays are hydrated (every `loadedTask` is), which is why this
    /// is a computed property at the read site rather than a rule inside `init(from:)`.
    var replayToolCallingMode: ToolCallingMode? {
        if let toolCallingMode { return toolCallingMode }
        return (wireTranscript.isEmpty && llmConversation.isEmpty) ? nil : .promptTaught
    }

    /// Whether this step holds work a `reset()` would destroy.
    ///
    /// `reset()` clears `toolCalls`, `llmConversation`, `artifacts`, `messages`,
    /// `wireTranscript` and `scratchpad` — irreversibly, for this role and every
    /// transitive downstream one. Gating a restart on this is what separates
    /// "re-run a step that never got anywhere" from "discard hours of research".
    ///
    /// `messages` is deliberately NOT part of the test: `restartRole` seeds exactly
    /// one `StepMessage` from its own `comment`, so a step restarted a moment ago
    /// would otherwise look like it holds work. The three checked collections are
    /// only ever written by the step actually running.
    var hasCommittedWork: Bool {
        !toolCalls.isEmpty || !llmConversation.isEmpty || !artifacts.isEmpty
    }

    /// The value `supervisorAnswerPendingDelivery` takes when nothing states it —
    /// a `task.json` written before the key existed, or a memberwise construction that
    /// omits it. "An answer is recorded" is the only evidence available there, and it
    /// reproduces the pre-flag behaviour for exactly one delivery.
    ///
    /// Shared by `init(from:)`, the memberwise init, and `encode(to:)`'s
    /// disagrees-with-inference test, so the three can never drift into a shape that
    /// fails to round-trip.
    nonisolated static func inferPendingDelivery(
        answer: String?, attachmentPaths: [String]
    ) -> Bool {
        (answer.map { !$0.isEmpty } ?? false) || !attachmentPaths.isEmpty
    }

    /// Combines `supervisorAnswer` text with attachment paths (mirrors `NTMSTask.effectiveSupervisorBrief`).
    /// Returns nil only when both answer and attachments are empty.
    var effectiveSupervisorAnswer: String? {
        let hasAnswer = supervisorAnswer.map { !$0.isEmpty } ?? false
        let hasAttachments = !supervisorAnswerAttachmentPaths.isEmpty
        guard hasAnswer || hasAttachments else { return nil }

        var sections: [String] = []
        if let answer = supervisorAnswer, !answer.isEmpty {
            sections.append(answer)
        }
        if hasAttachments {
            let pathList = supervisorAnswerAttachmentPaths.map { "- \($0)" }.joined(separator: "\n")
            sections.append("## Attached Files\n\(pathList)")
        }
        return sections.joined(separator: "\n\n")
    }

    /// The non-diagnostic expected artifacts with no submitted artifact of that name, in
    /// `expectedArtifacts` order. The ONE predicate behind both the completion terminal
    /// (`isArtifactComplete`) and the missing-deliverables nudge, so the two cannot
    /// disagree about what is outstanding — until 2026-09-06 the nudge read the role
    /// definition instead and named already-submitted deliverables as missing.
    ///
    /// Both used to subtract a "Build Diagnostics" name the engine attached by itself and
    /// so could never be waited on. That machinery was removed on 2026-09-11 (its writer
    /// had been dead since `cfbcf550`), and with it the exception: every expected artifact
    /// is now one a ROLE submits, so there is nothing to filter out.
    var missingArtifactNames: [String] {
        let existing = Set(artifacts.map(\.name))
        return expectedArtifacts.filter { !existing.contains($0) }
    }

    /// Whether all expected artifacts have been created.
    /// Returns `false` if there are no expected artifacts (advisory/observer roles).
    var isArtifactComplete: Bool {
        guard !expectedArtifacts.isEmpty else { return false }
        return missingArtifactNames.isEmpty
    }

    /// Resets all execution state so the step can be re-run from scratch.
    /// Preserves identity fields (id, role, title, expectedArtifacts, createdAt).
    /// - Parameter supervisorComment: If provided, prepended as a Supervisor message to guide the retry.
    /// - Parameters:
    ///   - supervisorComment: the comment the re-run starts from, kept as a `.supervisor` step
    ///     message (the wire relays it; `task_log` lists it).
    ///   - commentAuthorLabel / commentIsFromAutomatedSupervisor: who left it, recorded on that
    ///     message (DEBTS D-M15). `nil` leaves the author unrecorded.
    mutating func reset(
        supervisorComment: String? = nil,
        commentAuthorLabel: String? = nil,
        commentIsFromAutomatedSupervisor: Bool? = nil
    ) {
        status = .pending
        completedAt = nil
        messages = supervisorComment.map {
            [StepMessage(
                role: .supervisor, content: $0,
                authorLabel: commentAuthorLabel,
                isFromAutomatedSupervisor: commentIsFromAutomatedSupervisor)]
        } ?? []
        artifacts = []
        toolCalls = []
        scratchpad = nil
        consultations = []
        meetingIDs = []
        amendments = []
        needsSupervisorInput = false
        supervisorQuestion = nil
        supervisorInquiry = nil
        supervisorAnswer = nil
        supervisorInquiryAnswer = nil
        supervisorAnswerAttachmentPaths = []
        supervisorAnswerWasAuto = false
        supervisorAnswerPendingDelivery = false
        supervisorAnswerAuthor = nil
        supervisorCommentForNext = nil
        tokenUsage = nil
        // Cleared with the transcript it measures: a fill left behind would show the
        // discarded attempt's occupancy against a conversation that no longer exists.
        contextFill = nil
        llmConversation = []
        // Must be cleared with the display record, not left behind: `restartRole` resets a
        // step to run again from scratch, and a surviving transcript would let a later
        // re-entry replay a conversation belonging to the discarded attempt.
        wireTranscript = []
        revisionComment = nil
        revisionCommentAuthor = nil
        revisionCommentIsFromAutomatedSupervisor = nil
        // The transcript this mode described is gone with it; the re-run resolves afresh.
        toolCallingMode = nil
        // `reset` clears delegation history too — this is a full re-run, not a
        // continuation, so the audit trail starts fresh.
        delegation = DelegationState()
        ancillary = AncillaryQuery()
        updatedAt = MonotonicClock.shared.now()
    }
}

// MARK: - Factory

nonisolated extension StepExecution {
    /// Creates a new pending StepExecution from a TeamRoleDefinition.
    /// GRASP Expert: StepExecution is the expert on its own initialization requirements.
    static func make(for roleDef: TeamRoleDefinition) -> StepExecution {
        let role = Role.fromDefinition(roleDef)
        let deps = roleDef.dependencies
        let title = deps.producesArtifacts.isEmpty
            ? "work"
            : deps.producesArtifacts.joined(separator: ", ")
        let now = MonotonicClock.shared.now()
        return StepExecution(
            id: roleDef.id,
            role: role,
            title: title,
            expectedArtifacts: deps.producesArtifacts,
            status: .pending,
            createdAt: now,
            updatedAt: now
        )
    }
}

nonisolated enum StepStatus: String, Codable, CaseIterable, Hashable {
    case pending
    case running
    case paused
    case needsSupervisorInput
    case needsApproval
    case failed
    case done

    /// The step's status as an external agent reads it (`task_status.steps[].status`), in the
    /// event vocabulary where the condition has an event: a parked question is `question`, a
    /// finished step awaiting a decision is `acceptance_gate` (`TaskStatus.externalName`).
    var externalName: String {
        switch self {
        case .pending: "pending"
        case .running: "running"
        case .paused: "paused"
        case .needsSupervisorInput: "question"
        case .needsApproval: "acceptance_gate"
        case .failed: "failed"
        case .done: "done"
        }
    }
}

// MARK: - DelegationState

/// Aggregated state for the delegation cluster on `StepExecution`. Replaces
/// two previously-flat fields (`activeDelegationChildID`,
/// `delegationChildIDs`) so the cross-field invariant — "if `activeChildID`
/// is set, it must appear in `history`" — can be enforced structurally.
///
/// Mutations go through `beginActive(childID:)` / `clearActive()`; the
/// inner `history` array is `private(set)` to prevent
/// `step.delegation.history.append(...)` from drifting from the active marker.
///
/// Encoded JSON shape:
///   `{"activeChildID": 42?, "history": [42, 17]?}`
/// (omitted entirely from `step.json` when `isEmpty`).
nonisolated struct DelegationState: Codable, Hashable {
    /// In-flight delegation marker — `nil` when no delegation is currently
    /// blocking the parent step's tool loop.
    private(set) var activeChildID: Int?
    /// Append-only chronological log of every child task this step has
    /// delegated to — including completed/failed/timed-out ones. Preserved
    /// across terminal cleanup (only `activeChildID` clears).
    private(set) var history: [Int]

    /// Designated init. Enforces the `activeChildID ∈ history` invariant by
    /// auto-appending `activeChildID` to `history` when the caller forgot
    /// (matches the legacy "set + append" double-write pattern at write
    /// sites). Idempotent on duplicates.
    init(activeChildID: Int? = nil, history: [Int] = []) {
        self.activeChildID = activeChildID
        var h = history
        if let id = activeChildID, !h.contains(id) {
            h.append(id)
        }
        self.history = h
    }

    /// `true` iff every field is at its default — used by Codable to omit
    /// the bundle from JSON for non-delegating roles.
    var isEmpty: Bool {
        activeChildID == nil && history.isEmpty
    }

    /// Begins (or re-begins) an active delegation. Appends to history if
    /// new; idempotent on the same id. Use this in place of two separate
    /// writes (`activeDelegationChildID = N` then `delegationChildIDs.append(N)`)
    /// — the invariant is now structural, not by-convention.
    mutating func beginActive(childID: Int) {
        activeChildID = childID
        if !history.contains(childID) {
            history.append(childID)
        }
    }

    /// Marks the delegation terminal: clears `activeChildID`,
    /// preserves `history` for audit / graph history layers.
    mutating func clearActive() {
        activeChildID = nil
    }
}

// MARK: - AncillaryQuery

/// Bundles the two previously-flat fields (`ancillaryQuestion`,
/// `ancillaryAnswer`) on `StepExecution` for atomic Codable round-trips.
///
/// **This type is a grouping convenience, NOT an invariant-bearing
/// aggregation.** Both fields are plain `var`. The live flow only sets the
/// `question` side (via `setAncillaryQuestion`) when a delegation chain
/// escalates a question that requires Supervisor input — the question is
/// recorded on the step for diagnostics while the delegation aborts. The
/// `answer` field is retained solely for backward-compatible Codable decode
/// of legacy `ancillaryAnswer` keys.
nonisolated struct AncillaryQuery: Codable, Hashable {
    var question: String?
    var answer: String?

    init(question: String? = nil, answer: String? = nil) {
        self.question = question
        self.answer = answer
    }

    /// `true` iff both fields are nil — used by Codable to omit the bundle
    /// from JSON for steps that never bottomed out.
    var isEmpty: Bool {
        question == nil && answer == nil
    }
}

