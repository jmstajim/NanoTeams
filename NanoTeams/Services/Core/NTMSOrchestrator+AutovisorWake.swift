import Foundation

// Autovisor messaging + event-wake control plane: human messaging, the
// activation-trigger itemizer, mid-review injection vs fresh-pass wake,
// idle-park detection, the LLM override, and stuck detection.
extension NTMSOrchestrator {

    /// Queues a human message (optionally with staged attachments) to the Autovisor
    /// and wakes it if idle so it processes promptly. The human is the manager's
    /// Supervisor; this is the standard queued-supervisor flow — the consume path
    /// finalizes the attachments and injects their paths. Two wake shapes:
    /// • parked at `.needsSupervisorInput` (`wait_for_events`) — flush the queue into
    ///   the parked step via the `.needsSupervisorInput` backstop, continuing the
    ///   SAME conversation by stateful continuation (`startRun` is gated on that
    ///   state, and there's no engine transition to trigger the backstop otherwise);
    /// • any other non-running state — `startRun` (a fresh run drains the queue on
    ///   iteration 1).
    /// Returns `false` (without queueing) when there's no manager task, the queue
    /// isn't wired (`quickCaptureFormState` nil — queueing would silently drop the
    /// message), or the payload is entirely empty, so the caller can keep the
    /// draft intact.
    @discardableResult
    func sendMessageToAutovisor(
        _ text: String,
        attachments: [StagedAttachment] = [],
        clippedTexts: [String] = []
    ) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let id = autovisorTaskID,
              !isDormantAutovisorManagerTask(id),
              let formState = messageQueue.activeFormState,
              let message = QuickCaptureFormState.QueuedChatMessage(
                  text: trimmed, attachments: attachments, clippedTexts: clippedTexts, targetRoleID: autovisorRole?.id
              ) else { return false }
        formState.appendQueuedMessage(message, for: id)
        switch Self.autovisorMessageWake(for: taskEngineStates[id]) {
        case .nextIteration:
            break // Drained by `injectQueuedSupervisorMessage` on the next iteration.
        case .flushParked:
            messageQueue.tryFlushQueuedMessages(formState: formState)
        case .startRun:
            // The start belongs to the folder the message was sent in; a transition that begins
            // before the task runs ends it.
            let lifecycle = currentFolderLifecycle
            Task {
                guard isCurrentFolderLifecycle(lifecycle) else { return }
                await startRun(taskID: id)
            }
        }
        return true
    }

    /// How `sendMessageToAutovisor` wakes the manager for a queued message — pure
    /// mapping from the engine state, unit-testable without the controller singleton:
    /// • `.running` → nothing (next-iteration injection drains the queue);
    /// • `.needsSupervisorInput` (parked on `wait_for_events`, or an escalation park)
    ///   → flush the queue into the parked step so the SAME conversation continues
    ///   (`startRun` is gated on that state, and queueing alone causes no engine
    ///   transition to trigger the backstop);
    /// • anything else (idle/paused/done/failed/none) → `startRun` (fresh run drains
    ///   the queue on iteration 1).
    nonisolated static func autovisorMessageWake(for state: TeamEngineState?) -> AutovisorMessageWake {
        switch state {
        case .running: .nextIteration
        case .needsSupervisorInput: .flushParked
        default: .startRun
        }
    }

    /// See `autovisorMessageWake(for:)`.
    nonisolated enum AutovisorMessageWake {
        case nextIteration, flushParked, startRun
    }

    /// True when the manager's parked step is the deliberate `wait_for_events` idle
    /// park (no human attention needed) — vs. a genuine escalation question, which
    /// shares the same `.needsSupervisorInput` engine state. The durable marker is
    /// the parked step's `supervisorQuestion` matching `idleParkQuestion` by exact
    /// equality (the runtime `parkForEventsRequested` flag is consumed before the
    /// park lands — see the constant's doc for the trim-stability/copy-edit caveat).
    /// Latest run only — an idle park in an earlier run is history, not state.
    /// Checks the persistent `needsSupervisorInput` FLAG, not `status`: a
    /// restart-recovered park (`StatusRecoveryService` flips status to `.paused`,
    /// keeps the flag) still matches, so callers must gate on live engine state the
    /// way `autovisorIsIdleParked` does. `contains` semantics: the manager team is
    /// single-role (one step per run); with hypothetical mixed steps, idle-park
    /// suppression would win over a sibling's real question.
    nonisolated static func taskHasIdleParkStep(_ task: NTMSTask?) -> Bool {
        guard let run = task?.runs.last else { return false }
        return run.steps.contains {
            $0.needsSupervisorInput && $0.supervisorQuestion == AutovisorConstants.idleParkQuestion
        }
    }

    /// The other kind of park: `LoopRecoveryPolicy` gave up after
    /// `maxThinkingLoopBreaks` and parked the manager carrying the loop diagnostic.
    ///
    /// Sibling of `taskHasIdleParkStep`, and deliberately NOT the same predicate: an
    /// idle park means "I finished the pass and have nothing left to do", a loop park
    /// means "the pass died mid-thought". Matched by `contains` on
    /// `LoopRecoveryPolicy.stuckQuestionMarker` rather than by equality, because the
    /// question interpolates the role name and the diagnostic.
    nonisolated static func taskHasLoopParkStep(_ task: NTMSTask?) -> Bool {
        guard let run = task?.runs.last else { return false }
        return run.steps.contains {
            $0.needsSupervisorInput
                && ($0.supervisorQuestion?.contains(LoopRecoveryPolicy.stuckQuestionMarker) ?? false)
        }
    }

    /// True when the manager's latest-run step already carries an unprocessed HUMAN
    /// answer — text and/or attachments. Uses `effectiveSupervisorAnswer` (the same
    /// signal `resumeRun` consumes) so an attachment-only answer (empty text, files
    /// attached → `supervisorAnswer == nil` but `effectiveSupervisorAnswer != nil`)
    /// is still covered; keying on raw `supervisorAnswer` would leave that case
    /// unprotected (CLAUDE.md: always read `effectiveSupervisorAnswer`). The idle
    /// park clears the answer (`setNeedsSupervisorInput`), so a non-nil, non-auto
    /// answer is unambiguous "answered, awaiting resume" — an event/recurrence
    /// supersede in that window would `createNewRun` and orphan it on the old run
    /// (data loss). Pure/static for unit testing. Latest run only.
    nonisolated static func taskHasPendingHumanAnswer(_ task: NTMSTask?) -> Bool {
        task?.runs.last?.steps.contains {
            $0.effectiveSupervisorAnswer != nil && !$0.supervisorAnswerWasAuto
        } ?? false
    }

    /// Whether the manager has any pending HUMAN continuation — either a queued human
    /// message not yet flushed, OR an answer already written to the parked step. The
    /// supersede paths defer to the human-driven resume instead, which continues the
    /// SAME run. Why BOTH arms: a supersede while an answer is already written would
    /// `createNewRun` and orphan it on the old run (DATA LOSS); a still-queued message
    /// would itself survive a supersede (it re-drains on the fresh run — see
    /// `fireRecurrence`'s queue-preservation), but deferring keeps session continuity
    /// and avoids a needless reset. Checking both also closes the race fully:
    /// `flushQueuedChatMessage` pops synchronously and flows synchronously into
    /// `answerSupervisorQuestion` → `mutateTask`, whose in-memory answer write runs in
    /// `mutateTask`'s prologue BEFORE its first actor-yielding suspension (the detached
    /// disk write). So between "popped" and "written" there is no main-actor yield —
    /// the guard always observes the queued message (before pop) or the written answer
    /// (after), never the gap. (A future edit that inserts a yielding `await` before
    /// that write would reopen the window.) Automated queue entries (event notices, the
    /// Autovisor's own `message_task`) are excluded — they must NOT block a supersede.
    func autovisorHasPendingHumanContinuation(_ managerID: Int) -> Bool {
        if Self.taskHasPendingHumanAnswer(loadedTask(managerID)) { return true }
        return (messageQueue.activeFormState?.queuedMessages(for: managerID) ?? [])
            .contains { !$0.isFromAutomatedSupervisor }
    }

    /// True when the manager's latest-run step holds an open interactive `ask_supervisor_form`
    /// inquiry awaiting the Supervisor's selection (`SupervisorInquiryCard`). Superseding this
    /// park on an event wake or recurrence tick would discard the open card mid-fill.
    nonisolated static func taskHasPendingHumanInquiry(_ task: NTMSTask?) -> Bool {
        guard let task, task.closedAt == nil else { return false }
        return SupervisorQuestionInbox.pending(in: task).contains {
            $0.inquiry != nil && $0.headline != AutovisorConstants.idleParkQuestion
        }
    }

    func taskHasPendingHumanInquiry(_ managerID: Int) -> Bool {
        Self.taskHasPendingHumanInquiry(loadedTask(managerID))
    }

    /// UI affordance gate: skip attention treatments (sidebar icon pulse) while the
    /// manager is idle-parked. Falls back to `false` (= keep the attention treatment)
    /// when the task isn't loaded. No flicker race with the engine state — the
    /// guarantee is structural, not temporal: the engine's ONLY transition to
    /// `.needsSupervisorInput` (TeamEngine run loop) is derived from the persisted
    /// step status, which `setNeedsSupervisorInput` writes atomically with the
    /// question in one `mutateTask` closure — the state can never be observed
    /// before the question is on the step.
    var autovisorIsIdleParked: Bool {
        guard let id = autovisorTaskID,
              taskEngineStates[id] == .needsSupervisorInput else { return false }
        return Self.taskHasIdleParkStep(loadedTask(id))
    }

    /// Sets (or clears) the Manager role's per-role LLM override. Bumps the team's
    /// `updatedAt` (via `updateRole`) so `@Observable` UI refreshes; persistence is
    /// JSON-diff'd by `mutateWorkFolder` regardless.
    func setAutovisorLLMOverride(baseURL: String?, model: String?, provider: LLMProvider?) async {
        let b = baseURL?.trimmingCharacters(in: .whitespacesAndNewlines)
        let m = model?.trimmingCharacters(in: .whitespacesAndNewlines)
        let override = LLMOverride(
            baseURLString: (b?.isEmpty == false) ? b : nil,
            modelName: (m?.isEmpty == false) ? m : nil,
            provider: provider
        )
        await mutateWorkFolder { proj in
            guard let ti = proj.teams.firstIndex(where: { $0.templateID == AutovisorConstants.teamTemplateID }),
                  var role = proj.teams[ti].roles.first(where: { !$0.isSupervisor }) else { return }
            role.llmOverride = override.isEmpty ? nil : override
            proj.teams[ti].updateRole(role)
        }
    }

    /// Auto-selects `served.suggestedName` on the Autovisor manager role's override when its LIVE
    /// override targets `(provider, baseURL)` on a server-chosen provider (`modelChosenByServer`)
    /// and is not already answered by `served`. Reading `autovisorRole?.llmOverride` here (rather
    /// than a `View` struct snapshot captured before an `await`) guarantees a slow probe from an
    /// earlier URL or provider cannot overwrite a newer edit.
    func adoptServedModelForAutovisorManager(
        _ served: ServedModel,
        baseURL: String,
        provider: LLMProvider
    ) async {
        let normalized = baseURL.normalizedBaseURL
        guard provider.modelChosenByServer, !normalized.isEmpty else { return }
        configuration.adoptServedModel(served, baseURL: baseURL, provider: provider)
        guard let current = autovisorRole?.llmOverride, !current.overridesNothing else { return }
        let effectiveProvider = current.provider ?? configuration.llmProvider
        let effectiveURL = (StoreConfiguration.nonBlank(current.baseURLString) ?? configuration.llmBaseURLString)
            .normalizedBaseURL
        guard effectiveProvider == provider, effectiveURL == normalized else { return }
        let globalMatches = configuration.unreadableGlobalSlot == nil
            && configuration.llmProvider == provider
            && configuration.llmBaseURLString.normalizedBaseURL == normalized
        if let model = current.modelName {
            guard !served.answers(to: model) else { return }
            await setAutovisorLLMOverride(
                baseURL: current.baseURLString, model: served.suggestedName, provider: current.provider)
        } else if !globalMatches || !served.answers(to: configuration.llmModelName) {
            await setAutovisorLLMOverride(
                baseURL: current.baseURLString, model: served.suggestedName, provider: current.provider)
        }
    }

    /// Wakes the manager when a folder task needs it, per the activation triggers.
    /// Called both as an immediate event-wake (engine-state observer) and as a
    /// level-triggered backstop from the poll loop. No throttle — two delivery shapes:
    /// • manager `.running` (mid-review) — the event is injected into the LIVE
    ///   conversation as a queued supervisor message (drained next tool-loop
    ///   iteration), deduped per (task, trigger) via `autovisorNotifiedAttentionKeys`;
    /// • any other state — an immediate FRESH review pass for a not-yet-seen condition
    ///   (a parked `wait_for_events` engine is superseded, not continued). A condition
    ///   already in `autovisorLastPassAttentionKeys` is not re-delivered FOR AS LONG AS IT
    ///   KEEPS MATCHING (deliver-once). A condition that goes QUIET is retired from that
    ///   baseline — where, per trigger, is derived from
    ///   `AutovisorAttentionTrigger.keyRetirement` — so the NEXT occurrence on the same task
    ///   is a new condition and wakes.
    ///
    /// `includeStuck` enables the `onTaskStuck` evaluation — passed `true` ONLY by
    /// the per-minute poll backstop. The hot engine-state observer leaves it `false`
    /// so the per-running-task loop/LCS detector never runs on that high-frequency
    /// path; a hung role runs forever anyway, so ≤~60 s latency is immaterial.
    ///
    /// `lifecycle` is the caller's: the poll loop's, or the one `scheduleAutovisorWake` captured
    /// when the transition that asks for the wake happened. A wake whose lifecycle is over does
    /// nothing — no notice queued, no bookkeeping written, no pass started — since the folder it
    /// would read is the one being left (or, once the next commits, not the one it was asked
    /// about). The one suspension below is the pass's start, whose claim asks again.
    func wakeAutovisorForEvents(
        now: Date = MonotonicClock.shared.now(), includeStuck: Bool = false,
        within lifecycle: WorkFolderLifecycle
    ) async {
        guard isCurrentFolderLifecycle(lifecycle),
              hasRealWorkFolder else { return }

        if includeStuck {
            let feedWatchable = autovisorWatchableTasks(excluding: autovisorTaskID)
            let feedStuck = computeStuckTaskIDs(watchable: feedWatchable, now: now)
            autovisorEventFeed.recordStuckTasks(feedStuck, now: now)
        }

        guard let settings = snapshot?.workFolder.settings,
              settings.autovisorEnabled,
              settings.autovisorDriver == .builtInModel,
              let managerID = autovisorTaskID else { return }

        let act = settings.autovisorActivation
        let watchable = autovisorWatchableTasks(excluding: managerID)
        let stuckEvaluated = includeStuck && act.onTaskStuck
        let stuck = stuckEvaluated ? computeStuckTaskIDs(watchable: watchable, now: now) : []
        let timedOut = act.onTaskFailed ? computeTimedOutTaskIDs(watchable: watchable) : []
        let items = Self.autovisorAttentionItems(
            watchable: watchable, engineStates: taskEngineStates, activation: act,
            seen: autovisorSeenTaskIDs, stuck: stuck, timedOut: timedOut
        )
        // Prune the mid-review dedup set to still-matching conditions so one that
        // went quiet re-notifies if it later re-fires. `.stuck` is the one trigger
        // that can go unevaluated between wakes (the hot observer path never
        // computes it), so only its keys are exempt while unevaluated — there,
        // "absent from items" means "not looked at", not "cleared"; evicting them
        // would make every poll tick re-inject the same still-hung condition.
        // Known bounded corner: a `.stuck` condition that clears AND re-fires
        // entirely while `onTaskStuck` is disabled keeps its stale key, so the
        // re-fire stays suppressed for the rest of the CURRENT pass — the next
        // pass start reseeds (erasing the key) and the condition delivers then.
        let stillMatchingKeys = Set(items.map(\.key))
        autovisorNotifiedAttentionKeys = autovisorNotifiedAttentionKeys.filter {
            stillMatchingKeys.contains($0) || ($0.trigger == .stuck && !stuckEvaluated)
        }
        // Retire spent `.levelSample` keys from the deliver-once baseline too, so
        // "delivered once" means once per QUESTION rather than once per task for the life
        // of the process. `answerSupervisorQuestion` retires a key the moment it resolves
        // one (`noteSupervisorQuestionResolved`); this covers the clearing paths that carry
        // no answer — `manage_role restart`, `control_task stop`, a superseded run.
        //
        // ABOVE the `items.isEmpty` return on purpose: the wake that observes a question go
        // quiet is usually the one carrying NO items at all (the manager answered the task
        // and it resumed to `.running`), and that is the only moment this can be learned.
        //
        // The population is DERIVED from `AutovisorAttentionTrigger.keyRetirement`, never
        // listed here (CLAUDE.md #143) — read that property for the per-member arguments.
        // This prune serves exactly the triggers whose level ORs in a representation no
        // index write observes, so only a sample can learn their clear. `.completed` is NOT
        // one of them: its level is `summary.status` alone, every write of which passes
        // through `upsertTaskSummary`, so it is retired on that EDGE by
        // `noteDerivedStatusTransition` and must not be sampled here — a sampling GC expires
        // on absence of evidence, and the clear-plus-re-fire between two samples is exactly
        // the reported bug. Until 2026-08-30 this filter named `.needsSupervisor` directly
        // and justified the exemption for every other trigger from `.failed`'s case alone;
        // that argued-once-inherited-by-all shape is what hid the defect (#119).
        //
        // Cannot weaken the concurrent-wake serialization below, and the argument is per
        // key: `hasFreshCondition` only ever tests keys that ARE in `items`, and any such
        // key is in `stillMatchingKeys`, so it survives. A key this drops is one the
        // freshness gate would not have looked at.
        autovisorLastPassAttentionKeys = autovisorLastPassAttentionKeys.filter {
            $0.trigger.keyRetirement != .levelSample || stillMatchingKeys.contains($0)
        }
        guard !items.isEmpty else { return }

        // Already reviewing → deliver the event into the LIVE conversation (queued
        // supervisor message, drained on the next tool-loop iteration) instead of
        // waiting for the pass to end. Deduped per (task, trigger) — each distinct
        // condition notifies once while it persists; a condition the manager fails to
        // address mid-pass still gets the normal fresh-pass wake once the pass ends.
        // This branch is fully synchronous (no `await`), so a concurrent observer/poll
        // call can't double-inject.
        if taskEngineStates[managerID] == .running {
            let fresh = items.filter { !autovisorNotifiedAttentionKeys.contains($0.key) }
            // The form-state guard must precede ALL bookkeeping: when it isn't
            // wired (headless), marking notified/seen without delivery would
            // permanently silence `created` (seen IS its level-clear) and mute the
            // others for the whole pass. Skipping everything keeps the levels live
            // so the fresh-pass wake delivers after the pass ends — degraded,
            // never lost. A pass that parks/finishes before the next iteration is
            // also safe: the queue backstops flush into the parked conversation or
            // a fresh run's iteration 1.
            guard !fresh.isEmpty,
                  let formState = messageQueue.activeFormState,
                  let message = QuickCaptureFormState.QueuedChatMessage(
                      text: Self.composeAutovisorEventNotice(fresh),
                      attachments: [], clippedTexts: [],
                      targetRoleID: autovisorRole?.id,
                      // Both axes, and they are not the same fact: `isFromAutomatedSupervisor`
                      // says WHO (it feeds the auto-answer badge and the pending-human guard),
                      // `kind` says WHAT — the drain reads it to persist `.autovisorEvent` and
                      // to ship the turn unmarked. `message_task` is automated speech and takes
                      // only the first.
                      isFromAutomatedSupervisor: true,
                      kind: .autovisorEventNotice
                  ) else { return }
            formState.appendQueuedMessage(message, for: managerID)
            autovisorNotifiedAttentionKeys.formUnion(fresh.map(\.key))
            // `created` has no state transition that clears its level — mark the
            // notified tasks seen so the condition goes quiet once delivered.
            autovisorSeenTaskIDs.formUnion(fresh.filter { $0.trigger == .created }.map(\.taskID))
            return
        }

        // A human message/answer is pending to the parked step (queued or already
        // written; resume is imminent). Superseding now would `createNewRun` and
        // orphan it on the old run (data loss). Defer to the resume — it continues
        // the SAME run; the event stays live (level-triggered) and injects once the
        // manager hits `.running` (the observer re-fires on that transition). No
        // freshness-snapshot / seen update here so the event remains deliverable.
        if taskEngineStates[managerID] == .needsSupervisorInput,
           autovisorHasPendingHumanContinuation(managerID) || taskHasPendingHumanInquiry(managerID) {
            return
        }

        // NO THROTTLE: a "fresh" condition — one NOT present at the manager's last pass
        // start (`autovisorLastPassAttentionKeys`) — wakes the manager immediately. A
        // condition it has ALREADY seen AND THAT IS STILL STANDING is not re-delivered
        // (deliver-once — the prune above retires a question that went quiet); the periodic
        // recurrence sweep re-reviews any it didn't resolve, so a standing unresolved
        // condition can't tight-loop. The baseline is recomputed at pass start INCLUDING
        // stuck (`seedAutovisorNotifiedKeysForPassStart`) — one of the baseline's FOUR
        // maintainers, beside this method's prune+record and the single-key retirements in
        // `noteSupervisorQuestionResolved` and `noteDerivedStatusTransition` — so a stuck task is delivered
        // ONCE (not every poll tick) and a no-longer-stuck one is dropped (a fresh stuck
        // episode re-wakes). Fixes the wedge where a task the manager CREATED mid-pass
        // produced its artifact / called ask_supervisor AFTER it parked: never in the
        // snapshot → wakes promptly. (A burst is naturally bounded: the first event flips
        // the manager to `.running`, so the rest take the mid-review injection branch
        // above instead of new passes.)
        let hasFreshCondition = items.contains { !autovisorLastPassAttentionKeys.contains($0.key) }
        guard hasFreshCondition else { return }
        // Record what THIS pass reviews as the new deliver-once baseline — SYNCHRONOUSLY,
        // before the `await startAutovisorPass` below — so a concurrent observer/poll wake
        // for the same conditions sees them as not-fresh and bails. This synchronous record
        // is now the SOLE serialization between the two callers (the debounce that used to
        // provide it was removed); without it both would `createNewRun`. The pass-start
        // seed re-sets it once the run is live.
        autovisorLastPassAttentionKeys = Set(items.map(\.key))
        // Mark every current top-level task as seen so `onTaskCreated` doesn't
        // re-trigger for the same ones next tick (the other triggers are
        // level-based and re-evaluate correctly).
        autovisorSeenTaskIDs = Set(watchable.map(\.id))
        // Event wakes get a FRESH review pass — a parked (`wait_for_events`)
        // engine is superseded, not continued (only human messages continue
        // the parked conversation).
        await startAutovisorPass(taskID: managerID)
    }

    /// Seeds the mid-review dedup set with every condition matching RIGHT NOW —
    /// called from `startRun`'s manager hook at every pass start (event-wake,
    /// recurrence, Run-now, open-time, queue-driven chat wake). A pass observes
    /// everything matching at its start via `list_tasks`, so only conditions that
    /// NEWLY arise mid-pass should inject a live notice. Without this, the
    /// manager's own `.running` transition re-fires the engine-state observer and
    /// the injection branch would duplicate the very condition the pass was
    /// started for. `stuck: []` — a stuck condition present at pass start injects
    /// once on the next poll tick, which is desirable since `list_tasks` doesn't
    /// surface "stuck". The `flushParked` resume path (a human continuing a parked
    /// conversation via `answerSupervisorQuestion` → `resumeRun`) deliberately does
    /// NOT re-seed — the continued conversation never observed mid-park arrivals,
    /// so injecting them there is correct.
    func seedAutovisorNotifiedKeysForPassStart() {
        guard let settings = snapshot?.workFolder.settings,
              settings.autovisorEnabled,
              settings.autovisorDriver == .builtInModel,
              let managerID = autovisorTaskID else { return }
        let watchable = autovisorWatchableTasks(excluding: managerID)
        let act = settings.autovisorActivation
        let timedOut = act.onTaskFailed ? computeTimedOutTaskIDs(watchable: watchable) : []
        // Injection dedup set: `stuck: []` (its existing contract — list_tasks doesn't
        // surface stuck, so a stuck condition injects once mid-pass).
        autovisorNotifiedAttentionKeys = Set(Self.autovisorAttentionItems(
            watchable: watchable, engineStates: taskEngineStates,
            activation: act, seen: autovisorSeenTaskIDs, stuck: [], timedOut: timedOut
        ).map(\.key))
        // Deliver-once freshness baseline for the NEXT event wake — ASSIGNED here (the other
        // two maintainers are `wakeAutovisorForEvents`' prune+record and
        // `noteSupervisorQuestionResolved`). Covers passes that
        // DON'T go through `wakeAutovisorForEvents` (recurrence, open-time, Run-now); the
        // event-wake path also sets it synchronously for the race guard. RECOMPUTES stuck
        // (once per pass — cheap next to the LLM call) so a stuck task the manager just
        // reviewed isn't re-delivered every poll, while a no-longer-stuck one is dropped
        // (a fresh stuck episode re-wakes).
        let stuck = act.onTaskStuck ? computeStuckTaskIDs(watchable: watchable, now: MonotonicClock.shared.now()) : []
        autovisorLastPassAttentionKeys = Set(Self.autovisorAttentionItems(
            watchable: watchable, engineStates: taskEngineStates,
            activation: act, seen: autovisorSeenTaskIDs, stuck: stuck, timedOut: timedOut
        ).map(\.key))
    }

    /// Retires the deliver-once bookkeeping for a Supervisor question that has just been
    /// ANSWERED, so the next question on the same task counts as a new condition.
    ///
    /// `AutovisorAttentionKey` is `(taskID, trigger)` — it names the CONDITION, not the
    /// occurrence — so without this the key from a task's first question outlived the
    /// question itself and `hasFreshCondition` read false for every later one (CLAUDE.md
    /// #74). In a chat-mode task every turn is an `ask_supervisor`, so that swallowed every
    /// follow-up until the 10-minute recurrence; the per-minute poll could not help, since
    /// it evaluates the same gate.
    ///
    /// Called from `answerSupervisorQuestion` — the single seam every answer flows through
    /// (the manager's own `answer_task_question`, a human's Quick Capture flush, the
    /// delegated side exchange). Positive evidence at the moment of resolution (CLAUDE.md
    /// #92), so it needs no wake to sample the gap; `wakeAutovisorForEvents`' own prune is
    /// the level-triggered net for clears that carry no answer.
    ///
    /// The loop-park ledger is retired with it: its entry bounds re-delivery for ONE
    /// episode, and keeping a spent one would deny the next, genuinely distinct question
    /// its one free rollback.
    func noteSupervisorQuestionResolved(taskID: Int) {
        let key = AutovisorAttentionKey(taskID: taskID, trigger: .needsSupervisor)
        autovisorLastPassAttentionKeys.remove(key)
        autovisorLoopParkRedelivered.remove(key)
    }

    /// Retires the deliver-once bookkeeping for every condition whose level is readable from
    /// the task's INDEX ROW and has just cleared — the sibling of
    /// `noteSupervisorQuestionResolved` for the triggers a row edge can speak for.
    ///
    /// The bug it fixes: task X reaches Review, so `(X, .completed)` enters the baseline. The
    /// manager calls `manage_role request_changes` → `requestRevision` writes
    /// `roleStatuses[r] = .revisionRequested`, which is neither `isComplete` nor
    /// `.needsAcceptance`, so `derivedStatusFromActiveRun`'s `.done` arm returns `.running`
    /// and the Review level goes quiet. The role then revises, submits a NEW artifact and
    /// settles back to `.needsAcceptance`, X derives Review again — and `hasFreshCondition`
    /// read FALSE, because the key from the FIRST Review had never been retired. A key names
    /// the CONDITION, not the occurrence (CLAUDE.md #74), so it has to be retired when the
    /// occurrence ends or it answers for the next one.
    ///
    /// An EDGE, deliberately, not a sample. `wakeAutovisorForEvents`' prune could only learn
    /// this if some wake happened to land while the condition was quiet; with no window
    /// mounted the sole sampler is the 60 s poll, and a sub-60 s revision round trip is
    /// ordinary for a local model — so the reported case would survive a merely-widened
    /// prune. Recording it here, inside the same synchronous @MainActor mutation that clears
    /// the level, cannot be mis-sampled (#92: expire only on positive evidence).
    ///
    /// Called from `upsertTaskSummary` because that is the ONE way an in-memory index row is
    /// written (see its own doc, CLAUDE.md #51) — both `mutateTask` branches reach it, with
    /// or without a window — and because it is the one instant at which the previous derived
    /// status still exists. Deliberately NOT the engine mirror: after a relaunch
    /// `mapDerivedStatusToEngineState` seeds `.paused` for a task whose row still says
    /// Review, so mirror and row answer different questions (#91) — the same story
    /// `summaryAwaitsSupervisor` tells about the wait fact.
    ///
    /// Both sets are retired, because both were sampling the same level: the mid-review
    /// injection set (`autovisorNotifiedAttentionKeys`, pruned at the top of the wake) had
    /// the identical blind spot, so a Review→running→Review round trip completing between
    /// two polls silently dropped the live event notice too. One class, not one site (#51).
    /// The loop-park ledger goes with them for the reason its own doc gives: a spent entry
    /// must not deny the next, genuinely distinct episode its one free re-delivery.
    ///
    /// Cost on the hottest write path in the app: a walk of the trigger cases evaluating two
    /// trivial row predicates for the two `.statusSeam` members. What must stay cheap is
    /// `levelHolds` itself — and behind it `AcceptanceService.hasAcceptanceGate`, which is
    /// why that has an allocation-free short-circuiting form separate from the id-listing
    /// one its display siblings use.
    ///
    /// Reads no settings on purpose: `upsertTaskSummary` runs BEFORE `snapshot` is assigned,
    /// so anything read from it here would be one mutation stale. Nor is a gate needed —
    /// keys only ever enter these sets while the feature is on, so for an off folder the
    /// sets are empty and every `remove` is a no-op.
    func noteRowLevelsCleared(from previous: TaskSummary?, to current: TaskSummary) {
        guard let previous else { return }
        for trigger in AutovisorAttentionTrigger.allCases
            where trigger.keyRetirement == .statusSeam
            && trigger.levelHolds(for: previous) && !trigger.levelHolds(for: current) {
            let key = AutovisorAttentionKey(taskID: current.id, trigger: trigger)
            autovisorLastPassAttentionKeys.remove(key)
            autovisorNotifiedAttentionKeys.remove(key)
            autovisorLoopParkRedelivered.remove(key)
        }
    }

    /// Fire-and-forget event wake, for the synchronous seams that observe a condition
    /// arrive: `wakeAutovisorForEvents` is `async`, and its callers here are inside
    /// `@MainActor` mutations that must not suspend (invariant #6).
    ///
    /// Safe to over-fire by construction — the wake self-guards (feature off, no manager →
    /// no-op), a transition matching no trigger finds `items` empty, and a condition already
    /// in the deliver-once baseline bails at `hasFreshCondition`. The synchronous record
    /// before `startAutovisorPass`'s `await` is what keeps two concurrent wakes from
    /// double-starting a pass, and it covers this caller like any other.
    ///
    /// The wake runs later, so it is handed the lifecycle current NOW: the engine transitions of
    /// a folder boundary (`stopAllEngines` at `beginFolderTransition`, after the old lifecycle
    /// ended) schedule wakes under an ended lifecycle that do nothing, and `apply(_:)` stops any
    /// stray engine registered during the read stretch before the new folder's state is seeded.
    func scheduleAutovisorWake() {
        let lifecycle = currentFolderLifecycle
        Task { await wakeAutovisorForEvents(within: lifecycle) }
    }

    /// Roll back the attention baseline a pass never earned, once.
    ///
    /// `autovisorLastPassAttentionKeys` means "the manager has reviewed these", and it
    /// is written at pass START. A pass that ends in a `LoopRecoveryPolicy` park died
    /// mid-thought without reviewing anything, so leaving its baseline in place tells
    /// every later wake that a still-unhandled condition is old news — the failed
    /// worker keeps its `.failed` level forever, the poll's `hasFreshCondition` guard
    /// stays false, and recovery falls through to the 10-minute recurrence (or to the
    /// auto-off deadline, after which nothing wakes the folder at all).
    ///
    /// Subtracting only keys NOT already in `autovisorLoopParkRedelivered` is the bound:
    /// one extra pass per key per EPISODE — `noteSupervisorQuestionResolved` retires a
    /// question's entry when it is answered, so a spent rollback cannot deny the next,
    /// genuinely distinct question its own. A manager that loops again immediately finds
    /// its keys already spent, rolls back nothing, and stays parked — so this cannot
    /// become the tight wake loop the deliver-once design prevents.
    ///
    /// Called from `engineForTask`'s state observer (a headless-safe seam) rather than
    /// from a SwiftUI observer, so it also fires with no window mounted.
    func noteAutovisorLoopPark(_ taskID: Int) {
        guard taskID == autovisorTaskID,
              Self.taskHasLoopParkStep(loadedTask(taskID)) else { return }
        let rollback = autovisorLastPassAttentionKeys.subtracting(autovisorLoopParkRedelivered)
        guard !rollback.isEmpty else { return }
        autovisorLastPassAttentionKeys.subtract(rollback)
        autovisorLoopParkRedelivered.formUnion(rollback)
    }

    /// A healthy terminal means the manager actually completed a pass, so the one free
    /// re-delivery is re-armed for any future loop-park episode.
    func clearAutovisorLoopParkLedger(_ taskID: Int) {
        guard taskID == autovisorTaskID else { return }
        autovisorLoopParkRedelivered.removeAll()
    }

    /// Top-level, non-manager tasks the Autovisor watches. Single source of truth —
    /// the pass-start seed MUST see the same set as the wake (the seed absorbs the
    /// condition that triggered the pass only if both compute identical watchables),
    /// and the open-time seen-seed keys `onTaskCreated` off the same population.
    func autovisorWatchableTasks(excluding managerID: Int?) -> [TaskSummary] {
        (snapshot?.tasksIndex.tasks ?? []).filter { $0.parentTaskID == nil && $0.id != managerID }
    }

    /// Whether any watchable top-level task currently matches an enabled activation trigger.
    /// Pure read over the supplied snapshots — no engine, no side effects — so it is unit-testable
    /// with hand-built `TaskSummary` values.
    ///
    /// EVERY case of `AutovisorAttentionTrigger` is LEVEL-triggered: a task that stays in a matching state keeps the
    /// manager wake-eligible every tick. The caller's deliver-once freshness baseline
    /// (`autovisorLastPassAttentionKeys`) bounds how often that actually spawns a run (a condition
    /// already reviewed isn't re-delivered), and the per-minute poll backstop is the level-triggered
    /// safety net. The manager resolves each by acting — answering, closing, or restarting —
    /// after which the trigger goes quiet.
    ///
    /// `onTaskCompleted` keys on the DERIVED `.needsSupervisorAcceptance` ("Review") status, NOT
    /// `.done`: a finished task derives to Review until the manager closes it, and `.done` only
    /// appears AFTER close. Matching `.done` (the old behavior) both missed the actual review AND
    /// looped forever on every already-closed task (closed tasks persist in `tasksIndex`).
    /// `onTaskNeedsSupervisor` reads the DURABLE wait-fact (or the live engine state — see
    /// `summaryAwaitsSupervisor`), so a question that survived a relaunch still matches even
    /// though recovery demoted its status; the status-based triggers read the derived summary
    /// so a closed task stops matching.
    ///
    /// `stuck` carries the ids the poll backstop found looping/hung (empty on the
    /// observer path); `onTaskStuck` matches against it. `timedOut` carries the ids
    /// whose latest pause is a run-timeout watchdog pause; `onTaskFailed` matches
    /// against it. Both default to `[]` so existing call sites and tests are unaffected.
    nonisolated static func autovisorNeedsAttention(
        watchable: [TaskSummary],
        engineStates: [Int: TeamEngineState],
        activation act: AutovisorActivation,
        seen: Set<Int>,
        stuck: Set<Int> = [],
        timedOut: Set<Int> = []
    ) -> Bool {
        !autovisorAttentionItems(
            watchable: watchable, engineStates: engineStates, activation: act,
            seen: seen, stuck: stuck, timedOut: timedOut
        ).isEmpty
    }

    /// The activation trigger a watchable task matched. One item is emitted PER
    /// matching trigger (a task can match several), so mid-review dedup keys are
    /// per-condition, not per-task. No raw value on purpose — the cases are never
    /// persisted or wire-facing, and a `String` raw value would falsely signal a
    /// stability contract (the `FeatureTipID` / `LoopSignal.scope` convention).
    nonisolated enum AutovisorAttentionTrigger: CaseIterable {
        case needsSupervisor, failed, completed, acceptanceGate, created, stuck, timedOut

        /// WHERE a spent key for this trigger is retired from the deliver-once baseline.
        ///
        /// Exhaustive, with no `default:`, so the author of a sixth trigger has to ANSWER
        /// this rather than inherit an answer. That inheritance is the bug this property
        /// was extracted for (CLAUDE.md #119): the prune's exemption was argued entirely
        /// from `.failed`'s case and `.completed` was swept into the same bucket, so a
        /// Review consumed by `request_changes` kept its key and the revised artifact's
        /// return to Review read as already-delivered.
        ///
        /// The answer is DERIVED, not a preference (#143). A key can be retired at the
        /// `upsertTaskSummary` seam iff the trigger's LEVEL is a pure function of the index
        /// row — every write of that row passes through the seam, so the edge cannot be
        /// missed. It needs the wake's level SAMPLE iff some representation of its level
        /// moves with no index write, because then no seam can observe the clear (#91:
        /// read the representation whose lifetime matches the question).
        var keyRetirement: AutovisorKeyRetirement {
            switch self {
            // `summaryAwaitsSupervisor` ORs in `engineStates[id] == .needsSupervisorInput`,
            // which no index write observes — so the clear is only learnable by sampling.
            // `noteSupervisorQuestionResolved` covers the resolutions that carry an answer;
            // the prune is the net for the rest.
            case .needsSupervisor: .levelSample
            // Level is `summary.status == .needsSupervisorAcceptance` and nothing else.
            case .completed: .statusSeam
            // Level is the durable `hasRolesAwaitingAcceptance` on the same row. Its remedy
            // (`manage_role accept` / `request_changes`) consumes the gate, and the level
            // cannot re-arm without a role running an LLM step to completion — so no tight
            // loop is reachable, and without retirement two consecutive gates on one task
            // share a key and the second is never delivered (#74).
            case .acceptanceGate: .statusSeam
            // The remedy is a RESTART — an attempt, not a consumption. A deterministically
            // failing role re-fails in milliseconds, so retiring this key would wake a fresh
            // pass per failure latency until auto-off, each one a `createNewRun` that resets
            // `autovisorCreationsThisReview`.
            case .failed: .never
            // `autovisorSeenTaskIDs` IS this level's clear; there is no separate episode.
            case .created: .levelClearIsDelivery
            // Time-based and unevaluated on the observer path, so "absent from `items`"
            // means "not looked at", not "cleared" (#92). Owned by the pass-start recompute.
            case .stuck: .passStartRecompute
            // Pause reason (`pauseCause == .runTimedOut` / legacy `timedOutAt`) lives on the
            // hydrated `Run`, not on `TaskSummary`, so no index-row edge distinguishes a
            // timeout pause from a person's pause (#91). Sampled on every wake so resuming,
            // closing, stopping, or replacing the pause retires the key and a later timeout
            // at a raised limit wakes again (#74).
            case .timedOut: .levelSample
            }
        }

        /// Does this trigger's level hold for `summary`, judged from the index row alone?
        ///
        /// The ONE definition of each row-derived level, read from both directions (#91):
        /// the itemizer asks "does it hold NOW", the seam retirement asks "did it hold
        /// BEFORE and not now". Two spellings would let a widened level leave the
        /// retirement watching for something that no longer exists.
        ///
        /// Meaningful only for triggers whose level is a pure function of the row — the
        /// others return `false` and are excluded by their `keyRetirement` anyway.
        func levelHolds(for summary: TaskSummary) -> Bool {
            switch self {
            case .completed:
                summary.status == .needsSupervisorAcceptance
            case .acceptanceGate:
                // Three qualifiers, each with its own argument.
                //
                // • `status != .needsSupervisorAcceptance` makes this and `.completed`
                //   DISJOINT by construction: at Review a gated role exists too, so without
                //   it one condition emits two keys and two bullets. The property is "parked
                //   on an acceptance decision that no other trigger already names" (#143).
                // • `!isChatMode` is checked per member, not inherited: a chat-mode run loop
                //   never parks on the gate at all (it skips the acceptance arm), so the
                //   "loop exited silently" failure this trigger exists for cannot occur
                //   there — it falls to the deadlock arm and `.failed`, which `onTaskFailed`
                //   already covers.
                // • the DURABLE row fact, never the engine mirror — see
                //   `hasRoleAtAcceptanceGate`.
                summary.status != .needsSupervisorAcceptance
                    && !summary.isChatMode
                    && summary.hasRoleAtAcceptanceGate
            // A row-derived level too, but `keyRetirement` is `.never` — see there.
            case .failed:
                summary.status == .failed
            case .needsSupervisor, .created, .stuck, .timedOut:
                false
            }
        }
    }

    /// Where a spent `AutovisorAttentionKey` is retired. See
    /// `AutovisorAttentionTrigger.keyRetirement` for how a case is chosen — it is derived
    /// from where the trigger's level lives, not picked.
    nonisolated enum AutovisorKeyRetirement {
        /// On the `upsertTaskSummary` edge, by `noteDerivedStatusTransition`.
        case statusSeam
        /// By `wakeAutovisorForEvents`' prune, which samples the level on every wake.
        case levelSample
        /// Never — a flicker here means the remedy did not take.
        case never
        /// No key is involved: delivering the notice IS what clears the level.
        case levelClearIsDelivery
        /// By `seedAutovisorNotifiedKeysForPassStart`'s recompute, once per pass.
        case passStartRecompute
    }

    /// Dedup identity of one attention condition — the task and the trigger,
    /// deliberately WITHOUT the title (a rename must not re-notify).
    nonisolated struct AutovisorAttentionKey: Hashable {
        let taskID: Int
        let trigger: AutovisorAttentionTrigger
    }

    /// One matched attention condition, carrying the title for notice text.
    /// Deliberately NOT Hashable — the only hashable currency is `key`, so
    /// title-inclusive dedup (a `Set<AutovisorAttentionItem>`) won't compile.
    nonisolated struct AutovisorAttentionItem {
        let taskID: Int
        let title: String
        let trigger: AutovisorAttentionTrigger
        var key: AutovisorAttentionKey { .init(taskID: taskID, trigger: trigger) }
    }

    /// The `onTaskNeedsSupervisor` level: this task is owed a Supervisor answer that can
    /// actually be delivered right now.
    ///
    /// Reads the DURABLE fact (`TaskSummary.isWaitingForSupervisor`), not the engine mirror
    /// alone. `taskEngineStates` is derived from step STATUS, and `StatusRecoveryService`
    /// rewrites every waiting step to `.paused` at launch while leaving the flag AND the
    /// question intact — so `mapDerivedStatusToEngineState` seeds `.paused` for a task that
    /// is still waiting, and a task that was never loaded has no mirror entry at all.
    /// Keying on the mirror is how a question that survived a relaunch reached the manager
    /// only via the 10-minute recurrence. This is the seventh consumer of the durable fact
    /// (CLAUDE.md #91); the other six moved on 2026-08-20 and this one did not.
    ///
    /// The mirror is OR'd in, never replaced: it is the only answer a LEGACY index row can
    /// give (`hasPendingSupervisorInput == nil`, written before the field existed, reads
    /// `false` through `isWaitingForSupervisor` by design), so dropping it would silently
    /// narrow the trigger for exactly those rows. It needs no liveness qualifier of its own
    /// — the engine reaches `.needsSupervisorInput` only while a step SITS at that status.
    ///
    /// `status == .running` vetoes the DURABLE arm, and only that arm.
    /// `hasActiveSupervisorInput` is `needsSupervisorInput || activeAskCall != nil`, so the
    /// durable fact flips true when the `ask_supervisor` CALL lands in `step.toolCalls` —
    /// sub-second before `setNeedsSupervisorInput` writes the park. (A chat-mode step
    /// auto-finished carrying an unanswered trailing ask was a second such shape, deriving
    /// `.running` through the chat-mode override; since 2026-11-30 a step that is over owes
    /// nothing — `StepStatus.isTerminal` — and the cap's last ask is concluded as not run.)
    /// `answer_task_question` matches the STORED flag, so waking for that window buys a pass
    /// that cannot answer anything. The veto
    /// costs no real wake: every ANSWERABLE shape derives something else — a parked step
    /// derives `.needsSupervisorInput` and a restart-recovered one `.paused`, both
    /// outranking `hasRunning` in `Run.derivedTaskStatus()`. Status is read only to VETO,
    /// never to establish the wait, so this is not the substitution
    /// `isWaitingForSupervisor`'s own doc forbids.
    ///
    /// Accepted consequence: `StepExecutionService.pauseStep` leaves the flag set, so a
    /// DELIBERATELY paused task with a pending question is an item here too, and answering
    /// it resumes the task. It is indistinguishable from a restart-recovered park at every
    /// level (both derive `.paused`; `acceptsSupervisorAnswer` includes `.paused` by
    /// design), so the manager is told instead of guessed for: `list_tasks` reports
    /// `status: "paused"` and `waiting_for_supervisor: true` side by side.
    nonisolated static func summaryAwaitsSupervisor(
        _ summary: TaskSummary, engineState: TeamEngineState?
    ) -> Bool {
        if summary.isWaitingForSupervisor, summary.status != .running { return true }
        return engineState == .needsSupervisorInput
    }

    /// Itemized form of `autovisorNeedsAttention` — the same per-trigger rules, but
    /// returns WHAT matched so the mid-review injection path can compose a notice
    /// and dedup per condition. Order: watchable order, triggers in the fixed
    /// sequence below (deterministic for tests and notice text).
    nonisolated static func autovisorAttentionItems(
        watchable: [TaskSummary],
        engineStates: [Int: TeamEngineState],
        activation act: AutovisorActivation,
        seen: Set<Int>,
        stuck: Set<Int> = [],
        timedOut: Set<Int> = []
    ) -> [AutovisorAttentionItem] {
        watchable.flatMap { summary -> [AutovisorAttentionItem] in
            // The row-derived triggers ask the trigger itself whether its level holds, so the
            // level and the retirement that watches for its clear cannot drift apart (#91).
            var triggers: [AutovisorAttentionTrigger] = []
            if act.onTaskNeedsSupervisor,
               Self.summaryAwaitsSupervisor(summary, engineState: engineStates[summary.id]) {
                triggers.append(.needsSupervisor)
            }
            if act.onTaskFailed, AutovisorAttentionTrigger.failed.levelHolds(for: summary) {
                triggers.append(.failed)
            }
            if act.onTaskCompleted, AutovisorAttentionTrigger.completed.levelHolds(for: summary) {
                triggers.append(.completed)
            }
            // Same flag as `.completed`, and the rationale is restated per member on the flag
            // itself (#119): both mean "a task is parked on your review decision". The remedy
            // differs — `control_task close` vs `manage_role accept` — but the wake question
            // is identical, and the acceptance mode that produces mid-pipeline gates is a
            // per-team setting most users never open, so a sixth toggle would ask something
            // they have no basis to answer.
            if act.onTaskCompleted, AutovisorAttentionTrigger.acceptanceGate.levelHolds(for: summary) {
                triggers.append(.acceptanceGate)
            }
            if act.onTaskCreated, !seen.contains(summary.id) { triggers.append(.created) }
            if act.onTaskStuck, stuck.contains(summary.id) { triggers.append(.stuck) }
            // Same flag as `.failed`, and the rationale is restated per member on the flag
            // itself (CLAUDE.md #119): a hard watchdog pause stops execution even when the
            // user disabled heuristic stuck detection (`onTaskStuck`), so it gates on
            // `onTaskFailed` rather than `onTaskStuck`.
            if act.onTaskFailed, timedOut.contains(summary.id) { triggers.append(.timedOut) }
            return triggers.map { AutovisorAttentionItem(taskID: summary.id, title: summary.title, trigger: $0) }
        }
    }

    /// Renders the mid-review event notice delivered into the manager's live
    /// conversation — one bullet per condition with the actionable tool hint. Worded by
    /// `AutovisorReply.eventNotice`, the builder `RuntimePromptRegistry` versions with every
    /// other text the manager is told about its folder.
    ///
    /// The opening line comes from `MessageSourceContext.autovisorEventNoticeHeader` rather
    /// than a literal in the builder, because two other places depend on its exact text: the notice
    /// ships UNMARKED (no `Supervisor:` badge, like every other system notice), so that line
    /// is what identifies it on a wire both providers flatten — and the feed's collapsed row
    /// skips it when building its one-line preview, so the glance shows a bullet instead of
    /// the banner its `system: event` label already states.
    ///
    /// Because the notice is unmarked, `PlanningPhasePolicy.discardedSupervisorMessages` —
    /// which finds re-queueable turns by the `Supervisor:` prefix — does not carry it across
    /// a planning boundary. Structurally unreachable rather than merely unlikely:
    /// `PlanningPhasePolicy.isEligible` carries `!isAutovisor`, so the manager never has a
    /// planning phase to cross. A still-standing condition re-notifies on the fresh-pass wake
    /// regardless (`testFailedDeliveredMidPass_unaddressed_freshWakeFiresAfterPassEnds`).
    nonisolated static func composeAutovisorEventNotice(_ items: [AutovisorAttentionItem]) -> String {
        AutovisorReply.eventNotice(items).text
    }

    /// Top-level, currently-`.running` tasks whose latest run has a looping or hung
    /// role. Mirrors `evaluateRunTimeouts`' access pattern (running engine ⇒ task is
    /// loaded). The live token-activity timestamp comes from `streamingPreviewManager`
    /// (the per-step keying matches `DelegationLoopWatcher`/`executionStates`). Called
    /// only from the per-minute poll path, so the per-task detector cost stays off the
    /// hot observer path.
    func computeStuckTaskIDs(watchable: [TaskSummary], now: Date) -> Set<Int> {
        // User-tunable stuck-detection thresholds (Settings → Autovisor → Stuck
        // detection), defaulting to the constants when no snapshot is loaded.
        let tuning = snapshot?.workFolder.settings.autovisorTuning ?? .default
        var stuck: Set<Int> = []
        for summary in watchable where taskEngineStates[summary.id] == .running {
            guard let task = loadedTask(summary.id) else { continue }
            let verdict = AutovisorStuckEvaluator.evaluate(
                task: task, now: now,
                lastStreamActivityAt: { self.streamingPreviewManager.lastStreamActivity(stepID: $0, taskID: summary.id) },
                liveStreamText: { self.streamLiveText(stepID: $0, taskID: summary.id) },
                processingStatus: { self.streamProcessingStatus(stepID: $0, taskID: summary.id) },
                hangSeconds: tuning.stuckHangSeconds,
                prefillHangSeconds: tuning.stuckPrefillHangSeconds,
                loopRecencySeconds: tuning.stuckLoopRecencySeconds
            )
            if verdict.isStuck { stuck.insert(summary.id) }
        }
        return stuck
    }

    /// Top-level, currently-`.paused` tasks whose latest pause is a run-timeout watchdog pause.
    /// Reads `loadedTask` only (never hydrates from disk on the wake path) and reuses
    /// `autovisorPauseReason(of:)` so built-in wakes match `task_status` and `AutovisorEventFeed`.
    func computeTimedOutTaskIDs(watchable: [TaskSummary]) -> Set<Int> {
        var timedOut: Set<Int> = []
        for summary in watchable where summary.status == .paused {
            guard let task = loadedTask(summary.id) else { continue }
            if autovisorPauseReason(of: task) == .timedOut {
                timedOut.insert(summary.id)
            }
        }
        return timedOut
    }
}

#if DEBUG
extension NTMSOrchestrator {
    /// Test seam: a wake begun NOW, in the folder the process describes — what a suite that
    /// stages a condition and wakes the manager by hand means. Production hands every wake the
    /// lifecycle of the poll loop or of the transition that scheduled it.
    func wakeAutovisorForEvents(now: Date = MonotonicClock.shared.now(), includeStuck: Bool = false) async {
        let lifecycle = currentFolderLifecycle
        await wakeAutovisorForEvents(now: now, includeStuck: includeStuck, within: lifecycle)
    }
}
#endif
