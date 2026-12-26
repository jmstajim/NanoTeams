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
    /// Bundled inputs shared by `buildTimelineItems` and `buildTimeline`.
    nonisolated struct TimelineInput {
        var steps: [StepExecution]
        var run: Run?
        var teamRoles: [TeamRoleDefinition] = []
        var activeTaskID: Int = 0
        var descendantTasks: [DescendantTask] = []
        var supervisorBrief: String? = nil
        var supervisorBriefDate: Date? = nil
        var supervisorTask: String? = nil
        var supervisorClippedTexts: [String] = []
        var supervisorAttachmentPaths: [String] = []
        var supervisorProjectFolderURL: URL? = nil
        var supervisorAuthorLabel: String? = nil
        var stepArtifactContentCache: [String: Set<String>]
        var debugModeEnabled: Bool
        var activeQuestions: [SupervisorQuestionInbox.PendingQuestion] = []
        var activeQuestionsRenderedElsewhere: Bool = true
    }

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
            input: TimelineInput(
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
                activeQuestionsRenderedElsewhere: activeQuestionsRenderedElsewhere
            ),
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
        input: TimelineInput,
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
        let suppressedMessageIDs: Set<UUID> = Set(input.activeQuestions.compactMap { question -> UUID? in
            guard let paired = question.paired, paired.isFullyRenderedByQuestionCard else { return nil }
            return paired.id
        })

        // Active task: emit items as before, stamped with activeTaskID.
        emitItems(
            into: &items,
            implicitStreamTargets: &implicitStreamTargets,
            steps: input.steps,
            run: input.run,
            teamRoles: input.teamRoles,
            originTaskID: input.activeTaskID,
            stepArtifactContentCache: input.stepArtifactContentCache,
            debugModeEnabled: input.debugModeEnabled,
            suppressedMessageIDs: suppressedMessageIDs,
            activeQuestionsRenderedElsewhere: input.activeQuestionsRenderedElsewhere,
            askIndex: askIndex,
            escalationThinking: escalationThinking,
            isStreaming: isStreaming
        )

        // Descendants: same emission logic, stamped per descendant's task ID.
        // Each descendant's `run` contributes its meetings, change requests,
        // and supervisor-input notifications; the builder does NOT emit the
        // descendant's supervisor-task brief (would visually duplicate the
        // parent's `delegate_to_team` tool-call card).
        for descendant in input.descendantTasks {
            emitItems(
                into: &items,
                implicitStreamTargets: &implicitStreamTargets,
                steps: descendant.run.steps,
                run: descendant.run,
                teamRoles: descendant.teamRoles,
                originTaskID: descendant.task.id,
                stepArtifactContentCache: input.stepArtifactContentCache,
                debugModeEnabled: input.debugModeEnabled,
                suppressedMessageIDs: suppressedMessageIDs,
                activeQuestionsRenderedElsewhere: input.activeQuestionsRenderedElsewhere,
                askIndex: askIndex,
                escalationThinking: escalationThinking,
                isStreaming: isStreaming
            )
        }

        // Supervisor task (always first — task.createdAt predates any step execution).
        // Only emitted for the ACTIVE task; descendants don't get their own card.
        appendSupervisorTaskIfPresent(
            brief: input.supervisorBrief,
            date: input.supervisorBriefDate,
            supervisorTask: input.supervisorTask,
            clippedTexts: input.supervisorClippedTexts,
            attachmentPaths: input.supervisorAttachmentPaths,
            workFolderURL: input.supervisorProjectFolderURL,
            activeTaskID: input.activeTaskID,
            authorLabel: input.supervisorAuthorLabel,
            into: &items
        )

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
            $0.isStreamingItem(isStreaming: isStreaming) && $0.originTaskID == input.activeTaskID
        })
        .sorted { lhs, rhs in
            if lhs.1 != rhs.1 { return !lhs.1 }
            return lhs.0.createdAt < rhs.0.createdAt
        }
        .map(\.0)

        // Index descendants by task ID for boundary annotation lookups.
        var descendantsByID: [Int: DescendantTask] = [:]
        for descendant in input.descendantTasks { descendantsByID[descendant.task.id] = descendant }
        return TimelineBuild(
            items: annotate(sorted, activeTaskID: input.activeTaskID, descendantsByID: descendantsByID),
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
        var auxEntries: [StepFeedAux] = []
        auxEntries.reserveCapacity(steps.count)

        for step in steps {
            let aux = emitStepItems(
                for: step,
                into: &items,
                implicitStreamTargets: &implicitStreamTargets,
                originTaskID: originTaskID,
                stepArtifactContentCache: stepArtifactContentCache,
                debugModeEnabled: debugModeEnabled,
                suppressedMessageIDs: suppressedMessageIDs,
                activeQuestionsRenderedElsewhere: activeQuestionsRenderedElsewhere,
                askIndex: askIndex,
                isStreaming: isStreaming
            )
            auxEntries.append(aux)
        }

        emitRunOverlays(
            run: run,
            teamRoles: teamRoles,
            originTaskID: originTaskID,
            into: &items
        )

        for (stepIndex, step) in steps.enumerated() {
            emitStepNotifications(
                for: step,
                aux: auxEntries[stepIndex],
                originTaskID: originTaskID,
                into: &items,
                escalationThinking: escalationThinking
            )
        }
    }

    private static func emitStepItems(
        for step: StepExecution,
        into items: inout [TeamActivityTimelineItem],
        implicitStreamTargets: inout Set<UUID>,
        originTaskID: Int,
        stepArtifactContentCache: [String: Set<String>],
        debugModeEnabled: Bool,
        suppressedMessageIDs: Set<UUID>,
        activeQuestionsRenderedElsewhere: Bool,
        askIndex: (Int, StepExecution) -> AskCallIndex,
        isStreaming: (UUID) -> Bool
    ) -> StepFeedAux {
        let role = step.role
        let artifactContents: Set<String> = debugModeEnabled ? [] : (stepArtifactContentCache[step.id] ?? [])
        let asks = askIndex(originTaskID, step)
        let parkedAsks = asks.parkedPositions(in: step.toolCalls)
        let questionOwnedElsewhere = activeQuestionsRenderedElsewhere && step.hasActiveSupervisorInput
        let card = Self.escalationCard(
            for: step, hasParkedAsk: !parkedAsks.isEmpty, ownedElsewhere: questionOwnedElsewhere)
        let pendingRevisionRaw = step.revisionComment.map(MessageSourceContext.rawFeedback)

        let walkResult = emitConversationMessages(
            for: step,
            parkedAsks: parkedAsks,
            cardOwnedAnswerID: card?.answerMessage?.id,
            artifactContents: artifactContents,
            debugModeEnabled: debugModeEnabled,
            suppressedMessageIDs: suppressedMessageIDs,
            pendingRevisionRaw: pendingRevisionRaw,
            originTaskID: originTaskID,
            into: &items,
            isStreaming: isStreaming
        )
        mergeIdleParkPathsIfNeeded(
            for: step,
            lastUtteranceItemIndex: walkResult.lastUtteranceItemIndex,
            into: &items
        )
        if let latestID = walkResult.latestVisibleID {
            implicitStreamTargets.insert(latestID)
        }
        appendPendingRevisionFeedbackIfNeeded(
            for: step,
            pendingRevisionRaw: pendingRevisionRaw,
            hasRecordedPendingRevisionFeedback: walkResult.hasRecordedPendingRevisionFeedback,
            originTaskID: originTaskID,
            into: &items
        )
        for call in step.toolCalls {
            items.append(.toolCall(call: call, role: role, stepID: step.id, originTaskID: originTaskID))
        }
        for artifact in step.artifacts {
            items.append(.artifact(artifact: artifact, role: role, stepID: step.id, originTaskID: originTaskID))
        }
        return StepFeedAux(
            parkedAsks: parkedAsks,
            answerIndices: walkResult.answerIndices,
            card: card,
            ownedElsewhere: questionOwnedElsewhere
        )
    }

    private struct ConversationWalkResult {
        var answerIndices: [Int] = []
        var latestVisibleID: UUID?
        var hasRecordedPendingRevisionFeedback = false
        var lastUtteranceItemIndex: Int?
    }

    private static func emitConversationMessages(
        for step: StepExecution,
        parkedAsks: [Int],
        cardOwnedAnswerID: UUID?,
        artifactContents: Set<String>,
        debugModeEnabled: Bool,
        suppressedMessageIDs: Set<UUID>,
        pendingRevisionRaw: String?,
        originTaskID: Int,
        into items: inout [TeamActivityTimelineItem],
        isStreaming: (UUID) -> Bool
    ) -> ConversationWalkResult {
        var result = ConversationWalkResult()
        let trackImplicitTarget = step.status == .running
        var latestVisible: LLMMessage?

        for (position, message) in step.llmConversation.enumerated() {
            if isPendingRevisionFeedback(message, pendingRevisionRaw: pendingRevisionRaw) {
                result.hasRecordedPendingRevisionFeedback = true
            }
            let isPairedAnswer = pairSupervisorAnswer(
                message,
                position: position,
                parkedAsks: parkedAsks,
                toolCalls: step.toolCalls,
                answerIndices: &result.answerIndices
            )
            guard message.role != .tool,
                  message.role != .system || message.sourceContext == .personNotice
            else { continue }
            if trackImplicitTarget {
                latestVisible = pickLatestVisible(message, current: latestVisible)
            }
            let isActivelyStreaming = isStreaming(message.id)
            if shouldSkipVisibleMessage(
                message,
                isPairedAnswer: isPairedAnswer,
                cardOwnedAnswerID: cardOwnedAnswerID,
                artifactContents: artifactContents,
                debugModeEnabled: debugModeEnabled,
                suppressedMessageIDs: suppressedMessageIDs,
                isActivelyStreaming: isActivelyStreaming
            ) {
                continue
            }
            let isSupervisorUtterance = message.sourceContext?.rendersAsSupervisorUtterance == true
            let displayRole = message.sourceRole ?? (isSupervisorUtterance ? .supervisor : step.role)
            if isSupervisorUtterance {
                result.lastUtteranceItemIndex = items.count
            }
            items.append(.llmMessage(message: message, role: displayRole, stepID: step.id, originTaskID: originTaskID))
        }
        result.latestVisibleID = latestVisible?.id
        return result
    }

    private static func isPendingRevisionFeedback(_ message: LLMMessage, pendingRevisionRaw: String?) -> Bool {
        guard let pendingRevisionRaw else { return false }
        return message.sourceContext == .supervisorFeedback && message.displayContent == pendingRevisionRaw
    }

    private static func pairSupervisorAnswer(
        _ message: LLMMessage,
        position: Int,
        parkedAsks: [Int],
        toolCalls: [StepToolCall],
        answerIndices: inout [Int]
    ) -> Bool {
        guard message.sourceContext?.resolvesSupervisorAsk == true,
              answerIndices.count < parkedAsks.count,
              message.createdAt > toolCalls[parkedAsks[answerIndices.count]].createdAt
        else { return false }
        answerIndices.append(position)
        return true
    }

    private static func pickLatestVisible(_ candidate: LLMMessage, current: LLMMessage?) -> LLMMessage {
        #if DEBUG
        ImplicitStreamTargetProbe.noteExamined()
        #endif
        guard let current else { return candidate }
        return candidate.createdAt > current.createdAt ? candidate : current
    }

    private static func shouldSkipVisibleMessage(
        _ message: LLMMessage,
        isPairedAnswer: Bool,
        cardOwnedAnswerID: UUID?,
        artifactContents: Set<String>,
        debugModeEnabled: Bool,
        suppressedMessageIDs: Set<UUID>,
        isActivelyStreaming: Bool
    ) -> Bool {
        let hasThinking = hasNonEmptyThinking(message)
        if isEmptyVisibleMessage(message, hasThinking: hasThinking, isActivelyStreaming: isActivelyStreaming) {
            return true
        }
        if isHiddenUserMessage(message, debugModeEnabled: debugModeEnabled, isPairedAnswer: isPairedAnswer, cardOwnedAnswerID: cardOwnedAnswerID) {
            return true
        }
        if isHiddenArtifactEcho(message, artifactContents: artifactContents, debugModeEnabled: debugModeEnabled, hasThinking: hasThinking) {
            return true
        }
        guard !isActivelyStreaming else { return false }
        return shouldSuppressEmptySupervisorMessage(message) || suppressedMessageIDs.contains(message.id)
    }

    private static func hasNonEmptyThinking(_ message: LLMMessage) -> Bool {
        message.thinking.map { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? false
    }

    private static func isEmptyVisibleMessage(_ message: LLMMessage, hasThinking: Bool, isActivelyStreaming: Bool) -> Bool {
        message.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !hasThinking && !isActivelyStreaming
    }

    private static func isHiddenArtifactEcho(
        _ message: LLMMessage,
        artifactContents: Set<String>,
        debugModeEnabled: Bool,
        hasThinking: Bool
    ) -> Bool {
        !debugModeEnabled && !hasThinking && !message.content.isEmpty && artifactContents.contains(message.content)
    }

    private static func isHiddenUserMessage(
        _ message: LLMMessage,
        debugModeEnabled: Bool,
        isPairedAnswer: Bool,
        cardOwnedAnswerID: UUID?
    ) -> Bool {
        guard !debugModeEnabled && message.role == .user else { return false }
        if message.sourceRole == nil && message.sourceContext == nil { return true }
        return message.sourceContext == .supervisorAnswer && (isPairedAnswer || message.id == cardOwnedAnswerID)
    }

    private static func mergeIdleParkPathsIfNeeded(
        for step: StepExecution,
        lastUtteranceItemIndex: Int?,
        into items: inout [TeamActivityTimelineItem]
    ) {
        guard let index = lastUtteranceItemIndex,
              !step.needsSupervisorInput,
              !step.supervisorAnswerAttachmentPaths.isEmpty,
              step.supervisorQuestion?.trimmingCharacters(in: .whitespacesAndNewlines)
              == AutovisorConstants.idleParkQuestion
        else { return }
        items[index] = Self.mergingIdleParkAttachmentPaths(
            into: items[index],
            structuredPaths: step.supervisorAnswerAttachmentPaths
        )
    }

    private static func appendPendingRevisionFeedbackIfNeeded(
        for step: StepExecution,
        pendingRevisionRaw: String?,
        hasRecordedPendingRevisionFeedback: Bool,
        originTaskID: Int,
        into items: inout [TeamActivityTimelineItem]
    ) {
        let pendingRevisionAuthor = step.revisionCommentAuthor?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let signedPendingRevision = pendingRevisionAuthor?.isEmpty == false
        guard let pendingRevisionRaw,
              !pendingRevisionRaw.isEmpty,
              signedPendingRevision || step.revisionCommentIsFromAutomatedSupervisor == true,
              !hasRecordedPendingRevisionFeedback
        else { return }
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

    private static func emitRunOverlays(
        run: Run?,
        teamRoles: [TeamRoleDefinition],
        originTaskID: Int,
        into items: inout [TeamActivityTimelineItem]
    ) {
        for meeting in run?.meetings ?? [] {
            for message in meeting.messages {
                items.append(.meetingMessage(message: message, meetingTopic: meeting.topic, originTaskID: originTaskID))
            }
        }
        for cr in run?.changeRequests ?? [] {
            let targetName = teamRoles.roleName(for: cr.targetRoleID)
            items.append(.changeRequest(request: cr, targetRoleName: targetName, originTaskID: originTaskID))
        }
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
    }

    private static func emitStepNotifications(
        for step: StepExecution,
        aux: StepFeedAux,
        originTaskID: Int,
        into items: inout [TeamActivityTimelineItem],
        escalationThinking: (TaskStepKey, UUID, () -> String?) -> String?
    ) {
        var thinkingResolver: ThinkingResolver?
        for (index, position) in aux.parkedAsks.enumerated() {
            emitParkedAskNotification(
                step: step,
                aux: aux,
                index: index,
                position: position,
                originTaskID: originTaskID,
                thinkingResolver: &thinkingResolver,
                into: &items
            )
        }
        if let card = aux.card {
            emitEscalationCardNotification(
                step: step,
                card: card,
                originTaskID: originTaskID,
                into: &items,
                escalationThinking: escalationThinking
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

    private static func emitParkedAskNotification(
        step: StepExecution,
        aux: StepFeedAux,
        index: Int,
        position: Int,
        originTaskID: Int,
        thinkingResolver: inout ThinkingResolver?,
        into items: inout [TeamActivityTimelineItem]
    ) {
        let call = step.toolCalls[position]
        assert(call.isSupervisorAsk && !call.isRefusedAsk,
               "AskCallIndex describes a different array — a `toolCalls` writer broke the closed set")
        let isLast = index == aux.parkedAsks.count - 1
        if isLast && aux.ownedElsewhere { return }
        if index < aux.answerIndices.count,
           step.llmConversation[aux.answerIndices[index]].sourceContext == .questionnaireRequest
        {
            return
        }
        let question = resolveParkedAskQuestion(call: call, step: step, isLast: isLast)
        let resolvedAnswer = resolveParkedAskAnswer(
            step: step,
            answerIndex: index < aux.answerIndices.count ? aux.answerIndices[index] : nil,
            isLast: isLast,
            fallbackTimestamp: call.createdAt
        )
        if thinkingResolver == nil {
            thinkingResolver = ThinkingResolver(conversation: step.llmConversation)
        }
        let thinking = thinkingResolver?.thinking(atOrBefore: call.createdAt)
        let answeredInquiry = isLast
            ? step.supervisorInquiry.map { AnsweredInquiry(inquiry: $0, answer: step.supervisorInquiryAnswer) }
            : nil
        appendSupervisorInputNotification(
            into: &items,
            step: step,
            rawAnswer: resolvedAnswer.rawAnswer,
            question: question,
            toolCallID: call.id,
            thinking: thinking,
            timestamp: resolvedAnswer.timestamp,
            mergeStructuredAttachmentPaths: isLast,
            answeredInquiry: answeredInquiry,
            answerAuthor: resolvedAnswer.answerAuthor,
            wasAutoAnswered: resolvedAnswer.wasAutoAnswered,
            originTaskID: originTaskID
        )
    }

    private static func resolveParkedAskQuestion(call: StepToolCall, step: StepExecution, isLast: Bool) -> String {
        if let parsed = call.parsedSupervisorQuestion { return parsed }
        if isLast {
            return step.supervisorQuestion
                .flatMap { StepToolCall.parseSupervisorQuestion(from: $0) }
                ?? step.supervisorQuestion ?? "?"
        }
        return "?"
    }

    private static func resolveParkedAskAnswer(
        step: StepExecution,
        answerIndex: Int?,
        isLast: Bool,
        fallbackTimestamp: Date
    ) -> (rawAnswer: String?, answerAuthor: String?, wasAutoAnswered: Bool, timestamp: Date) {
        if let answerIndex {
            let answerTurn = step.llmConversation[answerIndex]
            let content = answerTurn.content
            let prefix = MessageSourceContext.supervisorAnswerPrefix
            let rawAnswer = content.hasPrefix(prefix)
                ? String(content.dropFirst(prefix.count))
                : content
            let answerAuthor = answerTurn.authorLabel ?? (isLast ? step.supervisorAnswerAuthor : nil)
            return (rawAnswer, answerAuthor, step.supervisorTurnWasAutomated(answerTurn), answerTurn.createdAt)
        }
        if isLast {
            return (step.supervisorAnswer, step.supervisorAnswerAuthor, step.supervisorAnswerWasAuto, fallbackTimestamp)
        }
        return ("(answered)", nil, step.supervisorAnswerWasAuto, fallbackTimestamp)
    }

    private static func emitEscalationCardNotification(
        step: StepExecution,
        card: EscalationCard,
        originTaskID: Int,
        into items: inout [TeamActivityTimelineItem],
        escalationThinking: (TaskStepKey, UUID, () -> String?) -> String?
    ) {
        let answerMessage = card.answerMessage
        let anchor = answerMessage?.createdAt ?? step.updatedAt
        let thinking: String?
        if let answerMessage {
            thinking = escalationThinking(
                TaskStepKey(taskID: originTaskID, stepID: step.id), answerMessage.id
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
            toolCallID: answerMessage?.id ?? UUID(),
            thinking: thinking,
            timestamp: anchor,
            mergeStructuredAttachmentPaths: true,
            answerAuthor: answerMessage?.authorLabel ?? step.supervisorAnswerAuthor,
            wasAutoAnswered: answerMessage.map(step.supervisorTurnWasAutomated) ?? step.supervisorAnswerWasAuto,
            originTaskID: originTaskID
        )
    }

    /// Preserves structured `step.supervisorAnswerAttachmentPaths` on a legacy pre-upgrade
    /// idle-park `.supervisorAnswer` bubble that was persisted with text + attachments before
    /// `StepMessagingService` started embedding `effectiveSupervisorAnswer` inline (when
    /// `escalationCard` previously merged those paths while running).
    private static func mergingIdleParkAttachmentPaths(
        into item: TeamActivityTimelineItem,
        structuredPaths: [String]
    ) -> TeamActivityTimelineItem {
        guard case let .llmMessage(message, role, stepID, originTaskID) = item,
              message.sourceContext == .supervisorAnswer,
              !structuredPaths.isEmpty
        else { return item }
        let stripped = stripAttachedFiles(from: message.displayContent)
        let existing = Set(stripped.paths)
        var missingLines: [String] = []
        for path in structuredPaths where !existing.contains(path) {
            missingLines.append("- \(path)")
        }
        guard !missingLines.isEmpty else { return item }
        var updated = message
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
        for (index, byte) in stepID.utf8.prefix(16).enumerated() {
            bytes[index] = byte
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
    private static func appendSupervisorTaskIfPresent(
        brief: String?,
        date: Date?,
        supervisorTask: String?,
        clippedTexts: [String],
        attachmentPaths: [String],
        workFolderURL: URL?,
        activeTaskID: Int,
        authorLabel: String?,
        into items: inout [TeamActivityTimelineItem]
    ) {
        guard let brief,
              !brief.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let date
        else { return }
        let rawTask = supervisorTask ?? brief
        let stripped = stripAttachedFiles(from: rawTask)
        let trimmedAuthor = authorLabel?.trimmingCharacters(in: .whitespacesAndNewlines)
        items.append(.supervisorTask(
            brief: brief,
            taskCreatedAt: date,
            supervisorTask: stripped.text ?? rawTask,
            clippedTexts: clippedTexts.isEmpty ? stripped.clippedTexts : clippedTexts,
            attachmentPaths: attachmentPaths.isEmpty ? stripped.paths : attachmentPaths,
            workFolderURL: workFolderURL,
            originTaskID: activeTaskID,
            authorLabel: (trimmedAuthor?.isEmpty == false) ? trimmedAuthor : nil
        ))
    }

    private static func annotate(
        _ items: [TeamActivityTimelineItem],
        activeTaskID: Int,
        descendantsByID: [Int: DescendantTask]
    ) -> [TaggedItem] {
        var tagged: [TaggedItem] = []
        tagged.reserveCapacity(items.count)
        var previous = AnnotationCursor()
        for item in items {
            let currentRoleID = item.roleID
            let currentOriginTaskID = item.originTaskID
            let currentAuthor = Self.headerAuthor(of: item)
            let showHeader = shouldShowHeader(
                isEmpty: tagged.isEmpty,
                currentRoleID: currentRoleID,
                currentOriginTaskID: currentOriginTaskID,
                currentAuthor: currentAuthor,
                previous: previous
            )
            let boundary = makeBoundary(
                previousOriginTaskID: previous.originTaskID,
                currentOriginTaskID: currentOriginTaskID,
                activeTaskID: activeTaskID,
                descendantsByID: descendantsByID
            )
            let continues = !showHeader
                && boundary == nil
                && Self.continuesTurn(item: item, previous: previous.item)
            tagged.append(TaggedItem(
                item: item,
                showSectionHeader: showHeader,
                boundary: boundary,
                continuesTurn: continues
            ))
            previous = AnnotationCursor(
                roleID: currentRoleID,
                originTaskID: currentOriginTaskID,
                author: currentAuthor,
                hadRoleID: currentRoleID != nil,
                item: item
            )
        }
        return tagged
    }

    private struct AnnotationCursor {
        var roleID: String? = nil
        var originTaskID: Int? = nil
        var author: String? = nil
        var hadRoleID = false
        var item: TeamActivityTimelineItem? = nil
    }

    private static func shouldShowHeader(
        isEmpty: Bool,
        currentRoleID: String?,
        currentOriginTaskID: Int,
        currentAuthor: String?,
        previous: AnnotationCursor
    ) -> Bool {
        isEmpty
            || currentRoleID == nil
            || !previous.hadRoleID
            || previous.roleID != currentRoleID
            || previous.originTaskID != currentOriginTaskID
            || previous.author != currentAuthor
    }

    private static func makeBoundary(
        previousOriginTaskID: Int?,
        currentOriginTaskID: Int,
        activeTaskID: Int,
        descendantsByID: [Int: DescendantTask]
    ) -> TeamBoundary? {
        guard let previousID = previousOriginTaskID, previousID != currentOriginTaskID else { return nil }
        if currentOriginTaskID == activeTaskID {
            let leaving = descendantsByID[previousID]
            return TeamBoundary(
                direction: .backToParent,
                teamName: leaving?.teamName ?? "parent team",
                delegatedFromRoleName: leaving?.delegatedFromRoleName,
                delegationDepth: leaving?.delegationDepth ?? 0
            )
        }
        let entered = descendantsByID[currentOriginTaskID]
        return TeamBoundary(
            direction: .intoChild,
            teamName: entered?.teamName ?? "Delegated Team",
            delegatedFromRoleName: entered?.delegatedFromRoleName,
            delegationDepth: entered?.delegationDepth ?? 0
        )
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
