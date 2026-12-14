import Foundation
#if DEBUG
import Synchronization
#endif

// MARK: - Activity Feed Builder

/// Pure transformation layer: converts raw domain data into display-ready timeline items.
/// Stateless and testable — no environment dependencies.
nonisolated enum ActivityFeedBuilder {

    // MARK: - Tagged Item

    /// A timeline item annotated with section header visibility and (optionally) a
    /// team-boundary band that should render above the item. The boundary fires
    /// when the previous item belonged to a different `originTaskID`, marking
    /// transitions into / back out of a delegated child team's activity.
    nonisolated struct TaggedItem: Identifiable {
        let item: TeamActivityTimelineItem
        let showSectionHeader: Bool
        /// `nil` for items at parent→same-task continuations; non-nil at team
        /// boundaries (e.g. transitioning into a delegated child team or returning
        /// to the parent). The view renders a slim band labeled with the team
        /// name and the delegating role for transitions into a child.
        let boundary: TeamBoundary?
        /// True when this item CONTINUES the model turn opened by the item
        /// above it — a tool call, or the artifact that call produced, emitted
        /// by the assistant message directly above.
        ///
        /// The feed hugs continuations to their turn
        /// (`ActivityCardTokens.turnHugSpacing`) and opens a clear gap before
        /// the next one (`turnGapSpacing`), so a bubble that is nothing but a
        /// `Thinking` row visibly belongs to the calls BELOW it rather than
        /// floating equidistant between two cards.
        ///
        /// `var` with a default because four test helpers construct this type
        /// with three arguments. `false` means "opens a turn", i.e. the larger
        /// gap — the safe side for a hand-built item.
        var continuesTurn: Bool = false
        var id: String { item.id }
    }

    /// Visual marker for a team-boundary transition between consecutive items.
    /// `direction` is set by the builder based on whether the new item descends
    /// further into delegated activity (`.intoChild`) or returns up the chain
    /// (`.backToParent`).
    nonisolated struct TeamBoundary: Equatable {
        enum Direction: Equatable { case intoChild, backToParent }
        let direction: Direction
        let teamName: String
        let delegatedFromRoleName: String?
        let delegationDepth: Int
    }

    // MARK: - Descendant input

    /// One delegated descendant of the active task contributing items to the
    /// merged timeline. The view resolves these by walking the *displayed run's*
    /// per-step delegation history (`runScopedDescendantIDs`) and threads the
    /// resolved `(task, run, teamRoles)` triple here so the builder doesn't need
    /// to know about `NTMSOrchestrator`.
    nonisolated struct DescendantTask {
        let task: NTMSTask
        let run: Run
        let teamRoles: [TeamRoleDefinition]
        let teamName: String?
        let delegationDepth: Int
        /// Display name of the role in the parent task that issued the
        /// `delegate_to_team` call producing this descendant. Used for the
        /// "delegated by …" subtitle on the boundary band.
        let delegatedFromRoleName: String?
    }

    /// Child task ids delegated within ONE specific parent run, transitively
    /// (direct children + their nested delegations). Walks each step's
    /// `delegationChildIDs` — the append-only history that includes both
    /// completed and in-flight delegations — so a fresh run with empty
    /// histories yields `[]` (the fix: old-run children never leak into a new
    /// run's feed).
    ///
    /// Run-scoped on purpose: `TasksIndex.descendantIDs(of:)` is run-agnostic
    /// (every descendant the parent ever spawned), which is what caused a new
    /// run to keep showing the previous run's delegated-team activity.
    ///
    /// The walk is transitive, not a flat one-level pass, because a
    /// grandchild's id lives in the *child's* run step history, not the parent
    /// run's — a flat filter would drop depth-2/3 descendants that the feed
    /// shows today.
    ///
    /// Two independent guards, doing different jobs:
    /// - **Termination** is provided entirely by `result`-membership dedup:
    ///   `tasksByID` is finite and each id is inserted at most once, so even a
    ///   corrupted-tasks-index self-cycle (a child whose history points back at
    ///   an ancestor) cannot loop. `maxDepth` is NOT needed for this.
    /// - **`maxDepth`** is a depth-scoping bound mirroring the delegation depth
    ///   cap (`DelegationConstants.maxDelegationDepth`) — it stops the walk
    ///   surfacing descendants beyond the cap, not cycles. (Loose analogy to the
    ///   cycle guards in `TasksIndex.descendantIDs` / `ancestorIDs`, though those
    ///   use a separate `visited` set and the wider `treeTraversalSafetyCap`.)
    ///
    /// Each child contributes its latest run (`runs.last`). Benign today: a
    /// delegation child has exactly one run (created fresh on delegate; resume /
    /// forward / cancel reuse it; the recurrence scheduler skips child tasks), so
    /// `runs.last` is the run contemporaneous with `parentRun`.
    /// Dictionary-shaped convenience for callers that already hold a map (the tests, and
    /// anything that needs every task anyway). Production goes through the closure form:
    /// only a handful of ids are ever looked up, so building a map of every loaded task
    /// costs more than the walk it serves.
    static func runScopedDescendantIDs(
        parentRun: Run,
        tasksByID: [Int: NTMSTask],
        maxDepth: Int = DelegationConstants.maxDelegationDepth
    ) -> Set<Int> {
        runScopedDescendantIDs(parentRun: parentRun, maxDepth: maxDepth) { tasksByID[$0] }
    }

    static func runScopedDescendantIDs(
        parentRun: Run,
        maxDepth: Int = DelegationConstants.maxDelegationDepth,
        resolveTask: (Int) -> NTMSTask?
    ) -> Set<Int> {
        var result: Set<Int> = []
        var frontier: [(run: Run, depth: Int)] = [(parentRun, 0)]
        while let (run, depth) = frontier.popLast() {
            guard depth < maxDepth else { continue }
            for step in run.steps {
                for childID in step.delegationChildIDs where !result.contains(childID) {
                    result.insert(childID)
                    if let childRun = resolveTask(childID)?.runs.last {
                        frontier.append((childRun, depth + 1))
                    }
                }
            }
        }
        return result
    }

    /// Build the `DescendantTask` list for the feed, scoped to `displayedRun`.
    /// Wraps `runScopedDescendantIDs` (which decides *which* children belong to
    /// the displayed run) and hydrates each into a `DescendantTask` carrying the
    /// child's latest run, team roster, team name, and the delegating role's
    /// display name for the boundary band.
    ///
    /// `resolveTeam` is injected (rather than reaching into `NTMSOrchestrator`)
    /// so this stays a pure, testable function — same closure-injection pattern
    /// as `buildTimelineItems(isStreaming:)`. The view passes
    /// `{ store.resolvedTeam(for: $0) }`.
    ///
    /// A scoped id whose task isn't in `tasksByID`, or whose task has no runs,
    /// is skipped — it has no run to render (graceful degradation for an evicted
    /// child; matches the prior behavior).
    /// Dictionary-shaped convenience — see `runScopedDescendantIDs(parentRun:tasksByID:)`.
    static func resolveRunScopedDescendants(
        displayedRun: Run,
        tasksByID: [Int: NTMSTask],
        resolveTeam: (NTMSTask) -> Team,
        maxDepth: Int = DelegationConstants.maxDelegationDepth
    ) -> [DescendantTask] {
        resolveRunScopedDescendants(
            displayedRun: displayedRun, resolveTeam: resolveTeam, maxDepth: maxDepth,
            resolveTask: { tasksByID[$0] })
    }

    static func resolveRunScopedDescendants(
        displayedRun: Run,
        resolveTeam: (NTMSTask) -> Team,
        maxDepth: Int = DelegationConstants.maxDelegationDepth,
        resolveTask: (Int) -> NTMSTask?
    ) -> [DescendantTask] {
        let scopedIDs = runScopedDescendantIDs(
            parentRun: displayedRun, maxDepth: maxDepth, resolveTask: resolveTask)
        guard !scopedIDs.isEmpty else { return [] }

        var descendants: [DescendantTask] = []
        descendants.reserveCapacity(scopedIDs.count)
        for childID in scopedIDs {
            guard let childTask = resolveTask(childID),
                  let childRun = childTask.runs.last
            else { continue }
            let childTeam = resolveTeam(childTask)
            // Resolve the delegating role's name in the parent team for the
            // boundary-band subtitle. `parentRoleID` on the child is the
            // canonical seeded TeamRoleDefinition.id of the role that called
            // delegate_to_team.
            let parentRoleName: String?
            if let parentRoleID = childTask.parentRoleID,
               let parentTask = resolveTask(childTask.parentTaskID ?? -1) {
                parentRoleName = resolveTeam(parentTask).roles.roleName(for: parentRoleID)
            } else {
                parentRoleName = nil
            }
            descendants.append(DescendantTask(
                task: childTask,
                run: childRun,
                teamRoles: childTeam.roles,
                teamName: childTeam.name,
                delegationDepth: childTask.delegationDepth,
                delegatedFromRoleName: parentRoleName
            ))
        }
        return descendants
    }

    // MARK: - Build

    /// One rebuild's two outputs, produced by the SAME walk over the same steps.
    nonisolated struct TimelineBuild {
        let items: [TaggedItem]
        /// Message ids that are the implicit stream target of a `.running` step
        /// — its latest visible turn by `createdAt`, at most one per running
        /// step, for the active task and every descendant walked. Derived
        /// inside `emitItems`' message walk, so it can never name a message of
        /// a step this build did not walk.
        let implicitStreamTargetIDs: Set<UUID>
    }

    /// Builds the sorted, annotated activity timeline from domain data.
    /// - Parameters:
    ///   - steps: Pre-filtered step executions for the active team members.
    ///   - run: The active run (for meetings and change requests).
    ///   - activeTaskID: Origin task ID stamped onto every item from `steps`/`run`.
    ///     When the caller renders for a "no project loaded" preview the value is
    ///     irrelevant; the parameter defaults to `0` so existing tests/callers
    ///     that don't care about delegation can omit it.
    ///   - descendantTasks: Optional list of delegated descendants to interleave
    ///     into the timeline. Items from each descendant are stamped with that
    ///     descendant's task ID.
    ///   - stepArtifactContentCache: Maps step IDs to artifact file contents
    ///     (for hiding redundant messages whose content equals a step artifact).
    ///     Keyed by `step.id` — descendants share the same lookup space; same-name
    ///     artifact-content collisions across teams are accepted as dormant
    ///     V1 cosmetic risk.
    ///   - debugModeEnabled: When true, includes all messages without filtering.
    ///   - isStreaming: Returns true if the message with the given ID is actively streaming.
    ///
    /// A projection of `buildTimeline(...)`. Kept with this exact signature so
    /// the ConversationLog renderer and the test corpus keep one call shape;
    /// the view model calls `buildTimeline` to also receive the implicit
    /// stream targets and to hand in its per-step caches.
    static func buildTimelineItems(
        steps: [StepExecution],
        run: Run?,
        teamRoles: [TeamRoleDefinition] = [],
        activeTaskID: Int = 0,
        descendantTasks: [DescendantTask] = [],
        supervisorBrief: String? = nil,
        supervisorBriefDate: Date? = nil,
        supervisorTask: String? = nil,
        supervisorClippedTexts: [String] = [],
        supervisorAttachmentPaths: [String] = [],
        supervisorProjectFolderURL: URL? = nil,
        supervisorAuthorLabel: String? = nil,
        stepArtifactContentCache: [String: Set<String>],
        debugModeEnabled: Bool,
        activeQuestions: [SupervisorQuestionInbox.PendingQuestion] = [],
        activeQuestionsRenderedElsewhere: Bool = true,
        isStreaming isStreamingQuery: (UUID) -> Bool
    ) -> [TaggedItem] {
        buildTimeline(
            steps: steps,
            run: run,
            teamRoles: teamRoles,
            activeTaskID: activeTaskID,
            descendantTasks: descendantTasks,
            supervisorBrief: supervisorBrief,
            supervisorBriefDate: supervisorBriefDate,
            supervisorTask: supervisorTask,
            supervisorClippedTexts: supervisorClippedTexts,
            supervisorAttachmentPaths: supervisorAttachmentPaths,
            supervisorProjectFolderURL: supervisorProjectFolderURL,
            supervisorAuthorLabel: supervisorAuthorLabel,
            stepArtifactContentCache: stepArtifactContentCache,
            debugModeEnabled: debugModeEnabled,
            activeQuestions: activeQuestions,
            activeQuestionsRenderedElsewhere: activeQuestionsRenderedElsewhere,
            isStreaming: isStreamingQuery
        ).items
    }

    /// The full build: items plus the implicit-stream-target set, one walk.
    ///
    /// Two extra closures let a caller with per-step runtime caches supply them
    /// without the builder growing state (it stays stateless — the detached
    /// ConversationLog render shares it and must not see a view's memo):
    ///   - `askIndex(originTaskID, step)` — the step's `AskCallIndex`. The
    ///     default scans `step.toolCalls`; the view model returns an index
    ///     extended suffix-only from its `TaskStepKey`-keyed cache.
    ///   - `escalationThinking(key, answerMessageID, compute)` — the escalation
    ///     card's resolved `thinking` for the answer turn `answerMessageID`. The
    ///     default calls `compute()`; the view model memoizes by that key (see
    ///     `ThinkingResolver` for why the value is frozen once the answer exists).
    /// Both are non-escaping and passed straight through to `emitItems` — not
    /// wrapped in closure literals, for the reason the `isStreaming` local
    /// function below exists.
    static func buildTimeline(
        steps: [StepExecution],
        run: Run?,
        teamRoles: [TeamRoleDefinition] = [],
        activeTaskID: Int = 0,
        descendantTasks: [DescendantTask] = [],
        supervisorBrief: String? = nil,
        supervisorBriefDate: Date? = nil,
        supervisorTask: String? = nil,
        supervisorClippedTexts: [String] = [],
        supervisorAttachmentPaths: [String] = [],
        supervisorProjectFolderURL: URL? = nil,
        supervisorAuthorLabel: String? = nil,
        stepArtifactContentCache: [String: Set<String>],
        debugModeEnabled: Bool,
        activeQuestions: [SupervisorQuestionInbox.PendingQuestion] = [],
        activeQuestionsRenderedElsewhere: Bool = true,
        askIndex: (Int, StepExecution) -> AskCallIndex = { AskCallIndex(toolCalls: $1.toolCalls) },
        escalationThinking: (TaskStepKey, UUID, () -> String?) -> String? = { _, _, compute in compute() },
        isStreaming isStreamingQuery: (UUID) -> Bool
    ) -> TimelineBuild {
        // Every ask of the caller's closure goes through here so `StreamQueryProbe`
        // can count them — the seam `ActivityFeedBuilderSortCostTests` uses to pin
        // the ask at Θ(N) rather than Θ(N log N). A local FUNCTION, not a closure
        // literal: `isStreamingQuery` is non-escaping, and a closure that captured
        // it would be an escaping capture of a non-escaping parameter. The probe
        // call compiles away in release; the indirection stays in both so the two
        // configurations run the same shape.
        func isStreaming(_ id: UUID) -> Bool {
            #if DEBUG
            StreamQueryProbe.note()
            #endif
            return isStreamingQuery(id)
        }
        var items: [TeamActivityTimelineItem] = []
        var implicitStreamTargets: Set<UUID> = []

        // Compute once — `emitItems` matches `msg.id` against this set to suppress
        // the assistant bubble whose turn the question card is currently fronting.
        // Same precomputed list as the composer's chips, so the two surfaces can
        // never drift ("question card visible but feed still shows the bubble" or
        // vice versa). Active task + descendants share the same set since
        // `paired.id` (i.e. `LLMMessage.id`) is a globally-unique UUID.
        //
        // Only turns the card FULLY renders are suppressible. A turn that also
        // carried prose keeps its bubble: the card renders `question` + `thinking`
        // and nothing else, so suppressing it would leave that prose with no
        // surface at all. Each active question decides independently.
        let suppressedMessageIDs: Set<UUID> = Set(activeQuestions.compactMap { q -> UUID? in
            guard let paired = q.paired, paired.isFullyRenderedByQuestionCard else { return nil }
            return paired.id
        })

        // Active task: emit items as before, stamped with activeTaskID.
        emitItems(
            into: &items,
            implicitStreamTargets: &implicitStreamTargets,
            steps: steps,
            run: run,
            teamRoles: teamRoles,
            originTaskID: activeTaskID,
            stepArtifactContentCache: stepArtifactContentCache,
            debugModeEnabled: debugModeEnabled,
            suppressedMessageIDs: suppressedMessageIDs,
            activeQuestionsRenderedElsewhere: activeQuestionsRenderedElsewhere,
            askIndex: askIndex,
            escalationThinking: escalationThinking,
            isStreaming: isStreaming
        )

        // Descendants: same emission logic, stamped per descendant's task ID.
        // Each descendant's `run` contributes its meetings, change requests,
        // and supervisor-input notifications; the builder does NOT emit the
        // descendant's supervisor-task brief (would visually duplicate the
        // parent's `delegate_to_team` tool-call card).
        for descendant in descendantTasks {
            emitItems(
                into: &items,
                implicitStreamTargets: &implicitStreamTargets,
                steps: descendant.run.steps,
                run: descendant.run,
                teamRoles: descendant.teamRoles,
                originTaskID: descendant.task.id,
                stepArtifactContentCache: stepArtifactContentCache,
                debugModeEnabled: debugModeEnabled,
                suppressedMessageIDs: suppressedMessageIDs,
                activeQuestionsRenderedElsewhere: activeQuestionsRenderedElsewhere,
                askIndex: askIndex,
                escalationThinking: escalationThinking,
                isStreaming: isStreaming
            )
        }

        // Supervisor task (always first — task.createdAt predates any step execution).
        // Only emitted for the ACTIVE task; descendants don't get their own card.
        if let brief = supervisorBrief,
           !brief.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           let date = supervisorBriefDate {
            // Strip embedded file/clip sections from display text (content is inline for LLM only)
            let rawTask = supervisorTask ?? brief
            let stripped = stripAttachedFiles(from: rawTask)
            let displayTask = stripped.text ?? rawTask
            // Merge clip/attachment paths from both the stripped text and the structured fields
            let allClips = supervisorClippedTexts.isEmpty ? stripped.clippedTexts : supervisorClippedTexts
            let allPaths = supervisorAttachmentPaths.isEmpty ? stripped.paths : supervisorAttachmentPaths
            let trimmedAuthor = supervisorAuthorLabel?.trimmingCharacters(in: .whitespacesAndNewlines)
            items.append(.supervisorTask(
                brief: brief,
                taskCreatedAt: date,
                supervisorTask: displayTask,
                clippedTexts: allClips,
                attachmentPaths: allPaths,
                workFolderURL: supervisorProjectFolderURL,
                originTaskID: activeTaskID,
                authorLabel: (trimmedAuthor?.isEmpty == false) ? trimmedAuthor : nil
            ))
        }

        // Two-key sort: (pinnedToEnd ascending, createdAt ascending). The active
        // task's streaming preview bubbles pin to the bottom of the feed even when
        // their `createdAt` is mid-history — necessary because a streaming item's
        // `createdAt` is not guaranteed to be the latest in the step (later
        // non-streaming items like retry-error messages can land while the
        // preview is alive). Descendant-task streaming items are NOT pinned: the
        // `annotate` pass below emits a `TeamBoundary` band on every
        // `originTaskID` transition, so pinning a descendant stream past parent
        // items would synthesize a spurious cross-team band right before a
        // content-less "Waiting" bubble. Concurrent streaming items in the
        // active task order among themselves by `createdAt`.
        //
        // Decorate–sort–undecorate: the pin flag is computed ONCE per item, not
        // twice per comparison. `isStreaming` is the caller's closure and reaches
        // `StreamingPreviewManager` (an `@Observable`), and `sorted` performs
        // Θ(N log N) comparisons, so asking inside the comparator asked it
        // 2·N·log₂N times per rebuild — at four rebuilds per model turn
        // (`TimelineRebuildProbe`) over a conversation that only grows. Now Θ(N).
        //
        // The permutation is identical by construction, not by luck: the
        // comparator is still a pure function of the same two values, so every
        // comparison returns exactly what it returned before — which is what
        // discharges DEBTS D-24's requirement that the equal-key order be pinned
        // before this sort is touched (`continuesTurn` derives turn grouping from
        // adjacency here). `ActivityFeedBuilderSortCostTests` pins it anyway,
        // because "identical by construction" is an argument and a pin is a
        // mechanism.
        let sorted = zip(items, items.map {
            $0.isStreamingItem(isStreaming: isStreaming) && $0.originTaskID == activeTaskID
        })
        .sorted { lhs, rhs in
            if lhs.1 != rhs.1 { return !lhs.1 }
            return lhs.0.createdAt < rhs.0.createdAt
        }
        .map(\.0)

        // Index descendants by task ID for boundary annotation lookups.
        var descendantsByID: [Int: DescendantTask] = [:]
        for d in descendantTasks { descendantsByID[d.task.id] = d }
        return TimelineBuild(
            items: annotate(sorted, activeTaskID: activeTaskID, descendantsByID: descendantsByID),
            implicitStreamTargetIDs: implicitStreamTargets
        )
    }

    // MARK: - Per-task emission

    /// Everything the second step loop needs that the first step loop already
    /// derived — computed ONCE per step per build and read back by POSITION.
    ///
    /// Indexed by the step's position in `steps`, never by `step.id`: the id is
    /// the role id and repeats across descendant tasks within one build.
    private struct StepFeedAux {
        /// Positions of the step's calls that PARKED it — the ask index (one `toolCalls`
        /// pass, or none when the caller's cache already describes the array) minus every
        /// refused ask, read off the live array (`AskCallIndex.parkedPositions(in:)`).
        let parkedAsks: [Int]
        /// Positions in `llmConversation` of every message that RESOLVED a park
        /// (`MessageSourceContext.resolvesSupervisorAsk` — an answer, or the
        /// `[ Ask as form ]` directive), in conversation order: the SAME ordered
        /// filter both loops used to materialize separately, so resolution k
        /// still pairs with park k.
        let answerIndices: [Int]
        /// The settled escalation card, when the step renders one.
        let card: EscalationCard?
        /// `step.hasActiveSupervisorInput`, evaluated once.
        /// The trailing ask card yields to whichever surface owns the live question.
        /// False when the question is answered, or when nothing else renders it.
        let ownedElsewhere: Bool
    }

    private static func emitItems(
        into items: inout [TeamActivityTimelineItem],
        implicitStreamTargets: inout Set<UUID>,
        steps: [StepExecution],
        run: Run?,
        teamRoles: [TeamRoleDefinition],
        originTaskID: Int,
        stepArtifactContentCache: [String: Set<String>],
        debugModeEnabled: Bool,
        suppressedMessageIDs: Set<UUID> = [],
        activeQuestionsRenderedElsewhere: Bool = true,
        askIndex: (Int, StepExecution) -> AskCallIndex,
        escalationThinking: (TaskStepKey, UUID, () -> String?) -> String?,
        isStreaming: (UUID) -> Bool
    ) {
        var aux: [StepFeedAux] = []
        aux.reserveCapacity(steps.count)

        // Step messages, tool calls, and artifacts
        for step in steps {
            let role = step.role
            // nil = cache not loaded yet → don't filter (messages stay visible until cache ready)
            let artifactContents: Set<String> = debugModeEnabled ? [] : (stepArtifactContentCache[step.id] ?? [])

            // Pairing-aware `.supervisorAnswer` suppression. The first
            // `parkedAsks.count` answer messages (conversation order — the SAME index
            // rule the answered-notification loop below uses, so the two surfaces
            // can't disagree) pair with the calls that PARKED the step — a refused
            // ask asked nothing (`StepToolCall.isRefusedAsk`) — and render
            // inside their Q&A cards. The escalation card (no parked ask — drift
            // caps / loop parks; Autovisor idle parks render directly as Supervisor
            // bubbles) owns at most the LATEST answer, and only
            // while its gate holds (`escalationCard(for:hasParkedAsk:ownedElsewhere:)`). Every
            // OTHER answer is UNPAIRED and falls through to a durable Supervisor
            // bubble — without this, a re-park clearing `step.supervisorAnswer`
            // (single-slot) made the user's answer vanish from the feed entirely,
            // even though the LLM had already consumed it.
            //
            // One per-step auxiliary, derived here and read by the second loop
            // through `aux`. This used to be separate passes per step per rebuild
            // over `toolCalls` / `llmConversation` — a `count`, a `filter`, two
            // `contains`, two `last(where:)` and two gated `.supervisorAnswer`
            // filters — plus three `hasActiveSupervisorInput` evaluations (an O(1)
            // flag check that walks the conversation tail only when the trailing
            // call is an ask), on receivers with no ceiling
            // (`LLMConstants.maxToolIterations == 0`) and on the feed's 50 ms
            // streaming cadence. Now: one `toolCalls` pass (or none, when the
            // caller's cache already describes the array) and the ONE conversation
            // walk below that emits the bubbles anyway.
            let asks = askIndex(originTaskID, step)
            // Refusals are read off the LIVE array, never from the cache: a call is appended
            // before it runs and its `isError` lands with the result.
            let parkedAsks = asks.parkedPositions(in: step.toolCalls)
            // Suppression needs BOTH halves: the question is live, AND some other surface
            // is rendering it. The second half is not a given — the docked composer is
            // hidden for a closed task, a historical run and a read-only board, and
            // suppressing there deletes the last question from the record with nothing
            // left to show it. `activeQuestions` is already emptied for those cases (it
            // feeds `suppressedMessageIDs`), so the bubble half was gated and the CARD
            // half was not; this is the missing half of the same gate.
            let questionOwnedElsewhere =
                activeQuestionsRenderedElsewhere && step.hasActiveSupervisorInput
            let card = Self.escalationCard(
                for: step, hasParkedAsk: !parkedAsks.isEmpty, ownedElsewhere: questionOwnedElsewhere)
            let cardOwnedAnswerID = card?.answerMessage?.id
            var answerIndices: [Int] = []

            // Implicit stream target: the ONE message a `.running` step streams
            // into — its latest VISIBLE turn by `createdAt`. Strict `>` keeps the
            // FIRST maximum; `max(by: createdAt)` and not `last`, because
            // `commitStreamingContent` re-stamps a committed turn forward and a
            // tool turn can carry a later timestamp than the assistant turn that
            // produced it. Folded into this walk — the walk that emits the very
            // bubbles the pill decorates — so the set and the items can never
            // describe different steps. The verbatim law survives as the oracle
            // in `TeamActivityFeedImplicitStreamTargetTests`.
            let trackImplicitTarget = step.status == .running
            var latestVisible: LLMMessage?
            let pendingRevisionRaw = step.revisionComment.map(MessageSourceContext.rawFeedback)
            var hasRecordedPendingRevisionFeedback = false
            var lastUtteranceItemIndex: Int?

            for (position, msg) in step.llmConversation.enumerated() {
                if let pendingRevisionRaw,
                   msg.sourceContext == .supervisorFeedback,
                   msg.displayContent == pendingRevisionRaw {
                    hasRecordedPendingRevisionFeedback = true
                }
                // Answer pairing runs over the FULL conversation, before the visible-role guard,
                // gated on BOTH position and chronology (`msg.createdAt > call.createdAt`,
                // matching `StepExecution.activeAskCall`). A resolving message written BEFORE
                // the next parked ask (e.g. a legacy persisted `wait_for_events` `.supervisorAnswer`
                // or a pre-ask / interleaved escalation answer) cannot answer a question that had
                // not been asked yet, so it stays unpaired as a durable Supervisor bubble instead
                // of stealing the later ask's slot. Widened to every `resolvesSupervisorAsk`
                // context so the `[ Ask as form ]` directive consumes its own park rather than
                // shifting park k+1 onto park k.
                var isPairedAnswer = false
                if msg.sourceContext?.resolvesSupervisorAsk == true,
                   answerIndices.count < parkedAsks.count,
                   msg.createdAt > step.toolCalls[parkedAsks[answerIndices.count]].createdAt {
                    isPairedAnswer = true
                    answerIndices.append(position)
                }
                // `.system` turns are the prompt the app built — except a notice the app wrote for
                // the PERSON (`.personNotice`: the pre-flight's "LLM server (…) unavailable"), which
                // is persisted as `.system` and drawn as a one-line notice row.
                guard msg.role != .tool,
                      msg.role != .system || msg.sourceContext == .personNotice
                else { continue }
                if trackImplicitTarget {
                    #if DEBUG
                    ImplicitStreamTargetProbe.noteExamined()
                    #endif
                    if latestVisible == nil || msg.createdAt > latestVisible!.createdAt {
                        latestVisible = msg
                    }
                }
                let hasThinking = msg.thinking.map {
                    !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                } ?? false
                let isActivelyStreaming = isStreaming(msg.id)
                if msg.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    && !hasThinking && !isActivelyStreaming
                {
                    continue
                }
                if !debugModeEnabled && msg.role == .user {
                    if msg.sourceRole == nil && msg.sourceContext == nil { continue }
                    // `.supervisorAnswer` by NAME, not `resolvesSupervisorAsk`: a card
                    // absorbs what the SUPERVISOR said, and the `[ Ask as form ]` directive
                    // exists to be its own `# system: form request` row — the card for the
                    // park it resolved is not drawn at all (see the notification loop below).
                    if msg.sourceContext == .supervisorAnswer,
                       isPairedAnswer || msg.id == cardOwnedAnswerID {
                        continue  // rendered inside its ask card / the escalation Q&A card
                    }
                }
                // `artifactContents.isEmpty` FIRST: `Set.contains` hashes the whole
                // message body, so without this the rebuild re-hashed every message of
                // every step on every appended turn — for a set that is empty on any step
                // that produced no artifact.
                if !debugModeEnabled && !artifactContents.isEmpty && !msg.content.isEmpty
                    && artifactContents.contains(msg.content) && !hasThinking
                {
                    continue
                }
                // Drop ghost `.supervisorMessage` turns that resolve to
                // nothing after attribution-prefix strip + marker strip.
                // Streaming turns are exempt — the indicator row needs
                // the bubble alive even before first delta lands.
                if !isActivelyStreaming && shouldSuppressEmptySupervisorMessage(msg) {
                    continue
                }
                // Suppress the assistant turn paired with an active `ask_supervisor`
                // — but only when the composer's question card renders everything
                // that turn had to say (see `isFullyRenderedByQuestionCard`, applied
                // when `suppressedMessageIDs` is built). A turn carrying prose is
                // never in the set: the card has rendered no body since `cfe23f5b`,
                // so this bubble is that prose's only surface. Once `supervisorAnswer`
                // is set, the id drops out of the set and a suppressed bubble
                // reappears as history. Streaming exemption: while the preview is
                // live the user is watching the response come in; the composer chip
                // only takes over after commit. See plan `replied-structured-petal.md`.
                if !isActivelyStreaming && suppressedMessageIDs.contains(msg.id) {
                    continue
                }
                let displayRole = msg.sourceRole
                    ?? (msg.sourceContext?.rendersAsSupervisorUtterance == true ? .supervisor : role)
                if msg.sourceContext?.rendersAsSupervisorUtterance == true {
                    lastUtteranceItemIndex = items.count
                }
                items.append(.llmMessage(message: msg, role: displayRole, stepID: step.id, originTaskID: originTaskID))
            }
            if let idx = lastUtteranceItemIndex,
               !step.needsSupervisorInput,
               !step.supervisorAnswerAttachmentPaths.isEmpty,
               step.supervisorQuestion?.trimmingCharacters(in: .whitespacesAndNewlines)
               == AutovisorConstants.idleParkQuestion {
                items[idx] = Self.mergingIdleParkAttachmentPaths(
                    into: items[idx],
                    structuredPaths: step.supervisorAnswerAttachmentPaths
                )
            }
            if trackImplicitTarget, let id = latestVisible?.id {
                implicitStreamTargets.insert(id)
            }
            // A revision the person did not write is shown before the step re-enters with it —
            // an external agent's (signed) or the built-in Autovisor's (`auto`, DEBTS D-M15).
            let pendingRevisionAuthor = step.revisionCommentAuthor?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let signedPendingRevision = pendingRevisionAuthor?.isEmpty == false
            if let pendingRevisionRaw,
               !pendingRevisionRaw.isEmpty,
               signedPendingRevision || step.revisionCommentIsFromAutomatedSupervisor == true,
               !hasRecordedPendingRevisionFeedback {
                let pendingFeedbackMessage = LLMMessage(
                    id: Self.deterministicPendingFeedbackID(for: step.id),
                    createdAt: step.updatedAt,
                    role: .user,
                    content: MessageSourceContext.supervisorFeedbackPrefix + pendingRevisionRaw,
                    sourceRole: .supervisor,
                    sourceContext: .supervisorFeedback,
                    authorLabel: signedPendingRevision ? pendingRevisionAuthor : nil,
                    isFromAutomatedSupervisor: true
                )
                items.append(.llmMessage(
                    message: pendingFeedbackMessage,
                    role: .supervisor,
                    stepID: step.id,
                    originTaskID: originTaskID
                ))
            }

            for call in step.toolCalls {
                items.append(.toolCall(call: call, role: role, stepID: step.id, originTaskID: originTaskID))
            }

            for artifact in step.artifacts {
                items.append(.artifact(artifact: artifact, role: role, stepID: step.id, originTaskID: originTaskID))
            }

            aux.append(StepFeedAux(
                parkedAsks: parkedAsks, answerIndices: answerIndices, card: card,
                ownedElsewhere: questionOwnedElsewhere))
        }

        // Meeting messages
        for meeting in run?.meetings ?? [] {
            for msg in meeting.messages {
                items.append(.meetingMessage(message: msg, meetingTopic: meeting.topic, originTaskID: originTaskID))
            }
        }

        // Change requests
        for cr in run?.changeRequests ?? [] {
            let targetName = teamRoles.roleName(for: cr.targetRoleID)
            items.append(.changeRequest(request: cr, targetRoleName: targetName, originTaskID: originTaskID))
        }

        // Supervisor timeline events an automated Supervisor wrote (<agent> accepted / closed /
        // paused / resumed); the person's own Pause and Resume are not drawn.
        for event in run?.supervisorEvents ?? [] where event.isDrawnInTheFeed {
            let roleName = event.roleID.map { teamRoles.roleName(for: $0) }
            items.append(.notification(
                stepID: event.roleID ?? "supervisor",
                role: .supervisor,
                type: .supervisorEvent(event: event, roleName: roleName),
                createdAt: event.createdAt,
                originTaskID: originTaskID
            ))
        }

        // Answered supervisor-input notifications. Active / in-flight questions
        // (including the multi-round race where `step.supervisorAnswer` is
        // stale from a previous round) are owned by the docked composer and
        // skipped here. `StepExecution.hasActiveSupervisorInput` is the shared predicate.
        for (stepIndex, step) in steps.enumerated() {
            // Everything derived in the first loop, read back by POSITION (the id
            // repeats across descendants). The INDEX pairing between the PARK
            // positions and the answer positions is load-bearing (see the note
            // above `asks` in the first loop): answer k pairs with park k, and
            // narrowing either array would silently re-pair them — which is exactly
            // what a refused ask counted as a park did (MeditationApp task 52 run 9,
            // 2026-09-11: the answer landed on the refused plain ask and every
            // refused form drew an "asked … (answered)" card).
            let a = aux[stepIndex]
            let questionOwnedElsewhere = a.ownedElsewhere

            // Built LAZILY — only a step that actually renders an ask card pays
            // the O(k log k) build; steps with no ask calls pay nothing, exactly
            // as the per-call reverse scans this replaces cost nothing there.
            var thinkingResolver: ThinkingResolver?

            for (index, position) in a.parkedAsks.enumerated() {
                let call = step.toolCalls[position]
                assert(call.isSupervisorAsk && !call.isRefusedAsk,
                       "AskCallIndex describes a different array — a `toolCalls` writer broke the closed set")
                let isLast = index == a.parkedAsks.count - 1
                if isLast && questionOwnedElsewhere { continue }

                // A park the `[ Ask as form ]` directive resolved draws NO Q&A card. The
                // `$ ask_supervisor` row plus the `# system: form request` row that follows
                // it IS the record, and a card here would re-render the directive as the
                // Supervisor's checkmarked reply — the attribution the context exists to
                // undo. Read off the RESOLVING MESSAGE, never off the step: the step keeps
                // only the latest resolution and these cards are per park, so a step field
                // would blank every earlier answered card on a step that was later sent back
                // to ask as a form.
                if index < a.answerIndices.count,
                   step.llmConversation[a.answerIndices[index]].sourceContext
                   == .questionnaireRequest
                {
                    continue
                }

                let question: String
                if let parsed = call.parsedSupervisorQuestion {
                    question = parsed
                } else if isLast {
                    question = step.supervisorQuestion
                        .flatMap { StepToolCall.parseSupervisorQuestion(from: $0) }
                        ?? step.supervisorQuestion ?? "?"
                } else {
                    question = "?"
                }

                let rawAnswer: String?
                let answerAuthor: String?
                // Who answered THIS park — read off its own answer turn (DEBTS D-M15). The step's
                // flag describes only the latest answer; the turn-less arms below are the only
                // ones left with nothing better to read.
                let wasAutoAnswered: Bool
                if index < a.answerIndices.count {
                    let answerTurn = step.llmConversation[a.answerIndices[index]]
                    let content = answerTurn.content
                    let prefix = MessageSourceContext.supervisorAnswerPrefix
                    rawAnswer = content.hasPrefix(prefix)
                        ? String(content.dropFirst(prefix.count))
                        : content
                    answerAuthor = answerTurn.authorLabel ?? (isLast ? step.supervisorAnswerAuthor : nil)
                    wasAutoAnswered = step.supervisorTurnWasAutomated(answerTurn)
                } else if isLast {
                    rawAnswer = step.supervisorAnswer
                    answerAuthor = step.supervisorAnswerAuthor
                    wasAutoAnswered = step.supervisorAnswerWasAuto
                } else {
                    rawAnswer = "(answered)"
                    answerAuthor = nil
                    wasAutoAnswered = step.supervisorAnswerWasAuto
                }

                if thinkingResolver == nil {
                    thinkingResolver = ThinkingResolver(conversation: step.llmConversation)
                }
                let thinking = thinkingResolver?.thinking(atOrBefore: call.createdAt)

                // Use answer timestamp (when Supervisor responded), fall back to call timestamp
                let answerTimestamp = index < a.answerIndices.count
                    ? step.llmConversation[a.answerIndices[index]].createdAt
                    : call.createdAt

                // The questionnaire belongs to the TRAILING ask or to no card at all. `step`
                // stores one — the latest park's — so attaching it to every ask card would draw
                // a form over an earlier plain question the role asked and the Supervisor
                // answered in prose.
                //
                // The discriminator is the step HOLDING a questionnaire, deliberately not the
                // trailing call's NAME. One park can be raised by several calls in one batch:
                // `accumulateSupervisorQuestion` folds a plain `ask_supervisor` emitted beside
                // a form into the SAME `SupervisorInquiry` as a free-text question, so the
                // trailing call is then named `ask_supervisor` while the park it belongs to is
                // a questionnaire — and a name check drops the whole form from the feed and
                // the audit log. Every park with no form clears the field
                // (`setNeedsSupervisorInput` assigns rather than writes conditionally), which
                // is what makes non-nil mean "this park".
                let answeredInquiry = isLast
                    ? step.supervisorInquiry.map {
                        AnsweredInquiry(inquiry: $0, answer: step.supervisorInquiryAnswer)
                    }
                    : nil

                appendSupervisorInputNotification(
                    into: &items,
                    step: step,
                    rawAnswer: rawAnswer,
                    question: question,
                    toolCallID: call.id,
                    thinking: thinking,
                    timestamp: answerTimestamp,
                    mergeStructuredAttachmentPaths: isLast,
                    answeredInquiry: answeredInquiry,
                    answerAuthor: answerAuthor,
                    wasAutoAnswered: wasAutoAnswered,
                    originTaskID: originTaskID
                )
            }

            // Escalation-path answered Q&A: `setNeedsSupervisorInput` from a
            // drift / refusal-loop / parse-failure / thinking-loop cap writes
            // `supervisorQuestion` + flag-true WITHOUT appending an
            // `ask_supervisor` tool call, then `answerSupervisorQuestion` writes
            // `supervisorAnswer` + flips the flag to false. Without this
            // synthesized notification, the answered Q&A would vanish from feed
            // history (the inner loop above iterates the ask positions, which are
            // empty for the escalation path). Active state is owned by
            // `SupervisorQuestionInbox.pending` (composer chip), so we only emit
            // history once the step is no longer active.
            //
            // Gate + answer message come from `escalationCard(for:hasParkedAsk:ownedElsewhere:)`
            // — the SAME value the message loop's bubble suppression consulted (via
            // `aux`), so the card and the durable answer bubble can never both
            // render (or both drop). Once a re-park clears `supervisorAnswer`, the
            // helper returns nil: this card yields and the answer survives as a
            // Supervisor bubble.
            if let card = a.card {
                // Latest answer turn = the stable anchor for sort position, item
                // identity, AND the thinking bound. `step.updatedAt` is re-stamped
                // by every later mutation (tool calls, messages), which made the
                // card drift below items that happened AFTER the answer; a fresh
                // UUID() per rebuild broke item identity + the supervisorThinking
                // window dedup; an unbounded thinking lookup re-bound the card's
                // "Thinking" row to post-answer reasoning as the step kept running.
                // The `??` arms are reachable only for task.json persisted before
                // `StepMessagingService.answerSupervisorQuestion` started appending
                // the `.supervisorAnswer` message in the same mutation that sets
                // `supervisorAnswer` — every live escalation-path writer routes
                // through it, so legacy data keeps the old behavior and new data
                // never hits the fallback.
                //
                // With an answer turn the resolved thinking is handed to the
                // caller's `escalationThinking` memo under (step, answer id): the
                // candidates at or before the answer are frozen once it exists (see
                // `ThinkingResolver`), so the value cannot change until a NEW answer
                // changes the key. The legacy nil-answer arm is never memoized —
                // its anchor moves with `updatedAt`.
                let answerMsg = card.answerMessage
                let anchor = answerMsg?.createdAt ?? step.updatedAt
                let thinking: String?
                if let answerMsg {
                    thinking = escalationThinking(
                        TaskStepKey(taskID: originTaskID, stepID: step.id), answerMsg.id
                    ) {
                        ThinkingResolver(conversation: step.llmConversation).thinking(atOrBefore: anchor)
                    }
                } else {
                    thinking = ThinkingResolver(conversation: step.llmConversation)
                        .thinking(atOrBefore: anchor)
                }
                appendSupervisorInputNotification(
                    into: &items,
                    step: step,
                    rawAnswer: step.supervisorAnswer,
                    question: card.question,
                    toolCallID: answerMsg?.id ?? UUID(),
                    thinking: thinking,
                    timestamp: anchor,
                    mergeStructuredAttachmentPaths: true,
                    answerAuthor: answerMsg?.authorLabel ?? step.supervisorAnswerAuthor,
                    // The latest answer either way: the card renders `step.supervisorAnswer`.
                    wasAutoAnswered: answerMsg.map(step.supervisorTurnWasAutomated) ?? step.supervisorAnswerWasAuto,
                    originTaskID: originTaskID
                )
            }

            if step.status == .failed {
                items.append(.notification(
                    stepID: step.id,
                    role: step.role,
                    type: .failed(errorMessage: step.failureReason),
                    createdAt: step.completedAt ?? step.updatedAt,
                    originTaskID: originTaskID
                ))
            }
        }
    }

    /// Preserves structured `step.supervisorAnswerAttachmentPaths` on a legacy pre-upgrade
    /// idle-park `.supervisorAnswer` bubble that was persisted with text + attachments before
    /// `StepMessagingService` started embedding `effectiveSupervisorAnswer` inline (when
    /// `escalationCard` previously merged those paths while running).
    private static func mergingIdleParkAttachmentPaths(
        into item: TeamActivityTimelineItem,
        structuredPaths: [String]
    ) -> TeamActivityTimelineItem {
        guard case let .llmMessage(msg, role, stepID, originTaskID) = item,
              msg.sourceContext == .supervisorAnswer,
              !structuredPaths.isEmpty
        else { return item }
        let stripped = stripAttachedFiles(from: msg.displayContent)
        let existing = Set(stripped.paths)
        var missingLines: [String] = []
        for path in structuredPaths where !existing.contains(path) {
            missingLines.append("- \(path)")
        }
        guard !missingLines.isEmpty else { return item }
        var updated = msg
        let block = missingLines.joined(separator: "\n")
        if stripped.paths.isEmpty {
            updated.content += "\n\n## Attached Files\n\(block)"
        } else {
            updated.content += "\n\(block)"
        }
        return .llmMessage(message: updated, role: role, stepID: stepID, originTaskID: originTaskID)
    }

    private static func deterministicPendingFeedbackID(for stepID: String) -> UUID {
        var bytes = [UInt8](repeating: 0, count: 16)
        for (idx, b) in stepID.utf8.prefix(16).enumerated() {
            bytes[idx] = b
        }
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }

    /// Gate + payload for the synthesized escalation Q&A card — the single
    /// source of truth shared by the message-loop bubble suppression and the
    /// card emission in `emitItems`, so the two surfaces can never double-render
    /// an answer or both drop it.
    ///
    /// The card fronts a PURE-escalation step's latest answered Q&A: no ask call
    /// that PARKED it — a refused ask is not one (drift / refusal-loop / parse-failure
    /// / thinking-loop caps write `supervisorQuestion` + the flag directly), not currently
    /// awaiting input, non-empty stored question that is NOT the Autovisor `wait_for_events`
    /// idle park (`AutovisorConstants.idleParkQuestion`), and `supervisorAnswer` still set.
    /// Idle-park messages are direct chat continuations rather than answered questions, so
    /// they render straight as Supervisor utterance bubbles from the moment they are sent
    /// (avoiding a transient "Autovisor asked: Idle — waiting for events…" card that morphs
    /// into a bubble on re-park, and avoiding double-rendering with `.supervisorMessage`).
    /// The moment a RE-park clears `supervisorAnswer` on a real escalation (single-slot —
    /// see `setNeedsSupervisorInput`), this returns nil: the card yields and every unpaired
    /// `.supervisorAnswer` message renders as a durable Supervisor bubble instead.
    struct EscalationCard {
        let question: String
        /// The `.supervisorAnswer` conversation message the card absorbs — nil
        /// only for legacy task.json persisted before
        /// `StepMessagingService.answerSupervisorQuestion` started appending the
        /// message (the card then falls back to `step.supervisorAnswer` alone).
        ///
        /// By NAME rather than `resolvesSupervisorAsk`, and it stays that way: the other
        /// resolving context is the `[ Ask as form ]` directive, which cannot reach an
        /// escalation park at all — `SupervisorQuestionnaireRequest.isAvailable` requires
        /// the park to be the role's OWN ask, and `requestQuestionnaire` refuses against
        /// the same policy. A step that never asked has no question to re-ask.
        let answerMessage: LLMMessage?
    }

    /// `hasParkedAsk` is whether any of the step's ask calls PARKED it — the ask index minus
    /// the refused asks, so a step whose every ask was refused and was then parked by a cap
    /// is the escalation shape it actually is — and `ownedElsewhere` its
    /// `hasActiveSupervisorInput` ANDed with "another surface renders the live
    /// question" — both passed in rather than recomputed so one build evaluates each
    /// exactly once per step (`EscalationCardProbe` counts this function's
    /// evaluations; `ActivityFeedBuilderTests` pin `== 1`).
    ///
    /// It is `ownedElsewhere` and not bare liveness because the card exists to keep the
    /// answered Q&A in the record: yielding to a composer that is not on screen would
    /// drop it instead.
    static func escalationCard(
        for step: StepExecution, hasParkedAsk: Bool, ownedElsewhere: Bool
    ) -> EscalationCard? {
        #if DEBUG
        EscalationCardProbe.noteEvaluated()
        #endif
        guard !hasParkedAsk,
              !ownedElsewhere,
              let question = step.supervisorQuestion?
                  .trimmingCharacters(in: .whitespacesAndNewlines),
              !question.isEmpty,
              question != AutovisorConstants.idleParkQuestion,
              step.supervisorAnswer != nil
        else { return nil }
        return EscalationCard(
            question: question,
            answerMessage: step.llmConversation.last(where: { $0.sourceContext == .supervisorAnswer })
        )
    }

    /// Shared notification-emission for both the per-`ask_supervisor` inner loop
    /// (normal path) and the escalation-path step exit. `stripAttachedFiles` +
    /// structured-paths merge + clipped-text extraction are identical between
    /// the two; only the inputs (toolCallID, thinking lookup, timestamp,
    /// raw-answer source, whether to merge structured paths) differ — those
    /// are passed in explicitly so the helper has no branching.
    private static func appendSupervisorInputNotification(
        into items: inout [TeamActivityTimelineItem],
        step: StepExecution,
        rawAnswer: String?,
        question: String,
        toolCallID: UUID,
        thinking: String?,
        timestamp: Date,
        mergeStructuredAttachmentPaths: Bool,
        answeredInquiry: AnsweredInquiry? = nil,
        answerAuthor: String? = nil,
        wasAutoAnswered: Bool,
        originTaskID: Int
    ) {
        let answer: String?
        var attachmentPaths: [String] = []
        var answerClippedTexts: [String] = []
        if let raw = rawAnswer {
            let stripped = stripAttachedFiles(from: raw)
            answer = stripped.text ?? (stripped.paths.isEmpty && stripped.clippedTexts.isEmpty ? nil : "")
            attachmentPaths = stripped.paths
            answerClippedTexts = stripped.clippedTexts
        } else {
            answer = nil
        }
        if mergeStructuredAttachmentPaths {
            let structuredPaths = step.supervisorAnswerAttachmentPaths
            if !structuredPaths.isEmpty {
                let existing = Set(attachmentPaths)
                for path in structuredPaths where !existing.contains(path) {
                    attachmentPaths.append(path)
                }
            }
        }
        let trimmedAuthor = answerAuthor?.trimmingCharacters(in: .whitespacesAndNewlines)
        items.append(.notification(
            stepID: step.id,
            role: step.role,
            type: .supervisorInput(
                question: question, answer: answer,
                answerAttachmentPaths: attachmentPaths,
                answerClippedTexts: answerClippedTexts,
                toolCallID: toolCallID, thinking: thinking,
                wasAutoAnswered: wasAutoAnswered,
                inquiry: answeredInquiry,
                answerAuthor: (trimmedAuthor?.isEmpty == false) ? trimmedAuthor : nil
            ),
            createdAt: timestamp,
            originTaskID: originTaskID
        ))
    }

    // MARK: - Helpers

    /// Whether `item` continues the model turn opened by `previous`.
    ///
    /// A model turn is one assistant utterance plus everything it emitted: the
    /// `.llmMessage` (whose bubble carries the `Thinking` row and the status
    /// row) and the `.toolCall` / `.artifact` items that message produced.
    /// Reasoning PRECEDES its own calls, so a continuation hugs UPWARD to the
    /// message that produced it — which is what puts the visual gap ABOVE a
    /// lone `Thinking` row instead of below it.
    ///
    /// Derived from SEQUENCE, not from a key: `StepToolCall` carries no turn
    /// index and `stepID` is the whole role step (an entire tool loop), so
    /// there is no id to group on. Adjacency is sound here because
    /// `buildTimelineItems` has already sorted by `createdAt` and
    /// `NTMSOrchestrator.beginStreaming` pre-creates the assistant message
    /// before any of that turn's calls can be appended.
    ///
    /// Conservative at the edges: meetings, change requests, notifications and
    /// the supervisor brief are not part of any model turn, and a role or
    /// origin-task change always breaks one.
    ///
    /// Known imprecision, not a regression: a tool-loop iteration that emits no
    /// VISIBLE assistant message leaves two consecutive `.toolCall`s reading as
    /// one turn. The literal `2` this rule replaces did exactly the same.
    static func continuesTurn(
        item: TeamActivityTimelineItem,
        previous: TeamActivityTimelineItem?
    ) -> Bool {
        guard let previous else { return false }
        switch item {
        case .toolCall, .artifact: break
        case .llmMessage, .meetingMessage, .changeRequest, .notification, .supervisorTask:
            return false
        }
        switch previous {
        case .llmMessage, .toolCall, .artifact: break
        case .meetingMessage, .changeRequest, .notification, .supervisorTask:
            return false
        }
        return item.roleID == previous.roleID
            && item.originTaskID == previous.originTaskID
    }

    /// Annotates sorted items with `showSectionHeader` and `boundary` flags.
    ///
    /// Section header fires when the consecutive `(roleID, originTaskID)` tuple
    /// changes — NOT just `roleID`. Without the originTaskID component, two roles
    /// in different teams that share the same `Role` enum case (e.g. both teams
    /// using `.softwareEngineer`) would visually merge into one continuous block
    /// after interleave; the role.baseID-based grouping was designed for a single
    /// team's timeline.
    ///
    /// It also fires when the AUTHOR changes (``headerAuthor(of:)``). Every Supervisor turn
    /// shares one `roleID`, and the queue persists a mixed batch as one turn per author, back to
    /// back — so without the author in the key, an agent's turn following the person's lost its
    /// header, and with it the only mark saying who wrote it (until 2026-11-08).
    ///
    /// Boundary band fires whenever the originTaskID changes between consecutive
    /// items. Direction is `.intoChild` when the new task is a descendant of the
    /// previous item's task (or the active task), `.backToParent` otherwise.
    private static func annotate(
        _ items: [TeamActivityTimelineItem],
        activeTaskID: Int,
        descendantsByID: [Int: DescendantTask]
    ) -> [TaggedItem] {
        var tagged: [TaggedItem] = []
        tagged.reserveCapacity(items.count)
        var prevRoleID: String? = nil
        var prevOriginTaskID: Int? = nil
        var prevAuthor: String? = nil
        var prevHadRoleID: Bool = false
        var prevItem: TeamActivityTimelineItem? = nil

        for item in items {
            let curRoleID = item.roleID
            let curOriginTaskID = item.originTaskID
            let curAuthor = Self.headerAuthor(of: item)

            // Section header rule (extended): fire on first item, when curRoleID is
            // nil (notifications/changeRequests always break grouping), or when
            // roleID, originTaskID or the header's author differs from the previous item.
            let showHeader = tagged.isEmpty
                || curRoleID == nil
                || !prevHadRoleID
                || prevRoleID != curRoleID
                || prevOriginTaskID != curOriginTaskID
                || prevAuthor != curAuthor

            // Boundary band: emitted on origin-task transitions only (never on
            // the very first item).
            let boundary: TeamBoundary?
            if let prevID = prevOriginTaskID, prevID != curOriginTaskID {
                if let entered = descendantsByID[curOriginTaskID] {
                    boundary = TeamBoundary(
                        direction: .intoChild,
                        teamName: entered.teamName ?? "Delegated Team",
                        delegatedFromRoleName: entered.delegatedFromRoleName,
                        delegationDepth: entered.delegationDepth
                    )
                } else if curOriginTaskID == activeTaskID {
                    // Returning to the active task. Use the leaving descendant's
                    // team name to label the band ("back from <team>").
                    let leaving = descendantsByID[prevID]
                    boundary = TeamBoundary(
                        direction: .backToParent,
                        teamName: leaving?.teamName ?? "parent team",
                        delegatedFromRoleName: leaving?.delegatedFromRoleName,
                        delegationDepth: leaving?.delegationDepth ?? 0
                    )
                } else {
                    // Cross-descendant transition (deep recursion). Show as
                    // .intoChild with whatever metadata we have.
                    let entered = descendantsByID[curOriginTaskID]
                    boundary = TeamBoundary(
                        direction: .intoChild,
                        teamName: entered?.teamName ?? "Delegated Team",
                        delegatedFromRoleName: entered?.delegatedFromRoleName,
                        delegationDepth: entered?.delegationDepth ?? 0
                    )
                }
            } else {
                boundary = nil
            }

            // Belt and braces: a header or a boundary band already separates the
            // item visually, and both fire on exactly the role / origin-task
            // changes `continuesTurn` rejects anyway.
            let continues = !showHeader
                && boundary == nil
                && Self.continuesTurn(item: item, previous: prevItem)

            tagged.append(TaggedItem(
                item: item,
                showSectionHeader: showHeader,
                boundary: boundary,
                continuesTurn: continues
            ))
            prevRoleID = curRoleID
            prevOriginTaskID = curOriginTaskID
            prevAuthor = curAuthor
            prevHadRoleID = curRoleID != nil
            prevItem = item
        }
        return tagged
    }

    /// The author a header's agent mark would show for this item, so a turn is never grouped
    /// under a header naming someone else. The AUTHOR only — the `(context)` word was never part
    /// of the grouping key and is not now. A message's comes from
    /// ``LLMMessage/sourceAttribution`` (already trimmed; no writer signs a system notice, whose
    /// row draws no mark); the task card's was trimmed when the item was built. `nil` for
    /// everything else: role turns, tools and artifacts carry no author.
    private static func headerAuthor(of item: TeamActivityTimelineItem) -> String? {
        switch item {
        case .llmMessage(let message, _, _, _):
            return message.sourceAttribution.author
        case .supervisorTask(_, _, _, _, _, _, _, let authorLabel):
            return authorLabel
        case .toolCall, .artifact, .meetingMessage, .notification, .changeRequest:
            return nil
        }
    }
}

