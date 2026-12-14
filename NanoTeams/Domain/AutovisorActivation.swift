import Foundation

/// Configures WHEN the Autovisor wakes up to run a review pass.
///
/// The periodic *schedule* itself does NOT live here — it lives on the manager
/// task's `recurrence` (so the existing automation scheduler picks it up via
/// `recurringTaskIDsDue`). This struct carries the **event-driven** triggers,
/// persisted inside `ProjectSettings` (`settings.json`). There is no throttle:
/// an event wakes the manager immediately when it's idle, or is injected into its
/// live conversation when it's already running (mid-review delivery).
///
/// `onTaskNeedsSupervisor` is special: besides waking the manager, it gates the
/// auto-answer suppression. When it is `false`, the universal-supervisor behavior
/// is OFF and tasks fall back to the normal auto-answer / human-wait path (so they
/// never hang waiting for a manager that won't be woken).
nonisolated struct AutovisorActivation: Codable, Hashable {
    /// Wake when any top-level folder task enters `.needsSupervisorInput` so the
    /// manager can answer it as the folder's Supervisor. Also the master gate for
    /// auto-answer suppression (see type doc).
    var onTaskNeedsSupervisor: Bool
    /// Wake when a folder task halts unexpectedly and needs manager triage.
    ///
    /// Two conditions share this flag, and the rationale is restated per member here rather
    /// than only at the triggers (CLAUDE.md #119 — a reason recorded once for a class is
    /// what guarantees nobody re-checks it for the next member):
    /// • the task derives `.failed` — remedy `manage_role restart` or `control_task`;
    /// • the task was paused by the run-timeout watchdog (`pause_reason: "timed_out"`) —
    ///   remedy `control_task set_timeout` (raise above `elapsed_seconds` or clear with `0`)
    ///   before `control_task resume`, or `control_task close` / `stop`.
    /// A hard watchdog pause stops execution even when the user disables heuristic stuck
    /// detection (`onTaskStuck`), so it belongs with `.failed` rather than `.stuck`.
    var onTaskFailed: Bool
    /// Wake when a folder task is parked on the Supervisor's REVIEW DECISION.
    ///
    /// Two conditions share this flag, and the rationale is restated per member here rather
    /// than only at the triggers (CLAUDE.md #119 — a reason recorded once for a class is
    /// what guarantees nobody re-checks it for the next member):
    /// • the whole task finished and derives `.needsSupervisorAcceptance` — remedy
    ///   `control_task close`;
    /// • one role finished and the pipeline is STALLED at a mid-pipeline acceptance gate
    ///   while the task still derives `.running` — remedy `manage_role accept`.
    /// The remedies differ; the question put to the manager ("something is waiting on your
    /// review decision") is identical, which is why they are one toggle. The acceptance mode
    /// that produces mid-pipeline gates is a per-team setting most users never open, so a
    /// separate flag would ask them something they have no basis to answer.
    var onTaskCompleted: Bool
    /// Wake when a new (e.g. human-created) top-level task appears. Consumed by
    /// `wakeAutovisorForEvents` against the orchestrator's seen-task set.
    var onTaskCreated: Bool
    /// Wake when a top-level task's role looks stuck — caught in a tool/output
    /// loop or hung (token silence) on a `.running` role. Evaluated only by the
    /// per-minute poll backstop (`computeStuckTaskIDs`), never on the hot
    /// engine-state observer path.
    var onTaskStuck: Bool

    /// Sleep timer master switch (ON by default): when on, the Autovisor turns
    /// itself off `autoDisableAfterSeconds` after being enabled. Persisted as an
    /// explicit Bool (not an optional duration) so a user's "off" choice survives
    /// re-encode — `encodeIfPresent` would drop a nil and decode would resurrect
    /// the on-by-default.
    var autoDisableEnabled: Bool

    /// Sleep-timer duration: seconds after enabling at which the Autovisor turns
    /// itself off (when `autoDisableEnabled`). Only this DURATION persists — the
    /// armed deadline is in-memory on the orchestrator (`autovisorAutoDisableAt`)
    /// and re-arms fresh on every app launch / folder open with the feature on.
    /// Floored at `minAutoDisableSeconds`.
    var autoDisableAfterSeconds: TimeInterval

    init(
        onTaskNeedsSupervisor: Bool = true,
        onTaskFailed: Bool = true,
        onTaskCompleted: Bool = true,
        onTaskCreated: Bool = false,
        onTaskStuck: Bool = true,
        autoDisableEnabled: Bool = true,
        autoDisableAfterSeconds: TimeInterval = AutovisorConstants.defaultAutoDisableAfterSeconds
    ) {
        self.onTaskNeedsSupervisor = onTaskNeedsSupervisor
        self.onTaskFailed = onTaskFailed
        self.onTaskCompleted = onTaskCompleted
        self.onTaskCreated = onTaskCreated
        self.onTaskStuck = onTaskStuck
        self.autoDisableEnabled = autoDisableEnabled
        self.autoDisableAfterSeconds = Self.clampAutoDisable(autoDisableAfterSeconds)
    }

    /// The sleep-timer duration when the timer is on, nil when off — the single
    /// shape the orchestrator's re-arm guard and the persist-path change
    /// detection both key on.
    var effectiveAutoDisableAfterSeconds: TimeInterval? {
        autoDisableEnabled ? autoDisableAfterSeconds : nil
    }

    // Forward-compatible decode: missing sub-fields fall back to defaults so adding
    // a trigger in a future version doesn't reject existing settings.json. Delegates
    // to `init(...)` so the clamps execute in exactly one place (the
    // `AutovisorTuning` funnel pattern).
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            onTaskNeedsSupervisor: try c.decodeIfPresent(Bool.self, forKey: .onTaskNeedsSupervisor) ?? true,
            onTaskFailed: try c.decodeIfPresent(Bool.self, forKey: .onTaskFailed) ?? true,
            onTaskCompleted: try c.decodeIfPresent(Bool.self, forKey: .onTaskCompleted) ?? true,
            onTaskCreated: try c.decodeIfPresent(Bool.self, forKey: .onTaskCreated) ?? false,
            onTaskStuck: try c.decodeIfPresent(Bool.self, forKey: .onTaskStuck) ?? true,
            autoDisableEnabled: try c.decodeIfPresent(Bool.self, forKey: .autoDisableEnabled) ?? true,
            autoDisableAfterSeconds: try c.decodeIfPresent(TimeInterval.self, forKey: .autoDisableAfterSeconds)
                ?? AutovisorConstants.defaultAutoDisableAfterSeconds
        )
    }

    /// Bounds the sleep-timer duration: floored at the scheduler's once-a-minute
    /// resolution (a sub-minute value could never be honored on time) and capped
    /// at the Settings steppers' ceiling (a hand-edited huge Double would trap the
    /// editor's `Int(_:)` seconds→h/m conversion).
    static func clampAutoDisable(_ seconds: TimeInterval) -> TimeInterval {
        min(max(AutovisorConstants.minAutoDisableSeconds, seconds),
            AutovisorConstants.maxAutoDisableSeconds)
    }

    /// Returns a copy with `autoDisableAfterSeconds` re-floored. Mirrors
    /// `AutovisorTuning.clamped()`: the Settings editor's bindings mutate the fields
    /// directly (bypassing the `init` clamp), so the persist path
    /// (`updateAutovisorActivation`) re-applies the floor through this. Delegates to
    /// `init(...)` so the floor executes in exactly one place.
    func clamped() -> AutovisorActivation {
        AutovisorActivation(
            onTaskNeedsSupervisor: onTaskNeedsSupervisor,
            onTaskFailed: onTaskFailed,
            onTaskCompleted: onTaskCompleted,
            onTaskCreated: onTaskCreated,
            onTaskStuck: onTaskStuck,
            autoDisableEnabled: autoDisableEnabled,
            autoDisableAfterSeconds: autoDisableAfterSeconds
        )
    }

    static let `default` = AutovisorActivation()
}

