import Foundation

// MARK: - TaskMutationDelegate

/// Atomic mutate-and-persist operation on a task.
///
/// Services that only need to mutate task state (without reading project-wide
/// settings) should depend on this narrow protocol rather than the full
/// `LLMStateDelegate`. `TaskMutationService` composes its pure inout helpers
/// inside the closure passed to `mutateTask` — the delegate guarantees atomic
/// persistence of the combined mutation.
@MainActor
protocol TaskMutationDelegate: AnyObject {
    /// Mutates a specific task and persists changes to disk.
    /// Returns `true` if the mutation persisted successfully.
    @discardableResult
    func mutateTask(taskID: Int, _ mutate: (inout NTMSTask) -> Void) async -> Bool
}

// MARK: - LLMStateDelegate

/// Read-only access to project/task state plus task mutation.
/// Used by all LLMExecutionService extensions that read or mutate task state.
@MainActor
protocol LLMStateDelegate: TaskMutationDelegate {
    var workFolderURL: URL? { get }
    /// The folder lifecycle an action beginning NOW belongs to (`NTMSOrchestrator.currentFolderLifecycle`).
    /// Read by a step's deferred tool-call handlers when they begin — synchronously from the
    /// dispatcher, past its cancellation gate, so the step is live and no folder transition has
    /// begun since it started — and asked again (`isCurrentFolderLifecycle`) after every
    /// suspension of the handler before it writes.
    var currentFolderLifecycle: WorkFolderLifecycle { get }
    /// No folder transition has begun since `lifecycle` did.
    func isCurrentFolderLifecycle(_ lifecycle: WorkFolderLifecycle) -> Bool
    /// The global LLM configuration — provider, URL, model, request timeout.
    var globalLLMConfig: LLMConfig { get }
    /// App-wide instruction text appended to every LLM system prompt. Empty
    /// string disables the append. Surfaced from `StoreConfiguration.globalContext`.
    var globalLLMContext: String { get }
    /// Maximum consecutive LLM server error retries (0 = unlimited).
    var maxLLMRetries: Int { get }
    /// Whether a step may replace its own conversation with a summary when it crosses its
    /// share of the model's window. Off leaves the pre-compaction behaviour exactly — warn,
    /// then fail — and leaves the manual click available.
    var autoCompactEnabled: Bool { get }
    /// That share, as a percentage of the model's loaded context window.
    var autoCompactBudgetPercent: Int { get }
    /// How tools reach the model — Settings → LLM. Surfaced from
    /// `StoreConfiguration.toolCallingPreference`.
    var toolCallingPreference: ToolCallingPreference { get }
    /// The mode a request on `config` runs under: the preference above resolved against the
    /// provider's capability report, memoized per `(server, model)` by the execution
    /// service.
    ///
    /// The MODE is not on the delegate: the service resolves it (`resolveToolCallingMode`),
    /// the orchestrator exposes that one memo to the Team Editor and its own team generation
    /// (`NTMSOrchestrator.resolveToolCallingMode(for:)`), and the delegated Supervisor
    /// exchange reads the parent step's pin. A delegate-level resolver was the second way
    /// to answer the question, and it answered from the memo where the pin was the truth
    /// (review of 2026-09-13).
    /// Publishes how full a step's context is, for the composer's indicator. Called after
    /// every response that carries a server count, and once per epoch.
    func updateContextFill(stepID: String, taskID: Int, fill: ContextFill)
    /// Publishes whether a compaction epoch is running for a step, so the indicator can show
    /// it and refuse a second click. Distinct from the streaming flag below: this one drives
    /// the COMPOSER, which a parked step still has on screen when no bubble is streaming.
    func setContextCompacting(stepID: String, taskID: Int, _ isCompacting: Bool)
    /// Vision model configuration (nil = vision not configured).
    var visionLLMConfig: LLMConfig? { get }
    /// Shell-command execution policy (mode, rules, restriction level, sandbox,
    /// autonomous-approval gate). Consumed by the `bash` permission gate.
    var bashPolicy: BashPolicy { get }
    /// The loopback ports a role's `bash` may neither connect to nor listen on
    /// (`SeatbeltSandbox.guardedLoopbackPorts(externalAgentsPort:mcpServerPorts:llmServerPorts:)`):
    /// the External Agents ports, and the ports of the MCP and LLM servers on this machine that
    /// NanoTeams dials with a bearer or a prompt. Read per tool BATCH into
    /// `ToolExecutionContext.guardedLoopbackPorts` — never baked in at step entry, which left a
    /// server configured mid-step unguarded for the rest of the step (review 2026-11-08).
    ///
    /// No default implementation: a conformer that forgot it would build profiles guarding the
    /// default External Agents port alone and compile without a word (#49's lesson).
    var seatbeltGuardedLoopbackPorts: [UInt16] { get }
    /// Published by the `bash` gate when it begins / ends HOLDING a command for the
    /// human's in-loop Allow/Deny decision. The orchestrator mirrors these into an
    /// observable (`bashApprovalRequests`) so the activity feed renders the approval
    /// buttons. The decision returns via `LLMExecutionService.resolveBashApproval`
    /// — the model is never asked to re-issue. `didEnd` carries the hold's `createdAt`
    /// so a late end from a prior hold of the same command can't clear a fresh card.
    func bashApprovalDidBegin(_ request: BashApprovalRequest)
    func bashApprovalDidEnd(taskID: Int, stepID: String, commandKey: String, createdAt: Date)
    /// Drops EVERY published bash-approval card (all tasks). Called on full execution
    /// teardown (work-folder switch / close / reset) so a held-command card can't
    /// outlive its run — and, since task IDs are reused across folders, can't be
    /// mis-attributed to a same-ID task in the newly-opened folder.
    func clearAllBashApprovalRequests()
    /// Every approved tool of every reachable MCP server, at the instant it is read. `nil`
    /// when no manager was built — a preview store, a headless run without `mcpServers`, a
    /// test double — which resolves to `.empty` and leaves the prompt byte-identical to the
    /// one this app built before the feature existed.
    ///
    /// The SCHEMA is resolved from it ONCE per step entry (`toolResolutionEnvironment`) and
    /// frozen for the step's whole life: the catalogue can change under a running step, and
    /// narrowing the schema mid-step would rewrite a prompt the server has already cached. What
    /// never reaches the prompt is re-read: each iteration compares it against the frozen
    /// copy (a call that hits a tool the server has since changed is refused on that call
    /// alone), and the MCP gate reads the policy a call runs under from it per call.
    var mcpTools: MCPToolsSnapshot? { get }
    /// Published by the MCP gate when it begins / ends HOLDING one call for a person's
    /// decision. The orchestrator mirrors these into an observable so the activity feed can
    /// render the approval card — with the whole arguments document, which is the one thing
    /// a decider about an outbound call has to be able to read. The decision returns via
    /// `LLMExecutionService.resolveMCPApproval`; the model is never asked to re-issue.
    /// `didEnd` carries the hold's `createdAt` so a late end from a prior hold of the same
    /// call cannot clear a fresh card.
    func mcpApprovalDidBegin(_ request: MCPApprovalRequest)
    func mcpApprovalDidEnd(taskID: Int, stepID: String, callKey: String, createdAt: Date)
    /// Drops EVERY published MCP approval card (all tasks) on full execution teardown — task
    /// ids are reused across folders, so a card that outlived its run would be attributed to
    /// a same-numbered task in the next one.
    func clearAllMCPApprovalRequests()
    /// Dedicated model/endpoint override for the MCP Auto judge and MCP "Ask AI" card advice.
    var mcpJudgeOverride: LLMOverride? { get }
    /// Effective native macOS integration policy (Autovisor only), including any judge override.
    var macOSIntegrationsPolicy: MacOSIntegrationPolicy { get }
    /// Platform adapters backing `macos_calendar`, `macos_reminders`, and `macos_contacts`.
    var macOSAdapters: MacOSSystemAdapters { get }
    /// Published by the macOS gate when it begins / ends HOLDING one call for Supervisor approval.
    func macOSApprovalDidBegin(_ request: MacOSApprovalRequest)
    func macOSApprovalDidEnd(taskID: Int, stepID: String, callKey: String, createdAt: Date)
    /// Drops EVERY published macOS approval card (all tasks) on full execution teardown.
    func clearAllMacOSApprovalRequests()
    /// Computer-use control policy (mode, restriction, target-app allowlist, blocked patterns).
    /// Consumed by the computer-use permission gate.
    var computerUsePolicy: ComputerUsePolicy { get }
    /// Published by the computer-use gate when it begins / ends HOLDING an action for the
    /// human's in-loop Allow / Deny / Always decision. The orchestrator mirrors these into an
    /// observable so the activity feed renders the approval card with a screenshot preview.
    func computerUseApprovalDidBegin(_ request: ComputerUseApprovalRequest)
    func computerUseApprovalDidEnd(taskID: Int, stepID: String, actionKey: String, createdAt: Date)
    /// Drops EVERY published computer-use approval card (all tasks) on full execution teardown.
    func clearAllComputerUseApprovalRequests()
    /// Returns the project snapshot (for project-level reads like settings, targets).
    var snapshot: WorkFolderContext? { get }
    /// Auto-discovered agent instruction files (CLAUDE.md, AGENTS.md, …) for the
    /// open work folder — the main file's content + the other paths ride the
    /// `{workFolderContext}` placeholder into the step system prompt. `nil` in
    /// default storage / no folder.
    var agentInstructions: AgentInstructionsSnapshot? { get }
    /// Discovered agent skills plus the bodies of every skill some role has
    /// attached (`TeamRoleDefinition.attachedSkillIDs`). Resolved per-role by
    /// `buildChatMessages` and rendered into the `{roleSkills}` placeholder.
    /// Unlike `agentInstructions` this survives default storage — global and
    /// plugin skills live under the home directory, not the work folder.
    var roleSkills: RoleSkillsSnapshot? { get }
    /// Whether logging (network_log.json, conversation_log.md, tool_calls.jsonl) is enabled.
    var loggingEnabled: Bool { get }
    /// Loads a task by ID (active or background).
    func loadedTask(_ taskID: Int) -> NTMSTask?
    /// Atomically consumes the next queued Supervisor message eligible for this
    /// role on its next LLM iteration. Preference order: messages whose
    /// `targetRoleID == roleID` (FIFO within tier), then untargeted messages
    /// (FIFO within tier).
    ///
    /// Performs staged-attachment finalization and appends **one**
    /// `LLMMessage(role: .user, sourceRole: .supervisor, sourceContext:
    /// .supervisorMessage)` to `step.llmConversation` so the activity feed
    /// renders the Supervisor bubble. Does NOT append a `StepMessage` —
    /// `step.messages` has no UI consumer and mid-iteration mutations don't
    /// feed back into the current run's `fullConversation`.
    ///
    /// `restartRole` preserves queued messages: the restarted step consumes the
    /// queue on its first iteration (the injection hook is unconditional). Do not
    /// "fix" this by adding role-level cleanup.
    ///
    /// Returns the final prompt text (already including "## Attached Files"
    /// / embedded content per `AnswerTextBuilder`) the caller must append to
    /// the LLM conversation for this iteration. Returns `nil` if no eligible
    /// message exists OR if attachment finalization fails (in which case the
    /// message stays queued and `lastErrorMessage` is set).
    func consumeQueuedSupervisorMessage(taskID: Int, roleID: String, stepID: String) async -> String?