#if DEBUG
/// Counts how many times `buildTimelineItems` asks the caller's `isStreaming`
/// closure. A work counter, not a clock — this repo pins performance as work
/// done (`Ratchet/WallClockPerformancePinTests`).
///
/// The number is the point: the closure reaches `StreamingPreviewManager`, an
/// `@Observable`, and until 2026-08-25 the pin-to-bottom sort asked it TWICE PER
/// COMPARISON, i.e. `2 · N · log N` times per rebuild for a feed of N items, at
/// four rebuilds per model turn. It is now asked once per item.
nonisolated enum StreamQueryProbe {
    private static let _queries = Atomic<Int>(0)
    static func note() { _queries.wrappingAdd(1, ordering: .relaxed) }
    static func queries() -> Int { _queries.load(ordering: .relaxed) }
    static func reset() { _queries.store(0, ordering: .relaxed) }
}

/// Counts evaluations of `ActivityFeedBuilder.escalationCard(for:hasParkedAsk:ownedElsewhere:)`.
///
/// Until 2026-09-04 the gate was evaluated TWICE per step per `emitItems` call
/// — once for the bubble suppression in the first step loop and again for the
/// card emission in the second — and its first clause was a `contains(where:)`
/// over `toolCalls` proving ABSENCE, i.e. a full pass. The value now lives in
/// the per-step aux; the counter sits inside the function (CLAUDE.md #62) so a
/// re-added second call reads as `2`, not as "same output".
nonisolated enum EscalationCardProbe {
    private static let _evaluations = Atomic<Int>(0)
    static func noteEvaluated() { _evaluations.wrappingAdd(1, ordering: .relaxed) }
    static func evaluations() -> Int { _evaluations.load(ordering: .relaxed) }
    static func reset() { _evaluations.store(0, ordering: .relaxed) }
}

/// Work-bound seam for the implicit-stream-target scan: conversation messages
/// EXAMINED since the last reset.
///
/// The defect it pins is not a wrong answer but a wrong CADENCE — the scan used
/// to run once per rendered bubble instead of once per step per rebuild — so a
/// behavioural test cannot see it. Counter placed inside the scan, per
/// CLAUDE.md #62. Lives here since the scan was folded into `emitItems`' own
/// message walk; before that it sat beside the view's separate per-step resolver.
nonisolated enum ImplicitStreamTargetProbe {
    private static let _examined = Atomic<Int>(0)
    static func noteExamined() { _examined.wrappingAdd(1, ordering: .relaxed) }
    static func _testExamined() -> Int { _examined.load(ordering: .relaxed) }
    static func _testResetExamined() { _examined.store(0, ordering: .relaxed) }
}
#endif
