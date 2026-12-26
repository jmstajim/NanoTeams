import Foundation

/// Reason a verb string failed to decode into a typed `ControlVerb` / `RoleVerb`.
/// Carries the manager-facing message the tool handler surfaces as `INVALID_ARGS`.
nonisolated struct AutovisorVerbError: Error, Hashable {
    let message: String
}

/// Task-lifecycle verbs for `control_task`. Modeling each verb (and its argument,
/// where one exists) as a case makes illegal verb/arg combinations unrepresentable:
/// `rename` always carries a non-empty title, `set_timeout` carries an optional
/// seconds value, and the no-arg verbs carry nothing. `parse(action:arg:)` is the
/// SINGLE decode boundary (the tool handler is its only caller), so the dispatch
/// switch needs no `default:` arm and the legal verb set lives in exactly one place.
nonisolated enum ControlVerb: Hashable {
    case start, pause, resume, stop, close, delete
    case rename(title: String)
    case setTimeout(seconds: TimeInterval?)

    /// `action` enum values surfaced to the LLM in the tool schema (display order).
    static let actionNames = ["start", "pause", "resume", "stop", "close", "delete", "rename", "set_timeout"]

    /// The refusals of a `timeout_seconds` value — one builder, read by `parse` and rendered by
    /// `RuntimePromptRegistry`. Until 2026-11-12 (F6 T3) the registry rendered an enum of sample
    /// texts and `parse` wrote the invalid-value refusal inline, so its wording could change under
    /// an unchanged fingerprint.
    enum TimeoutRefusal: Hashable, Sendable {
        case actionNotSetTimeout
        case argWithSetTimeout
        case negativeTimeout
        case invalidValue(String)
        case missingValue

        /// One of each, as the registry renders them.
        static let registrySamples: [(name: String, refusal: TimeoutRefusal)] = [
            ("actionNotSetTimeout", .actionNotSetTimeout),
            ("argWithSetTimeout", .argWithSetTimeout),
            ("negativeTimeout", .negativeTimeout),
            ("invalidValue", .invalidValue("abc")),
            ("missingValue", .missingValue),
        ]
    }

    /// runtime-prompt
    static func refusalMessage(_ refusal: TimeoutRefusal) -> String {
        switch refusal {
        case .actionNotSetTimeout:
            "timeout_seconds applies only with action: \"set_timeout\"."
        case .argWithSetTimeout:
            "`arg` applies only with `action: \"rename\"`. It was ignored here, so `set_timeout` would not have done what this call asked for — drop `arg` or pick the verb it belongs to."
        case .negativeTimeout:
            "set_timeout requires an integer >= 0 for `timeout_seconds`."
        case .invalidValue(let raw):
            "set_timeout accepts integer `timeout_seconds` (0 to clear). Got invalid value '\(raw)'."
        case .missingValue:
            "set_timeout requires integer `timeout_seconds` (0 to clear)."
        }
    }

    private static let arglessVerbs: [String: (verb: ControlVerb, name: String)] = [
        "start": (.start, "start"),
        "pause": (.pause, "pause"),
        "resume": (.resume, "resume"),
        "stop": (.stop, "stop"),
        "close": (.close, "close"),
        "delete": (.delete, "delete"),
    ]

    /// Decode a tool `action` + optional `arg` into a verb. `.failure` carries a
    /// human-readable reason (unknown action, or `rename` with an empty title).
    static func parse(
        action: String,
        arg: String?,
        timeoutSeconds: Int? = nil,
        rawTimeout: Any? = nil,
        surface: AutovisorSurface = .inApp
    ) -> Result<ControlVerb, AutovisorVerbError> {
        let stray = (arg ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let lowered = action.lowercased()
        if lowered != "set_timeout", hasTimeoutArgument(timeoutSeconds: timeoutSeconds, rawTimeout: rawTimeout) {
            return .failure(.init(message: refusalMessage(.actionNotSetTimeout)))
        }
        if let entry = arglessVerbs[lowered] {
            return validateNoArgument(entry.verb, name: entry.name, stray: stray, surface: surface)
        }
        switch lowered {
        case "rename":
            return parseRename(title: stray)
        case "set_timeout":
            return parseSetTimeout(stray: stray, timeoutSeconds: timeoutSeconds, rawTimeout: rawTimeout, surface: surface)
        default:
            return .failure(.init(message: "action must be one of: \(actionNames.joined(separator: ", "))."))
        }
    }

    private static func hasTimeoutArgument(timeoutSeconds: Int?, rawTimeout: Any?) -> Bool {
        timeoutSeconds != nil || (rawTimeout != nil && !(rawTimeout is NSNull))
    }

    private static func validateNoArgument(
        _ verb: ControlVerb,
        name: String,
        stray: String,
        surface: AutovisorSurface
    ) -> Result<ControlVerb, AutovisorVerbError> {
        guard stray.isEmpty else {
            let allowed = surface == .externalMCP
                ? "`arg` applies only with `action: \"rename\"`"
                : "`arg` applies only with `action: \"rename\"` or `action: \"set_timeout\"`"
            return .failure(.init(
                message: "\(allowed). It was ignored here, so `\(name)` would not have done what this call asked for — drop `arg` or pick the verb it belongs to."))
        }
        return .success(verb)
    }

    private static func parseRename(title: String) -> Result<ControlVerb, AutovisorVerbError> {
        guard !title.isEmpty else {
            return .failure(.init(message: "rename requires a non-empty title in `arg`."))
        }
        return .success(.rename(title: title))
    }

    private static func parseSetTimeout(
        stray: String,
        timeoutSeconds: Int?,
        rawTimeout: Any?,
        surface: AutovisorSurface
    ) -> Result<ControlVerb, AutovisorVerbError> {
        if surface == .externalMCP && !stray.isEmpty {
            return .failure(.init(message: refusalMessage(.argWithSetTimeout)))
        }
        if let seconds = timeoutSeconds {
            guard seconds >= 0 else {
                return .failure(.init(message: refusalMessage(.negativeTimeout)))
            }
            return .success(.setTimeout(seconds: seconds > 0 ? TimeInterval(seconds) : nil))
        }
        if let raw = rawTimeout, !(raw is NSNull) {
            let rawString = String(describing: raw)
            return .failure(.init(message: refusalMessage(.invalidValue(rawString))))
        }
        if surface == .externalMCP {
            return .failure(.init(message: refusalMessage(.missingValue)))
        }
        return parseInAppTimeout(stray)
    }

    private static func parseInAppTimeout(_ raw: String) -> Result<ControlVerb, AutovisorVerbError> {
        guard !raw.isEmpty else { return .success(.setTimeout(seconds: nil)) }
        guard let seconds = Double(raw), seconds.isFinite, seconds >= 0 else {
            return .failure(.init(
                message: "set_timeout needs a number of SECONDS in `arg` (or omit it / pass \"0\" to clear). Got '\(raw)'."
            ))
        }
        return .success(.setTimeout(seconds: seconds > 0 ? seconds : nil))
    }
}

/// Role-level verbs for `manage_role`. The cases that require feedback carry it as
/// a non-optional associated value (`requestChanges`/`correct`), so "request_changes
/// with no comment" is unrepresentable past the decode boundary; `restart`'s comment
/// is optional guidance. Same single-decode-boundary contract as `ControlVerb`.
nonisolated enum RoleVerb: Hashable {
    case restart(comment: String?)
    case accept
    case requestChanges(comment: String)
    case correct(comment: String)
    case finishAdvisory

    /// Every wire spelling, written ONCE. Three sites need them — the legal-set message,
    /// the reverse mapping for error text, and `parse` — and before this each spelled its
    /// own literals, so a renamed verb could be accepted by `parse`, absent from the
    /// "must be one of" list, and reported back under a fourth name.
    enum Wire {
        static let restart = "restart"
        static let accept = "accept"
        static let requestChanges = "request_changes"
        static let correct = "correct"
        static let finishAdvisory = "finish_advisory"
    }

    static let actionNames = [
        Wire.restart, Wire.accept, Wire.requestChanges, Wire.correct, Wire.finishAdvisory,
    ]

    /// The wire spelling of this verb, for error text that has to name it back.
    var autovisorVerbName: String {
        switch self {
        case .restart: Wire.restart
        case .accept: Wire.accept
        case .requestChanges: Wire.requestChanges
        case .correct: Wire.correct
        case .finishAdvisory: Wire.finishAdvisory
        }
    }

    static func parse(action: String, comment: String?) -> Result<RoleVerb, AutovisorVerbError> {
        let nonEmpty = comment.nonEmptyTrimmed
        switch action.lowercased() {
        case Wire.restart: return .success(.restart(comment: nonEmpty))
        case Wire.accept: return .success(.accept)
        case Wire.requestChanges:
            return requireComment(nonEmpty, verb: Wire.requestChanges, suffix: "describing what to change.") {
                .requestChanges(comment: $0)
            }
        case Wire.correct:
            return requireComment(nonEmpty, verb: Wire.correct, suffix: "with the correction.") {
                .correct(comment: $0)
            }
        case Wire.finishAdvisory: return .success(.finishAdvisory)
        default:
            return .failure(.init(message: "action must be one of: \(actionNames.joined(separator: ", "))."))
        }
    }

    private static func requireComment(
        _ comment: String?,
        verb: String,
        suffix: String,
        make: (String) -> RoleVerb
    ) -> Result<RoleVerb, AutovisorVerbError> {
        guard let comment else {
            return .failure(.init(message: "\(verb) requires `comment` \(suffix)"))
        }
        return .success(make(comment))
    }
}

/// A single write-action the Autovisor performs against the folder. The 9
/// management tools emit `ToolSignal` cases; their async handlers translate each
/// WRITE signal into one of these and call the single `performAutovisorAction`
/// delegate hook (read signals — `list_tasks`, `task_status` — read the snapshot
/// directly and never go through this type). One hook + one enum keeps the
/// `LLMStateDelegate` protocol (and its test mock) from sprouting ~16 methods.
nonisolated enum AutovisorAction: Hashable {
    /// Fire-and-forget create + start of a TOP-LEVEL visible task. `teamID` is a
    /// team id from the catalog, the `"generated"` sentinel, or nil (→ active team).
    case createManagedTask(title: String, brief: String, teamID: String?)
    /// Task lifecycle verb (`ControlVerb` carries any per-verb argument inline).
    case controlTask(taskID: Int, verb: ControlVerb)
    /// Role-level verb (`RoleVerb` carries the feedback where the verb needs it).
    case manageRole(taskID: Int, roleID: String, verb: RoleVerb)
    /// Answer a task's pending `ask_supervisor` as the folder's Supervisor.
    /// `roleID` is optional: omitted by the built-in manager (answers the first waiting
    /// step), optionally specified by an external agent when multiple roles are waiting.
    case answerTaskQuestion(taskID: Int, answer: String, roleID: String? = nil)
    /// Queue a steering message to a (running) task, optionally targeting a role.
    case messageTask(taskID: Int, text: String, roleID: String?)
    /// Set a task's review recurrence to a fixed interval. `intervalMinutes == 0`
    /// clears the recurrence.
    case scheduleTask(taskID: Int, intervalMinutes: Int)
    /// Replace the folder-wide Work Folder Context (the `{workFolderContext}` of every team whose
    /// prompt carries it). `expectedRevision` is the revision the writer read (`folder_status`,
    /// `ProjectSettings.contextRevision`): when given and the stored text's is another one,
    /// nothing is written — someone replaced the text after it was read. An external agent's
    /// precondition, required of it; the built-in manager writes unconditionally (`nil`).
    case setWorkFolderContext(content: String, expectedRevision: String? = nil)

    /// The task this action targets, if any. `nil` for folder-level actions
    /// (`createManagedTask`, `setWorkFolderContext`). Used by the orchestrator's
    /// self-guard to refuse any action aimed at the manager's own task.
    var targetTaskID: Int? {
        switch self {
        case .controlTask(let id, _),
             .manageRole(let id, _, _),
             .answerTaskQuestion(let id, _, _),
             .messageTask(let id, _, _),
             .scheduleTask(let id, _):
            return id
        case .createManagedTask, .setWorkFolderContext:
            return nil
        }
    }
}

/// Timeout state echoed on a successful `control_task` `set_timeout` reply across both built-in
/// and external Autovisor surfaces. `deadline_at` and `remaining` are present only while the
/// task's latest run is still going (`NTMSOrchestrator.runIsStillGoing`).
nonisolated struct AutovisorTimeoutInfo: Codable, Hashable, Sendable {
    var value: Int
    var deadline_at: String?
    var remaining: Int?
}

/// Result of a `performAutovisorAction` call, formatted into the tool-result
/// envelope the manager LLM sees.
nonisolated struct AutovisorActionResult: Hashable {
    var ok: Bool
    var message: String
    /// Set by `createManagedTask` so the manager can reference the new task.
    var createdTaskID: Int?
    /// The call to make next, arguments already filled in. Rides the envelope's `next`
    /// slot, which the collaboration path left permanently empty until `NextHint` moved
    /// into `Domain/` — see that type's doc comment for the incident.
    var next: NextHint?
    /// What a success that is not a plain `ok` came to — an external call reports it as its
    /// `status` (`AutovisorReply.outcome`).
    var outcome: AutovisorActionOutcome?
    /// Which refusal a failure is, when it is one an external agent branches on — its error code
    /// on that surface (`AutovisorReply.failureKind`). `nil` for a success and for every other
    /// failure.
    var failure: AutovisorActionFailure?
    /// Timeout telemetry returned on a successful `control_task` `set_timeout` action.
    var timeout: AutovisorTimeoutInfo?
    /// Advisory warnings attached to a successful action's envelope `meta.warnings`.
    var warnings: [String] = []
    /// Structured error details riding alongside `failure` (e.g. `["elapsed": "..."]` on a
    /// `set_timeout` refusal).
    var errorDetails: [String: String]?

    init(
        ok: Bool,
        message: String,
        createdTaskID: Int? = nil,
        next: NextHint? = nil,
        timeout: AutovisorTimeoutInfo? = nil,
        warnings: [String] = [],
        errorDetails: [String: String]? = nil
    ) {
        self.ok = ok
        self.message = message
        self.createdTaskID = createdTaskID
        self.next = next
        self.timeout = timeout
        self.warnings = warnings
        self.errorDetails = errorDetails
    }

    static func success(_ message: String, createdTaskID: Int? = nil, next: NextHint? = nil)
        -> AutovisorActionResult {
        .init(ok: true, message: message, createdTaskID: createdTaskID, next: next)
    }

    static func failure(_ message: String, next: NextHint? = nil) -> AutovisorActionResult {
        .init(ok: false, message: message, next: next)
    }
}

/// A failure an external agent branches on, by cause — each is its own error code on the hosted
/// MCP surface. The built-in manager also surfaces `.invalidArgs` as `INVALID_ARGS`.
nonisolated enum AutovisorActionFailure: Hashable, Sendable {
    case taskNotFound
    case roleNotFound
    case notWaiting
    case limitReached
    /// A verb that would lift the person's Pause (`AutovisorReply.pausedByThePerson`).
    case pausedByPerson
    /// The Work Folder Context was replaced after the writer read it, so its write was refused
    /// (`AutovisorReply.workFolderContextChangedSinceRead`).
    case contextChanged
    /// An argument value failed runtime validation against current task state (e.g. `set_timeout`
    /// at or below the elapsed time of a run still going).
    case invalidArgs
}

/// A success that is not a plain `ok`: the action landed, and left something standing that the
/// caller should know about without reading the message.
nonisolated enum AutovisorActionOutcome: String, Hashable, Sendable {
    /// A message waits in a task the person paused in the app, which stays paused.
    case queuedPausedByPerson = "queued_paused_by_person"
    /// An answer landed in a task the person paused in the app, which stays paused.
    case answeredPausedByPerson = "answered_paused_by_person"
    /// A role decision — accept, request changes, restart, finish — is recorded in a task the
    /// person paused in the app, which stays paused: the team acts on it once they resume it.
    case recordedPausedByPerson = "recorded_paused_by_person"
}

/// Pure derivations of a task's *own* status for the manager's `task_status` tool.
/// Kept Foundation-only + `nonisolated` so it's unit-testable without the orchestrator.
/// The live token-activity signal is injected as a parameter (never read here) so
/// the whole type stays orchestrator-free and trivially testable.
nonisolated enum AutovisorStatus {
    /// The failure detail for the inspected task, derived from its OWN latest run —
    /// NOT the global error banner (which can belong to a different task and would
    /// mislead the manager into acting on a healthy one). Returns the failed step's
    /// recorded note (`completeStepFailure` appends it as a `StepMessage`), a generic
    /// per-task fallback, or `nil` when the task hasn't failed.
    static func lastError(for task: NTMSTask) -> String? {
        guard let run = task.runs.last,
              let failed = run.steps.first(where: { $0.status == .failed })
        else { return nil }
        if let note = failed.messages.last(where: { $0.content.hasPrefix("LLM error") }) {
            return note.content
        }
        // Failures that never ran through the role tool loop write their detail into the
        // tool call's error ENVELOPE, not as an `"LLM error"`-prefixed `StepMessage` —
        // `runTeamGeneration` is the one that matters (`makeErrorEnvelope(message:)`).
        // Without this the manager was handed the tautology `Role '…' failed.` for a
        // decode error the harness held in full. Observed 2026-08-07: it noticed
        // ("The failure message is vague"), asked for the diagnosis, got none, and
        // restarted blind — which then destroyed the envelope it had asked for.
        if let envelopeError = failed.toolCalls.reversed()
            .lazy
            .filter({ $0.isError == true })
            .compactMap(\.errorMessage)
            .first
        {
            return envelopeError
        }
        // The synthetic generation step's id is an opaque UUID that names no role, so the
        // tautology below would hand the manager `Role 'team_generation_<uuid>' failed.`
        // Say what actually happened and what fixes it — `control_task resume` and
        // `manage_role restart` on that id both re-enter generation.
        if failed.isTeamGenerationStep {
            return "Team generation failed for this task; its record carries no detail. "
                + "Retry generation before the team can run."
        }
        return "Role '\(failed.effectiveRoleID)' failed."
    }

    // MARK: - Timing

    /// Most recent activity timestamp for a step: the last FINALIZED message (not
    /// `llmConversation`, whose entry is pre-created at response START), the last
    /// tool call, the step's own creation, or the live token-activity timestamp.
    static func lastActivity(step: StepExecution, lastStreamActivityAt: Date?) -> Date {
        var latest = step.createdAt
        if let m = step.messages.last?.createdAt, m > latest { latest = m }
        if let t = step.toolCalls.last?.createdAt, t > latest { latest = t }
        if let s = lastStreamActivityAt, s > latest { latest = s }
        return latest
    }

    /// Seconds since the role last produced anything (message / tool call / token /
    /// progress).
    ///
    /// **`now` MUST be a `MonotonicClock` stamp** — every source `lastActivity` reads
    /// is stamped with `MonotonicClock.shared.now()`, which runs ahead of wall clock
    /// by the drift accumulated at stamp time (measured: p99 37s, max 40s in a live
    /// parallel test worker). A wall-clock `now` understates idle by exactly that
    /// drift, and the `max(0, ...)` clamp turns the shortfall into a hard 0 — which
    /// silently suppresses the HANG verdict. Defaulted so callers cannot get it wrong;
    /// pinned by `AutovisorStatusTimingTests.testIdleSeconds_isMeasuredOnTheStampingClock_notWallClock`.
    static func idleSeconds(
        step: StepExecution,
        now: Date = MonotonicClock.shared.now(),
        lastStreamActivityAt: Date?
    ) -> Int {
        max(0, Int(now.timeIntervalSince(lastActivity(step: step, lastStreamActivityAt: lastStreamActivityAt))))
    }

    /// Seconds the role has been executing (to completion if finished, else to `now`).
    /// Same clock contract as `idleSeconds`: `now` is compared against
    /// `step.createdAt`/`completedAt`, both `MonotonicClock` stamps.
    static func roleElapsedSeconds(step: StepExecution, now: Date = MonotonicClock.shared.now()) -> Int {
        max(0, Int((step.completedAt ?? now).timeIntervalSince(step.createdAt)))
    }

    /// Seconds since the run started, or nil if there is no run.
    ///
    /// Same clock contract as the two above, and for the same operand: `run.createdAt` is a
    /// `MonotonicClock` stamp, so a wall-clock `now` understates the age by the accumulated
    /// drift and `max(0, ...)` clamps the shortfall to a flat 0. It was the one member of this
    /// trio without the default — inert only because its single caller happens to pass the
    /// right clock, which is precisely the state a second caller would end.
    ///
    /// It stops when the run's work does: at the task's close, else — when every step has
    /// finished (done, failed, or done and awaiting acceptance) — at the last step's completion.
    /// Until 2026-11-09 it counted to `now` forever: a task closed yesterday reported a day of
    /// work, and one in Review kept growing while nobody worked on it. A paused, waiting or
    /// unstarted step keeps it counting — the run timeout counts those too.
    static func taskElapsedSeconds(run: Run?, closedAt: Date? = nil, now: Date = MonotonicClock.shared.now()) -> Int? {
        guard let run else { return nil }
        let end = closedAt ?? finishedAt(run) ?? now
        return max(0, Int(end.timeIntervalSince(run.createdAt)))
    }

    /// When the last step of `run` finished, if every step has — `nil` while any is still to do.
    private static func finishedAt(_ run: Run) -> Date? {
        var latest: Date?
        for step in run.steps {
            switch step.status {
            case .done, .failed, .needsApproval:
                guard let completedAt = step.completedAt else { return nil }
                latest = max(latest ?? completedAt, completedAt)
            case .pending, .running, .paused, .needsSupervisorInput:
                return nil
            }
        }
        return latest
    }

    /// True while the step's most recent tool call is still executing (result not
    /// yet recorded) — a legitimately long tool (e.g. `run_xcodebuild`) emits no
    /// tokens but the role is NOT hung. `analyze_image` / `create_team` placeholders
    /// carry a non-nil interim `resultJSON`, so they read as "done" here, not in-flight.
    static func hasToolInFlight(step: StepExecution) -> Bool {
        step.toolCalls.last.map { $0.resultJSON == nil } ?? false
    }

    // MARK: - Resumability

    /// Whether `control_task resume` will genuinely continue this step.
    ///
    /// Names an AFFORDANCE, not a diagnosis — a paused step is the one state the
    /// manager's triage has no verdict for: `AutovisorStuckEvaluator` returns
    /// `.notStuck` for anything that isn't `.running`, so `stuck`, `idle_seconds`
    /// and `running_tool` are all structurally absent, and `elapsed_seconds` keeps
    /// counting through app downtime (`StatusRecoveryService` never sets
    /// `completedAt`). Left to infer, a manager reads "hours with nothing
    /// happening" and reaches for `manage_role restart`, which wipes the
    /// conversation and every tool call it was about to continue from.
    ///
    /// Mirrors `resumeRun` branch 3 exactly: a `.paused` step whose role is still
    /// `.working` (deliberate pause) or is `.idle` with preserved history (the
    /// app-quit shape `StatusRecoveryService` produces — it is the only writer of
    /// `.idle` alongside a `.paused` step). **Keep in lock-step with
    /// `NTMSOrchestrator.resumeRun`**: drift here promises the manager a resume the
    /// runtime would silently drop.
    ///
    /// `pausedByThePerson`: the task stands in the person's Pause, which `control_task resume`
    /// is refused (D-M18, 2026-11-12) — so nothing is resumable by the reader of this flag.
    static func isResumable(
        step: StepExecution,
        roleStatus: RoleExecutionStatus?,
        taskIsClosed: Bool,
        pausedByThePerson: Bool = false
    ) -> Bool {
        guard !taskIsClosed, !pausedByThePerson, step.status == .paused else { return false }
        // The synthetic generation step belongs to no roster, so it has no `roleStatuses`
        // entry and neither arm below could ever fire — but `resumeRun` short-circuits to
        // `spawnTeamGeneration` for it, ahead of branch 3, so `.paused` IS resumable.
        // Step-local and exact: the success arm writes `.done`, so a task that adopted a
        // team never carries a `.paused` generation step.
        if step.isTeamGenerationStep { return true }
        if roleStatus == .working { return true }
        return roleStatus == .idle && !(step.messages.isEmpty && step.llmConversation.isEmpty)
    }

    // MARK: - Accept-rejection advice

    /// The one sentence explaining WHY `control_task close` finalizes a Review task.
    /// Shared by the accept-rejection advice below and `handleTaskStatus`'s close hint
    /// so the two channels a manager reads in one pass cannot drift apart (a third,
    /// hand-authored copy lives in the manager prompt's §Review line, which is pinned).
    static let closeAcceptsEverything = "close accepts every role's output"

    /// The `control_task close` call, arguments filled in — the machine-copyable twin of
    /// `closeAcceptsEverything`.
    ///
    /// ONE factory for both surfaces a manager can meet this state on: `task_status`'s
    /// success envelope (pull) and an `accept` rejection (push). They were built
    /// independently and the doc comments on both already warned that they must not
    /// drift; a shared factory is the only version of that guarantee that cannot rot.
    static func closeTaskHint(taskID: Int, reason: String) -> NextHint {
        NextHint(
            suggested_cmd: ToolNames.controlTask,
            suggested_args: ["task_id": .int(taskID), "action": .string("close")],
            reason: reason
        )
    }

    /// What a rejected `manage_role accept` hands back: the prose remedy and the call to
    /// make instead. Two halves of one answer, so no arm of the table can supply one and
    /// forget the other.
    nonisolated struct AcceptRejectionAdvice: Hashable {
        var prose: String
        var next: NextHint
    }

    /// runtime-prompt
    ///
    /// Manager-facing remedy appended (never substituted) to a `manage_role accept`
    /// rejection in `applyAcceptRole`'s `.reject` arm. The raw `acceptanceErrors`
    /// string names the fact ("Role already completed") but not the way out, and the
    /// manager has no other recovery channel — `ToolErrorNotePolicy.direction` never runs for
    /// collaboration-path tools, and the Autovisor error funnel passes no `next` hint
    /// (the envelope has the slot; `applyAutovisorAction` leaves it empty). Observed
    /// 2026-08-11: a manager facing a Review task tried `accept` on the `.done` role,
    /// got the bare fact, and stalled instead of `control_task close`.
    ///
    /// String-only ON PURPOSE: returning a `NextHint` here would make `AutovisorStatus`
    /// the first Domain type to reference one from `Services/Tools` — the boundary the
    /// `StepToolCall.errorMessage` placement deliberately kept. The machine-copyable
    /// close hint rides the `task_status` success envelope instead (`handleTaskStatus`).
    ///
    /// `taskReadyToClose` MUST be `NTMSTask.isReadyForFinalAcceptance` — the canonical
    /// "Review with nothing left at a per-role gate" predicate every review affordance
    /// keys on. A bare "derives Review" test is NOT it: the `onlyAcceptanceOrComplete`
    /// arm of `derivedStatusFromActiveRun` also derives Review while a sibling still
    /// holds a live `.needsAcceptance` gate, and advising close there sweeps that
    /// role's output past the Supervisor unreviewed (`finalizeRoleStatusesForClose`
    /// rewrites the gate to `.done` — the silent acceptance `RoleStepReconciler`
    /// refuses to perform). `isChatModeTask` covers the branch that predicate can never
    /// reach (chat is excluded from it by definition): a chat task's completed
    /// producing role rejects here too, and its honest exit is also close — a chat
    /// task runs until closed. `.needsAcceptance` returns nil — `routeAccept` never
    /// rejects it. Every tool named must survive `AutovisorGoalLint.scanStrict`
    /// (pinned by `AutovisorActionTests.testAcceptAdvice_namesOnlyManagerTools`).
    static func acceptRejectionAdvice(
        roleStatus: RoleExecutionStatus?,
        isChatModeTask: Bool,
        taskReadyToClose: Bool,
        taskID: Int,
        roleID: String
    ) -> AcceptRejectionAdvice? {
        guard let roleStatus else {
            return .init(
                prose: "call task_status for each role's current status",
                next: statusHint(taskID: taskID, reason: "No status entry for this role — read the per-role view first."))
        }
        switch roleStatus {
        case .needsAcceptance:
            return nil
        case .done, .accepted:
            return doneOrAcceptedAdvice(
                isChatModeTask: isChatModeTask, taskReadyToClose: taskReadyToClose, taskID: taskID)
        case .working:
            return .init(
                prose: "wait for it to finish, or steer it with message_task",
                next: statusHint(taskID: taskID, reason: "The role is still working — check its progress before steering it."))
        case .failed:
            // Names the RECOVERABLE verbs only — `delete` is an irreversible cascade
            // (removes delegated children too) and must not ride an error string a
            // small model may obey verbatim; the prompt's Failed triage owns that call.
            return .init(
                prose: "restart it with manage_role restart plus guidance, or control_task stop if the task no longer serves the goal",
                next: restartHint(taskID: taskID, roleID: roleID, reason: "The role failed — restart it with a comment saying what to do differently."))
        case .revisionRequested:
            return .init(
                prose: "a revision is already in flight; check task_status for its progress",
                next: statusHint(taskID: taskID, reason: "A revision is already in flight — check its progress."))
        case .idle, .ready:
            return .init(
                prose: "it has not produced work to accept yet; task_status shows its progress",
                next: statusHint(taskID: taskID, reason: "The role has produced nothing to accept yet."))
        case .skipped:
            // Restart is not free: it cascades. Say so, so the manager weighs it against
            // downstream roles whose accepted work the reset would discard.
            return .init(
                prose: "it was skipped; manage_role restart re-runs it and resets its downstream roles",
                next: restartHint(taskID: taskID, roleID: roleID, reason: "The role was skipped — restarting it also resets its downstream roles."))
        }
    }

    private static func doneOrAcceptedAdvice(
        isChatModeTask: Bool,
        taskReadyToClose: Bool,
        taskID: Int
    ) -> AcceptRejectionAdvice {
        // Deliberately does NOT repeat the table facts ("already completed" /
        // "already accepted"): the composed message would read the fact twice, and
        // the duplicate substring let the replace-not-append mutation slip past the
        // existing `failsWithSpecificReason` pin (its needle matched the advice alone).
        if taskReadyToClose {
            return .init(
                prose: "nothing further awaits per-role acceptance; finalize with control_task close (\(closeAcceptsEverything))",
                next: closeTaskHint(
                    taskID: taskID,
                    reason: "Nothing further awaits per-role acceptance; \(closeAcceptsEverything)."))
        }
        if isChatModeTask {
            return .init(
                prose: "nothing awaits acceptance on it; a chat task runs until control_task close ends it",
                next: closeTaskHint(
                    taskID: taskID,
                    reason: "A chat task never finishes on its own; \(closeAcceptsEverything)."))
        }
        return .init(
            prose: "no acceptance is pending for it; other roles may still be active — check task_status",
            next: statusHint(taskID: taskID, reason: "Other roles may still be active — see what remains."))
    }

    /// `task_status` for this task — the fallback next call for every arm whose
    /// remedy is "go look", and the one call that is always safe to suggest.
    private static func statusHint(taskID: Int, reason: String) -> NextHint {
        NextHint(
            suggested_cmd: ToolNames.taskStatus,
            suggested_args: ["task_id": .int(taskID)],
            reason: reason
        )
    }

    /// `manage_role restart` for this role. `comment` is deliberately absent — the
    /// guidance is the manager's to write, and a filled-in placeholder would be
    /// copied verbatim by exactly the models this hint exists for.
    private static func restartHint(taskID: Int, roleID: String, reason: String) -> NextHint {
        NextHint(
            suggested_cmd: ToolNames.manageRole,
            suggested_args: [
                "task_id": .int(taskID), "role_id": .string(roleID), "action": .string("restart"),
            ],
            reason: reason
        )
    }
}