    // MARK: - Exploratory Search

    /// Gates the `exploratory` branch on `SearchTool`. When `false`, the
    /// processor falls back to a plain search with an informational envelope
    /// marker so the LLM can see it isn't running in exploratory mode.
    var exploratorySearchEnabled: Bool { get }
    /// User preference: when `true`, `search` calls without an explicit
    /// `exploratory` argument default to exploratory mode. Independent of
    /// `exploratorySearchEnabled`; if the feature is disabled the processor
    /// still falls back to plain search.
    var searchExploratoryByDefault: Bool { get }
    /// User preference: hard line limit enforced by `read_file`. Files exceeding
    /// this return an error directing the LLM to use `read_lines`.
    var readFileMaxLines: Int { get }
    /// User preference: default `max_results` for `search` when the LLM omits
    /// the argument.
    var searchMaxResults: Int { get }
    /// User preference: default `context_before` for `search` when the LLM
    /// omits the argument.
    var searchContextBefore: Int { get }
    /// User preference: default `context_after` for `search` when the LLM
    /// omits the argument.
    var searchContextAfter: Int { get }
    /// True when a user-selected work folder is open (as opposed to default
    /// internal storage in Application Support). Exploratory-search indexing is only
    /// meaningful against a real project folder — the processor uses this to
    /// distinguish "architecturally unsupported" from "coordinator returned
    /// nil despite a real folder (true bug)" in the envelope's error reason.
    var hasRealWorkFolder: Bool { get }
    /// Blocks until the currently-running token-index build completes (if any),
    /// then returns the current search index. Returns `nil` when no work folder
    /// is open / the coordinator isn't configured.
    func awaitSearchIndex() async -> SearchIndex?
    /// Expands an `exploratory` query via the semantic vector index. Returns a
    /// `ExpansionResult` whose `terms` are vocab tokens cosine-close to
    /// the query (per-token + whole-phrase), plus canonical strings for
    /// transient errors / unavailability. The caller surfaces these into the
    /// `exploratory` envelope (`expanded_terms`, `expansion_error`).
    func expandSearchQuery(query _: String, tokens _: [String]) async -> VocabVectorIndexService.ExpansionResult