/// What the `.autovisor` destination shows — `AutovisorPolicy.detailPane`.
nonisolated enum AutovisorDetailPane: Equatable, Sendable {
    /// The start page: driver, goal, Enable. Every switched-off state, for both drivers.
    case setup
    /// The external agent's pane: its agents, its tasks, its activity.
    case externalAgent
    /// The built-in manager's chat — its hidden task on the TeamBoard.
    case managerChat(taskID: Int)
}

/// Pure decision rules for the Autovisor's universal-supervisor behavior.
nonisolated enum AutovisorPolicy {
    /// Whether the Autovisor manager acts as this task's Supervisor — the
    /// auto-answer suppression gate in `handleSupervisorAutoAnswer`. When true,
    /// the task's `ask_supervisor` questions are NOT auto-answered; the step
    /// parks at `.needsSupervisorInput`, the engine pauses, and the manager is
    /// woken to answer.
    ///
    /// The manager is the task's Supervisor iff the feature + needs-supervisor
    /// trigger are on, the task is top-level (delegation children route
    /// `ask_supervisor` back to their delegating role), and the task isn't the
    /// manager itself — the manager carries no `ask_supervisor` at all
    /// (`resolveToolSchemas` excludes it for the autovisor template), and
    /// excluding it here keeps the generic auto-answer fallback live for its
    /// task instead of creating a self-supervision deadlock.
    static func supervisesTask(
        taskID: Int,
        parentTaskID: Int?,
        autovisorEnabled: Bool,
        activation: AutovisorActivation,
        autovisorTaskID: Int?,
        driver: AutovisorDriver = .builtInModel,
        origin: TaskOrigin? = nil
    ) -> Bool {
        guard autovisorEnabled, parentTaskID == nil, autovisorTaskID != taskID else { return false }
        switch driver {
        case .builtInModel:
            return activation.onTaskNeedsSupervisor
        case .externalAgent:
            return origin?.isExternalAgent == true
        }
    }

    /// The folder-level half of `supervisesTask`, for surfaces that hold no task: does the
    /// manager supervise this folder's ordinary top-level tasks at all? True exactly when
    /// `supervisesTask` would be true for a top-level task that is not the manager's own —
    /// the case the role editor, the wire preview and the badge describe when they ask whether
    /// a human would be there to approve a `bash` command (`ApprovalPresence`).
    /// Under `.externalAgent`, ordinary human tasks in the folder are NOT under the external agent.
    static func supervisesTopLevelTasks(
        autovisorEnabled: Bool,
        activation: AutovisorActivation,
        driver: AutovisorDriver = .builtInModel
    ) -> Bool {
        guard driver == .builtInModel else { return false }
        return autovisorEnabled && activation.onTaskNeedsSupervisor
    }

    /// Whether the Autovisor can be ENABLED in the current work folder.
    ///
    /// The manager only does anything when there is a real, user-chosen work
    /// folder — `ensureAutovisorTeam` / `ensureAutovisorTask` both no-op in
    /// default (internal) storage, which has nothing to manage. So persisting
    /// `autovisorEnabled = true` without one would leave the toggle reading "ON"
    /// with no manager task or engine behind it: a dead, misleading control.
    /// The single source of truth shared by the `setAutovisorEnabled` guard and
    /// the Watchtower pill's visibility — keep them in lockstep.
    static func canEnable(hasRealWorkFolder: Bool) -> Bool {
        hasRealWorkFolder
    }

    /// Whether the persisted Autovisor goal is still "unset" — empty/whitespace, or
    /// the seeded `AutovisorConstants.defaultGoal` placeholder the user hasn't
    /// replaced. A manager with an unset goal would run on the "explore & wait"
    /// placeholder, so every surface treats it as "not configured yet".
    ///
    /// We deliberately do NOT track legacy default strings: a real goal that happens
    /// to equal the *current* default re-prompts setup, which is acceptable (the
    /// customization is invisible to us either way). The match is EXACT (after
    /// trimming) — a real goal that merely contains the default as a substring is
    /// not "unset".
    static func goalIsUnset(_ goal: String) -> Bool {
        let trimmed = goal.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty || trimmed == AutovisorConstants.defaultGoal
    }

    // MARK: - Setup routing
    //
    // Two rules, because "setup" answers two different questions and one predicate
    // cannot serve both:
    //
    // • DESTINATION — which pane does `.autovisor` render? (`showsSetupPane`)
    // • INTERCEPT — may an OFF→ON click enable in place, or must it route through
    //   setup first? (`requiresSetupBeforeEnabling`)
    //
    // They used to be one predicate keyed on the goal, which made a disabled manager
    // with a real goal render a CHAT it could never drive — a dead surface with no
    // visible way back. Widening that single predicate to "disabled ⇒ setup" would
    // have fixed the pane and broken the pill: it could never turn the Autovisor on
    // again, only navigate.
    //
    // The earlier divergence hazard (an intercept routing to "setup" while the pane
    // showed the chat) is now structurally impossible rather than merely coordinated:
    // every disabled state shows setup, and the intercept only ever fires while
    // disabled — so `requiresSetupBeforeEnabling ⟹ showsSetupPane(enabled: false)`
    // holds by construction. Pinned by `AutovisorPolicyTests`.

    /// Whether the `.autovisor` destination renders the SETUP pane (goal + Enable)
    /// rather than the manager chat — the routing rule for
    /// `MainLayoutView.autovisorDetail` and the sidebar menu label that names it.
    ///
    /// Setup unless the manager exists AND is enabled (for `.builtInModel`), or unless
    /// enabled (for `.externalAgent`, which needs no built-in manager task).
    static func showsSetupPane(
        taskExists: Bool,
        enabled: Bool,
        driver: AutovisorDriver = .builtInModel
    ) -> Bool {
        switch driver {
        case .builtInModel:
            return !taskExists || !enabled
        case .externalAgent:
            return !enabled
        }
    }

    /// The pane the `.autovisor` destination renders — `showsSetupPane` resolved into a
    /// route, so the view and the sidebar's "Open Setup" / "Open Chat" label read one rule
    /// (CLAUDE.md #373). The start page is where the driver is chosen, so it stands for both
    /// drivers while the Autovisor is off.
    static func detailPane(
        managerTaskID: Int?,
        enabled: Bool,
        driver: AutovisorDriver
    ) -> AutovisorDetailPane {
        if showsSetupPane(taskExists: managerTaskID != nil, enabled: enabled, driver: driver) {
            return .setup
        }
        switch driver {
        case .externalAgent:
            return .externalAgent
        case .builtInModel:
            // `showsSetupPane` is false under `.builtInModel` only with a manager task.
            guard let managerTaskID else { return .setup }
            return .managerChat(taskID: managerTaskID)
        }
    }

    /// Whether an OFF→ON click (the Watchtower pill) must route to the setup pane
    /// instead of enabling in place.
    ///
    /// A real goal enables directly — one click, no detour. The seeded
    /// `AutovisorConstants.defaultGoal` placeholder must be replaced first, or the
    /// manager would start on the inert "explore & wait" directive; likewise a
    /// manager that was never created has nothing to turn on yet.
    /// Under `.externalAgent`, neither a manager task nor a folder goal is required.
    static func requiresSetupBeforeEnabling(
        taskExists: Bool,
        goalIsUnset: Bool,
        driver: AutovisorDriver = .builtInModel
    ) -> Bool {
        switch driver {
        case .builtInModel:
            return !taskExists || goalIsUnset
        case .externalAgent:
            return false
        }
    }
}