    // MARK: - User-Visible Banners

    /// Surface a user-visible info banner. Used by exploratory search to
    /// notify the Supervisor that a `SearchExecutor` exception fired and the
    /// branch fell back to plain search — the LLM sees `searchError` in its
    /// envelope, but without this the human user would have no signal.
    func setLastInfoMessageForUI(_ message: String)

    /// Surface a user-visible error banner. Used by delegation handlers when a
    /// silent persistence failure would otherwise leave the parent role's
    /// awaiter hung — the LLM sees the failure envelope but the human needs
    /// the same signal in the UI banner channel.
    func setLastErrorMessageForUI(_ message: String)

    /// Strict-pipeline hold for an approved change-request revision. Cancels and
    /// queues for revision every transitive downstream role still RUNNING on the
    /// revised role's now-stale output, so none keep working in parallel with the
    /// upstream revision (they re-run after it via `startableRevisionRoleIDs`
    /// gating). `requesterRoleID` — the change-requesting role (== its step id /
    /// `effectiveRoleID`, same namespace as `runningRoleIDs`) — is NOT task-cancelled
    /// (it is mid tool-loop and must finish committing its tool result); it is only
    /// flagged `.revisionRequested`.
    func holdDownstreamForRevision(
        taskID: Int,
        runningRoleIDs: [String],
        requesterRoleID: String,
        within lifecycle: WorkFolderLifecycle
    ) async

    /// Trigger the queued-Supervisor-message backstop drain for `taskID`. Called
    /// from `setNeedsSupervisorInput` after the step mutation persists,
    /// regardless of whether the engine state transition fires.
    ///
    /// Background: `MainLayoutView.onChange(of: engineState.taskEngineStates)`
    /// is the SwiftUI-driven trigger for
    /// `QuickCaptureController.tryFlushQueuedMessages`. But per CLAUDE.md
    /// "`TeamEngine.transition(to:)` guards same-state re-entry", the engine's
    /// `didSet` short-circuits when `oldValue == newValue` — so when parallel
    /// roles (CLAUDE.md "`TeamEngine` runs ready roles in parallel, not
    /// serially") ask questions back-to-back, the engine stays in
    /// `.needsSupervisorInput`, the dictionary value doesn't change, and queued
    /// messages targeted at the newly-waiting role sit forever. This hook
    /// closes that gap by calling the backstop directly from the step-mutation
    /// side.
    ///
    /// Note: the drain is dispatched asynchronously inside
    /// `tryFlushQueuedMessages` (each `.needsSupervisorInput` task gets its own
    /// `Task { ... }`); failure surfaces via `lastErrorMessage` from inside
    /// `flushQueuedChatMessage`, NOT synchronously to this call.
    func notifyQueuedMessageBackstop(taskID: Int)

    // MARK: - Delegation

    /// Awaits the next terminal or supervisor-input transition for `taskID`. Used by
    /// `handleDelegateToTeam` to block on child task completion. See
    /// `TaskCompletionAwaiter` and `NTMSOrchestrator.awaitTaskTerminalState`.
    func awaitTaskTerminalState(taskID: Int) async -> TaskCompletionAwaiter.WaitOutcome

    /// Creates a child task with the given parentage and returns its task ID.
    /// Caller must invoke `startRunForTask(taskID:)` separately to start its engine.
    func createDelegatedTask(
        parentTaskID: Int,
        parentRoleID: String,
        title: String,
        supervisorTask: String,
        preferredTeamID: NTMSID?,
        depth: Int
    ) async -> Int?

    /// Starts a task's run (creates engine if needed and dispatches `engine.start()`).
    /// Used by `handleDelegateToTeam` after creating the child task. Returns immediately
    /// — completion is observed via `awaitTaskTerminalState`.
    func startRunForTask(taskID: Int) async

    /// Closes/accepts a task — sets `closedAt`, transitions engine to `.done`.
    /// Used by `handleDelegateToTeam` to auto-accept the child when it reaches
    /// `.needsAcceptance` (children are never reviewed by the human).
    @discardableResult
    func closeTask(taskID: Int) async -> Bool

    /// Returns the most recent error message captured for `taskID`, if any.
    /// Used by `handleDelegateToTeam` to surface child failure detail in the
    /// envelope returned to the parent role.
    func lastErrorMessageForTask(_ taskID: Int) -> String?

    /// Wall-clock time of the last live stream activity (token delta / prompt-
    /// processing progress) for a step, or nil if it has no live stream. Read by
    /// `task_status` so the Autovisor stuck-detector tells a hung `.running` role
    /// (token silence) from one mid-(even long-)response.
    func streamLastActivityAt(stepID: String, taskID: Int) -> Date?

    /// The step's CURRENT (uncommitted) streaming thinking+content buffer, or nil if
    /// none. Lets the stuck-detector catch a reasoning model looping inside its
    /// thinking phase without ever committing — invisible to the committed-message
    /// and hang paths.
    func streamLiveText(stepID: String, taskID: Int) -> String?

    /// The step's live prompt-processing state, or nil when no request is in flight or the
    /// first generation delta has arrived. Consumed by `AutovisorStuckEvaluator` to tell a
    /// prefill from a wedged server — see `AutovisorConstants.stuckPrefillHangSeconds`.
    func streamProcessingStatus(stepID: String, taskID: Int) -> PromptProcessingStatus?

    /// Hard-stops a task's engine and cancels any awaiter waiters. Used by
    /// `handleDelegateToTeam` on timeout — the child has wedged past the
    /// per-delegation deadline and we need to abort cleanly.
    func stopEngineForTask(_ taskID: Int)

    /// Pauses a task's engine and cascades to any in-flight child
    /// delegations. Used by `handleDelegateToTeam` when the Supervisor
    /// interrupts via queued chat message — the child engine is held in
    /// `.paused` state while the parent role decides via
    /// `cancel_delegation` / `resume_delegation` / `forward_to_team`.
    /// Distinct from `stopEngineForTask` which tears down the engine
    /// entirely.
    /// Returns whether the task is ACTUALLY stopped afterwards — see
    /// `NTMSOrchestrator.pauseRun`. `@discardableResult` because most delegate callers
    /// genuinely do not care; `awaitDelegationCompletion` does, and checks it.
    @discardableResult
    func pauseRun(taskID: Int) async -> Bool

    /// Resumes a paused task's engine. Counterpart of `pauseRun`. Used by
    /// `resume_delegation` and `forward_to_team` after the parent role
    /// decides to keep the delegation running.
    func resumeRun(taskID: Int) async

    /// Returns the in-flight delegation child task id for `roleID` on
    /// `taskID`, or `nil` if the role isn't mid-delegation. Used by the
    /// `cancel_delegation` / `resume_delegation` / `forward_to_team`
    /// handlers to validate the child id the LLM passed in matches the
    /// actual paused delegation (defense against hallucinated ids).
    func activeDelegationChildID(taskID: Int, roleID: String) -> Int?

    /// Submits an answer to a step's `supervisorQuestion` and resumes the engine.
    /// Used by `DelegatedSupervisorAnswerService` to deliver the parent role's
    /// answer to a delegated child team's `ask_supervisor` call.
    /// Returns `true` if the mutation persisted and the engine was nudged.
    @discardableResult
    func answerSupervisorQuestion(
        taskID: Int,
        stepID: String,
        answer: String,
        within lifecycle: WorkFolderLifecycle
    ) async -> Bool

    // MARK: - Autovisor

    /// Applies one Autovisor write-action (create/control/manage/answer/
    /// message/schedule/set-context) by dispatching to the matching orchestrator
    /// operation. Single hook for all manager write tools so the protocol (and its
    /// test mock) don't sprout ~16 methods. Enforces the self-guard (refuses any
    /// action targeting the manager's own task). Returns a structured result the
    /// caller formats into the tool-result envelope.
    ///
    /// `lifecycle` is the manager pass's — the folder lifecycle its step runs in: the action
    /// does nothing once a folder transition has ended it, and asks it again after its own
    /// suspensions.
    func performAutovisorAction(
        _ action: AutovisorAction, within lifecycle: WorkFolderLifecycle
    ) async -> AutovisorActionResult

    func performAutovisorAction(
        _ action: AutovisorAction,
        as actor: AutovisorActor,
        within lifecycle: WorkFolderLifecycle
    ) async -> AutovisorActionResult

    /// Persists the Autovisor's standing memory (write-through from the
    /// manager's `update_scratchpad`). Writes only `settings.json` via `mutateWorkFolder`.
    /// Returns `false` if the write failed — memory is the manager's only cross-run
    /// state, so the caller surfaces a persistence failure rather than letting it
    /// silently forget.
    func persistAutovisorMemory(_ text: String) async -> Bool

    /// Whether a non-automated Supervisor message is currently queued for `taskID`.
    /// Used by `ApprovalPresence` to mark an Autovisor pass interactive before the queue drains.
    func hasQueuedHumanMessage(forTaskID taskID: Int) -> Bool

    /// Loads a task into memory (if needed) and returns it, for `task_status`
    /// inspection. Background folder tasks aren't necessarily in `loadedTasks`, so
    /// the plain `loadedTask(_:)` read isn't enough for the manager to inspect them.
    func autovisorLoadTask(_ taskID: Int) async -> NTMSTask?

    /// Why `task` stands paused (including a live engine `pausedIterationLimit` when
    /// no `.paused` step exists yet), matching External Autovisor's `task_status`.
    func autovisorPauseReason(of task: NTMSTask) -> AutovisorPauseReason?

    /// Re-renders the task's `conversation_log.md` (the "what the user sees" side of
    /// the audit pair vs `network_log.json`) for the task's current run. Fire-and-forget,
    /// best-effort, gated on `loggingEnabled` inside the implementation. Called per
    /// committed assistant turn and at step completion. Default is a no-op so non-orchestrator
    /// conformers (tests) need not implement it.
    func renderConversationLog(taskID: Int)

    /// Reports that the server could not reuse its prompt-prefix (KV) cache for a request.
    ///
    /// The service detects the miss; the orchestrator owns every user-visible surface, so it
    /// decides whether this one moves the status count, raises a banner, or both. Default is a
    /// no-op — like `renderConversationLog`, so the narrow test doubles need not implement it.
    func reportPrefixCacheMiss(_ miss: PrefixCacheMiss)

    /// Registers a request against a prompt-prefix chain from a service that has no ledger of
    /// its own.
    ///
    /// `DelegatedSupervisorAnswerService` is the caller this exists for: it is a stateless enum
    /// whose escalation recurses up the parent chain, so the recorder has to survive a hop, and
    /// it ALREADY takes this delegate as a required parameter — carrying the registration here
    /// means zero new parameters and zero churn across its nine test call sites. `LLMCallOwner`
    /// names it as a required `.chain`; it accumulates a real growing prefix (each question turn
    /// is appended to the same seeded conversation) and was never registered at all.
    ///
    /// Default is a no-op, like `reportPrefixCacheMiss`, so the narrow doubles need not implement
    /// it.
    func recordPrefixChainForTasklessCall(
        owner: LLMCallOwner, config: LLMConfig, messages: [ChatMessage]) async

    /// Puts a Supervisor message back at the HEAD of the task's queue after it was delivered but
    /// its wire turn was discarded.
    ///
    /// The planning-phase boundary is the only caller: it slices everything after the brief, so a
    /// human turn appended during the phase is destroyed there — and
    /// `consumeQueuedSupervisorMessage` already popped it, so without this it is gone. Delivering
    /// immediately is what lets the human actually steer the exploration ("look at the parser
    /// instead"); re-queueing is what makes that safe.
    ///
    /// Head, not tail, for the same reason as the consumption pipeline's failure path: a message
    /// the user queued during the phase must not jump ahead of one already in flight.
    func requeueSupervisorMessageAtHead(taskID: Int, roleID: String, text: String)
}

extension LLMStateDelegate {
    func renderConversationLog(taskID: Int) {}

    func reportPrefixCacheMiss(_: PrefixCacheMiss) {}

    func recordPrefixChainForTasklessCall(
        owner _: LLMCallOwner, config _: LLMConfig, messages _: [ChatMessage]) async {}

    func requeueSupervisorMessageAtHead(taskID _: Int, roleID _: String, text _: String) {}

    var autoCompactEnabled: Bool { true }

    var autoCompactBudgetPercent: Int { AppDefaults.autoCompactBudgetPercent }

    /// Default `.auto`, which without a probe answers `.promptTaught` — the protocol every
    /// existing double was written against.
    var toolCallingPreference: ToolCallingPreference { .auto }

    func updateContextFill(stepID _: String, taskID _: Int, fill _: ContextFill) {}

    func setContextCompacting(stepID _: String, taskID _: Int, _: Bool) {}

    func autovisorPauseReason(of task: NTMSTask) -> AutovisorPauseReason? {
        AutovisorPauseReason.resolve(
            run: task.runs.last,
            taskStatus: task.status,
            isPaused: task.derivedStatusFromActiveRun() == .paused,
            liveIterationLimitPause: false
        )
    }
}

// MARK: - LLMStreamingDelegate

/// Real-time streaming display and processing progress.
/// Used by LLMExecutionService streaming extensions only.
@MainActor
protocol LLMStreamingDelegate: AnyObject {
    /// Pre-creates an empty LLMMessage in the step's conversation at stream start.
    /// This allows the timeline to render the message immediately (with spinner)
    /// and stream content into it inline, avoiding visual jumps on commit.
    ///
    /// `isCompacting` names the stream a context-compaction epoch at birth rather than by a
    /// `markStreamingCompaction` call afterwards: the message reaches the feed before this
    /// method's own suspension (multi-task invariant #6) and the manager RESETS the mark on
    /// the way through, so a raise afterwards leaves a tick in which the epoch's row reads
    /// "Waiting…". Default `false` — every ordinary turn keeps its call site unchanged.
    func beginStreaming(
        stepID: String, taskID: Int, messageID: UUID, role: Role, isCompacting: Bool
    ) async
    /// Appends content to the streaming preview for a step.
    func appendStreamingPreview(stepID: String, taskID: Int, messageID: UUID, role: Role, content: String)
    /// Replaces the streaming preview content for a step in one shot.
    /// Used to rewind the on-screen preview when a Harmony tool-call marker is
    /// detected mid-flush, so partial prefixes (e.g. `<`, `<|`) don't linger.
    func replaceStreamingPreview(stepID: String, taskID: Int, messageID: UUID, role: Role, content: String)
    /// Appends thinking content to the streaming preview for a step.
    func appendStreamingThinking(stepID: String, taskID: Int, content: String)
    /// Commits streaming: fills the pre-created LLMMessage with final content and thinking,
    /// and appends the StepMessage for the turn (the id is minted per streaming turn, so no
    /// prior StepMessage carries it).
    func commitStreaming(stepID: String, taskID: Int, content: String, thinking: String?) async
    /// Discards a top-level looping generation: removes the pre-created empty
    /// `LLMMessage` (by `messageID`) and clears the streaming preview. Called by
    /// `performStreamingCall` instead of `commitStreaming` when an in-stream
    /// thinking loop breaks the stream for a top-level task.
    func discardStreaming(stepID: String, messageID: UUID, taskID: Int) async
    /// Reactive in-stream streaming-loop signal for a CHILD task: applies the
    /// per-task cooldown and fires the parent delegation interrupt. Returns
    /// whether the in-stream scanner should advance its throttle baseline
    /// (`true` = fired or in cooldown; `false` = no-waiter race, keep re-scanning).
    @discardableResult
    func noteStreamLoop(taskID: Int, stepID: String, signal: LoopSignal) -> Bool
    /// Clears the streaming preview for a step without committing.
    func clearStreamingPreview(stepID: String, taskID: Int)
    /// Updates the prompt-processing status for a step — the window between
    /// "request sent" and "first token". `.indeterminate` from stream start for
    /// every provider; refined to `.fraction` by servers that narrate their
    /// prefill. See `PromptProcessingStatus`.
    func updateStreamingProcessingStatus(stepID: String, taskID: Int, status: PromptProcessingStatus)
    /// Clears the prompt-processing status for a step.
    func clearStreamingProcessingStatus(stepID: String, taskID: Int)
    /// Marks the step as having received at least one stream delta of any
    /// kind. Called from the streaming service on EVERY delta (thinking,
    /// content, tool-call, harmony-buffered) so the UI can distinguish
    /// "Waiting" (nothing arrived yet) from "Generating" (tokens flowing
    /// but landing in invisible buffers like harmony tool-call args).
    /// Note: this flag alone cannot surface "Generating" once visible
    /// content/thinking exists — `markStreamingToolCall` covers the
    /// frozen-content case; a non-empty thinking preview is itself the
    /// indicator (no status row).
    /// Idempotent.
    func markStreamActivity(stepID: String, taskID: Int)
    /// Marks the step's live stream as having committed to tool-call
    /// emission — a Harmony envelope marker was detected or OpenAI
    /// tool-call deltas arrived. Drives two UI effects during the
    /// envelope/args assembly: keeps the Thinking loader animating
    /// (`MessageBubbleView.isThinkingStreaming` includes it — the
    /// envelope text streams into the thinking preview, which is the
    /// live indicator), and serves as the indicator's "Generating"
    /// fallback when the thinking preview is still empty (frozen
    /// pre-marker prose would otherwise suppress every status).
    /// Idempotent; reset by the next `beginStreaming` and cleared on
    /// commit/clear.
    func markStreamingToolCall(stepID: String, taskID: Int)
    /// Marks the step's live bubble as a COMPACTION rather than an ordinary turn, so the
    /// status row reads "Compacting…" instead of "Thinking…" / "Generating…".
    ///
    /// The summary call streams through the same delegate as any other turn — the user
    /// watches the summary being written, and its reasoning under the same disclosure — but
    /// it is not the model taking a step, and a bubble that says "Thinking…" while the app
    /// discards the conversation behind it is the one reading that must not happen.
    /// Cleared when the epoch ends, on every path including cancellation.
    func markStreamingCompaction(stepID: String, taskID: Int, _ isCompacting: Bool)
}

// MARK: - LLMMeetingDelegate

/// Meeting participant UI signals.
/// Used by LLMExecutionService team collaboration extensions.
@MainActor
protocol LLMMeetingDelegate: AnyObject {
    /// Signals that the given roles are currently participating in a meeting for this task.
    func setActiveMeetingParticipants(_ participantIDs: Set<String>, for taskID: Int)
    /// Clears the active meeting participant signal for this task.
    func clearActiveMeetingParticipants(for taskID: Int)
}

// MARK: - LLMExecutionDelegate

/// Composed delegate — full conformance for NTMSOrchestrator.
/// Individual LLMExecutionService extensions declare the narrower sub-protocol
/// they actually need (LLMStateDelegate, LLMStreamingDelegate, or LLMMeetingDelegate).
typealias LLMExecutionDelegate = LLMStateDelegate & LLMStreamingDelegate & LLMMeetingDelegate

extension LLMStateDelegate {
    var mcpJudgeOverride: LLMOverride? { nil }
    var macOSIntegrationsPolicy: MacOSIntegrationPolicy { .default }
    var macOSAdapters: MacOSSystemAdapters { .inert }

    func macOSApprovalDidBegin(_: MacOSApprovalRequest) {}
    func macOSApprovalDidEnd(taskID _: Int, stepID _: String, callKey _: String, createdAt _: Date) {}
    func clearAllMacOSApprovalRequests() {}
    func hasQueuedHumanMessage(forTaskID _: Int) -> Bool { false }

    func performAutovisorAction(
        _ action: AutovisorAction,
        as actor: AutovisorActor,
        within lifecycle: WorkFolderLifecycle
    ) async -> AutovisorActionResult {
        _ = actor
        return await performAutovisorAction(action, within: lifecycle)
    }
}
