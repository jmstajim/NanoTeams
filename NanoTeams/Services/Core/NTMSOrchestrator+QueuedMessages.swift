import Foundation

/// `LLMStateDelegate.consumeQueuedSupervisorMessage` implementation.
///
/// Bridges the `QuickCaptureFormState` queue (owned by `QuickCaptureController`
/// in the UI layer) into the LLM execution pipeline. When a role's
/// `runOneLLMToolIteration` asks for queued input, this method **drains** every
/// eligible entry for that role (role-targeted FIFO, then untargeted FIFO),
/// finalizes attachments, and persists the batch into `step.llmConversation`.
///
/// The batch is grouped into runs of CONSECUTIVE same-`kind` entries, in queue order, and
/// each run is composed by its own rules — because the queue carries two different things
/// (`QueuedChatMessage.Kind`): a Supervisor speaking, and the app reporting that folder
/// state moved. A batch of one kind, which is every human path, produces exactly what it
/// always did.
///
/// Batching shape (what the LLM sees in the request input — ONE `.user` turn, since
/// `injectQueuedSupervisorMessage` appends the returned string as a single `ChatMessage`):
/// ```
/// Supervisor:
/// <speech 1 body>
/// <speech 2 body>
///
/// Event update while you are reviewing — new since this pass started:
/// - Task #35 "…" is waiting for a supervisor answer (answer_task_question).
/// ```
/// The `Supervisor:` line is the attribution marker for the LLM — a `role: .user` turn is
/// otherwise indistinguishable from tool results and memory blocks mixed into the same
/// `input` string. The activity feed strips it at render time via `LLMMessage.displayContent`.
///
/// The event run carries NO such marker, matching every other system notice (`retryNudge`,
/// `toolAcknowledgement`, `runtimeWarning` all ship as bare `.user` turns): the app is not
/// the Supervisor, and wearing that badge is what made the feed draw a crowned bubble the
/// human never typed. What separates it on a wire both providers flatten is the blank line
/// between runs plus its own opening header
/// (`MessageSourceContext.autovisorEventNoticeHeader`).
///
/// Feed side, one `LLMMessage` per run: `.supervisorMessage`/`sourceRole: .supervisor` for
/// speech, `.autovisorEvent`/`sourceRole: nil` for the notice — nil because every other
/// system notice is written unattributed, which is what makes the feed file the collapsed
/// row under the WORKING role instead of under a Supervisor who did not speak.
///
/// Separation-of-concerns: finalization + persistence belong here (not inline
/// in `LLMExecutionService`) so the service stays free of repository and
/// UI-singleton references and goes through the delegate only.
///
/// Atomicity contract — **read this before editing**:
/// 1. Peek + pop is synchronous and completes BEFORE any `await`. Main-actor
///    reentrancy means a concurrent parallel-role call could otherwise peek
///    the queue during our awaits and double-deliver the same entry.
/// 2. On attachment-finalize failure OR persistence failure, every popped
///    message is re-appended so the user's input is never silently lost.
///    `lastErrorMessage` surfaces the condition.
extension NTMSOrchestrator {

    func consumeQueuedSupervisorMessage(
        taskID: Int,
        roleID: String,
        stepID: String
    ) async -> String? {
        guard let formState = messageQueue.activeFormState else { return nil }

        // Collect ids in priority order. Tier 1: role-targeted (FIFO within tier).
        // Tier 2: untargeted (Team) — FIFO within tier. Both tiers drain into a
        // single combined LLM turn.
        let ids = prioritizedQueuedMessageIDs(in: formState.queuedMessages(for: taskID), roleID: roleID)
        guard !ids.isEmpty else { return nil }

        // ATOMIC RESERVE — pop every eligible entry synchronously before any
        // `await`, in one pass; the returned batch carries the collected id
        // sequence's tier order. (The per-id loop this replaces was
        // O(batch × queue) — and this path runs on every tool-loop iteration.)
        let popped = formState.popQueuedMessages(withIDs: ids, for: taskID)
        guard !popped.isEmpty else { return nil }

        // Finalize attachments for every popped message. On ANY failure: re-queue
        // ALL messages (preserving order) and surface the error so the user can
        // retry. A partial success would leak files / split the batch.
        guard let finalPathsByMessage = finalizeQueuedBatchAttachments(
            for: popped, taskID: taskID, formState: formState
        ) else { return nil }

        // Build each message's body (text + clips + optional inline embed +
        // finalized attachment paths), then join with a blank line between.
        let (bodies, allFailedFiles) = buildQueuedMessageBodies(
            for: popped, finalPathsByMessage: finalPathsByMessage
        )

        // Group into consecutive same-kind runs and compose each by its own rules. The
        // redelivery split lives inside: the FEED shows only what the user has not already
        // seen. A redelivery is a message that was delivered once, rendered once, and came
        // back only because the wire it rode was discarded (the planning-phase boundary keeps
        // just the task statement and the scratchpad). It still has to reach the model — the
        // implementation phase never saw it — but persisting a second bubble would show the
        // user their own message twice for something they typed once.
        //
        // Resolved per message rather than per batch: a redelivery can be drained together
        // with a genuinely new message, and the new one must still appear.
        let delivery = Self.composeQueuedDelivery(
            zip(popped, bodies).map { message, body in
                QueuedDeliveryEntry(
                    kind: message.kind,
                    body: body,
                    isRedelivery: message.isRedelivery,
                    authorLabel: message.authorLabel,
                    isFromAutomatedSupervisor: message.isFromAutomatedSupervisor
                )
            }
        )

        guard !delivery.displayTurns.isEmpty else {
            // Nothing new to show. Delivery is the return value below; there is no persistence to
            // guard, and no data to lose — the user has seen this text and the model already acted
            // on it once.
            return delivery.wirePrompt
        }

        // Persist one LLMMessage per run, in queue order, inside ONE mutation — the batch is
        // a single arrival and a partially-applied one would leave the feed inconsistent with
        // the turn the model just got. `LLMMessage.createdAt` defaults to
        // `MonotonicClock.shared.now()`, evaluated per construction, so the array is already
        // strictly increasing and the feed's sort keeps queue order.
        //
        // Use a captured flag (not `mutateTask`'s return value) — the closure may
        // short-circuit via its own `locateStepInLatestRun` guard while `mutateTask` still
        // returns `true` for a no-op (CLAUDE.md §7). On closure-guard failure, re-queue the
        // whole batch so no data is silently lost.
        //
        // `step.messages` is intentionally left alone — it has no UI consumer
        // and mid-iteration writes don't affect this run's `fullConversation`.
        let messages = delivery.displayTurns.map { turn in
            LLMMessage(
                role: .user,
                content: turn.content,
                sourceRole: turn.sourceRole,
                sourceContext: turn.sourceContext,
                authorLabel: turn.authorLabel,
                isFromAutomatedSupervisor: turn.isFromAutomatedSupervisor
            )
        }
        var didPersist = false
        await mutateTask(taskID: taskID) { task in
            guard let location = task.locateStepInLatestRun(stepID: stepID) else { return }
            task.runs[location.runIndex].steps[location.stepIndex].llmConversation
                .append(contentsOf: messages)
            task.runs[location.runIndex].steps[location.stepIndex].updatedAt = MonotonicClock.shared.now()
            didPersist = true
        }
        guard didPersist else {
            // Persist failure: the partial-embed degradation (if any) is moot
            // because nothing was actually delivered. Report ONLY the persistence
            // error — surfacing the info message first would get immediately
            // overwritten by the error banner anyway, and combining them would
            // confuse the user about what went wrong.
            requeueAll(popped, formState: formState, taskID: taskID)
            lastErrorMessage = "Queued message(s) could not be persisted — step \(stepID) is no longer in the latest run. \(popped.count) message(s) kept in queue."
            return nil
        }

        // Success path: surface partial-embed degradation (if any) as info. This
        // runs AFTER persistence so a subsequent error can't race and overwrite
        // it — the info is only accurate when the delivery actually happened.
        if !allFailedFiles.isEmpty {
            lastInfoMessage = "\(allFailedFiles.count) file(s) couldn't be embedded inline — attached as paths: \(allFailedFiles.joined(separator: ", "))."
        }

        return delivery.wirePrompt
    }

    private func prioritizedQueuedMessageIDs(
        in queue: [QuickCaptureFormState.QueuedChatMessage],
        roleID: String
    ) -> [UUID] {
        let targetedIDs = queue.compactMap { message -> UUID? in
            message.targetRoleID == roleID ? message.id : nil
        }
        let untargetedIDs = queue.compactMap { message -> UUID? in
            message.targetRoleID == nil ? message.id : nil
        }
        return targetedIDs + untargetedIDs
    }

    private func finalizeQueuedBatchAttachments(
        for popped: [QuickCaptureFormState.QueuedChatMessage],
        taskID: Int,
        formState: QuickCaptureFormState
    ) -> [[String]]? {
        var finalPathsByMessage: [[String]] = Array(repeating: [], count: popped.count)
        guard let workFolderRoot = workFolderURL else { return finalPathsByMessage }
        for (position, message) in popped.enumerated() where !message.attachments.isEmpty {
            do {
                finalPathsByMessage[position] = try repository.finalizeAttachments(
                    at: workFolderRoot,
                    taskID: taskID,
                    stagedEntries: message.attachments.map {
                        (path: $0.stagedRelativePath, isProjectReference: $0.isProjectReference)
                    }
                )
            } catch {
                requeueAll(popped, formState: formState, taskID: taskID)
                lastErrorMessage = "Failed to finalize queued attachments: \(error.localizedDescription). \(popped.count) message(s) kept in queue — retry after resolving."
                return nil
            }
        }
        return finalPathsByMessage
    }

    private func buildQueuedMessageBodies(
        for popped: [QuickCaptureFormState.QueuedChatMessage],
        finalPathsByMessage: [[String]]
    ) -> (bodies: [String], failedFiles: [String]) {
        var bodies: [String] = []
        var allFailedFiles: [String] = []
        for (position, message) in popped.enumerated() {
            let built = composeSingleQueuedMessageBody(
                message, finalPaths: finalPathsByMessage[position]
            )
            bodies.append(built.body)
            allFailedFiles.append(contentsOf: built.failedFiles)
        }
        return (bodies, allFailedFiles)
    }

    private func composeSingleQueuedMessageBody(
        _ message: QuickCaptureFormState.QueuedChatMessage,
        finalPaths: [String]
    ) -> (body: String, failedFiles: [String]) {
        // Trim ONLY trailing whitespace from the raw user text. Leading
        // whitespace may be intentional (e.g. indented code paste).
        var trimmedText = message.text
        while let last = trimmedText.last, last.isWhitespace {
            trimmedText.removeLast()
        }
        let built = AnswerTextBuilder.build(
            text: trimmedText,
            clips: message.clippedTexts,
            attachments: message.attachments,
            embedFiles: configuration.embedFilesInPrompt
        )
        var body = built.answer
        let nonEmbeddedPaths = zip(message.attachments, finalPaths).compactMap {
            (staged, finalPath) -> String? in
            built.embeddedAttachmentIDs.contains(staged.id) ? nil : finalPath
        }
        if !nonEmbeddedPaths.isEmpty {
            let pathList = nonEmbeddedPaths.map { "- \($0)" }.joined(separator: "\n")
            let section = "## Attached Files\n\(pathList)"
            body = body.isEmpty ? section : body + "\n\n" + section
        }
        return (body, built.failedFiles)
    }

    // MARK: - Composition

    /// One popped entry reduced to what composition needs.
    nonisolated struct QueuedDeliveryEntry: Equatable {
        let kind: QuickCaptureFormState.QueuedChatMessage.Kind
        /// The body AFTER attachment finalization, clip inlining and embedding.
        let body: String
        let isRedelivery: Bool
        let authorLabel: String?
        /// `QueuedChatMessage.isFromAutomatedSupervisor`: the Autovisor queued it, not the person.
        let isFromAutomatedSupervisor: Bool

        init(
            kind: QuickCaptureFormState.QueuedChatMessage.Kind,
            body: String,
            isRedelivery: Bool,
            authorLabel: String? = nil,
            isFromAutomatedSupervisor: Bool = false
        ) {
            self.kind = kind
            self.body = body
            self.isRedelivery = isRedelivery
            self.authorLabel = authorLabel
            self.isFromAutomatedSupervisor = isFromAutomatedSupervisor
        }
    }

    /// One turn to persist: a run of consecutive same-kind entries that has something the
    /// user has not already seen.
    nonisolated struct QueuedDeliveryTurn: Equatable {
        let content: String
        let sourceContext: MessageSourceContext
        let sourceRole: Role?
        let authorLabel: String?
        /// Who wrote a Supervisor turn (`LLMMessage.isFromAutomatedSupervisor`); `nil` on the
        /// app's notices, which are nobody's words.
        let isFromAutomatedSupervisor: Bool?

        init(
            content: String,
            sourceContext: MessageSourceContext,
            sourceRole: Role?,
            authorLabel: String? = nil,
            isFromAutomatedSupervisor: Bool? = nil
        ) {
            self.content = content
            self.sourceContext = sourceContext
            self.sourceRole = sourceRole
            self.authorLabel = authorLabel
            self.isFromAutomatedSupervisor = isFromAutomatedSupervisor
        }
    }

    nonisolated struct QueuedDelivery: Equatable {
        /// What the model gets — one string, because `injectQueuedSupervisorMessage` appends
        /// it as a single `ChatMessage`. Carries redeliveries too: the model may never have
        /// seen them.
        let wirePrompt: String
        /// What the feed gets — one per run with fresh content, in queue order. Empty when
        /// the whole batch is redelivery, which is the caller's signal to skip persistence.
        let displayTurns: [QueuedDeliveryTurn]
    }

    /// Splits a drained batch into consecutive same-kind runs and composes each.
    ///
    /// Consecutive rather than partitioned-by-kind on purpose: FIFO is the contract the
    /// whole queue is built on, and reordering a Supervisor's two sentences around an event
    /// notice that arrived between them would rewrite what the human said. A single-kind
    /// batch — every human path, and the Autovisor notice on its own — collapses to exactly
    /// one run, which is why the existing drain tests are the regression pin for this.
    ///
    /// Pure and `nonisolated`, same shape as `composeAutovisorEventNotice`: the interesting
    /// part is string composition, and it should be testable without standing up an
    /// orchestrator.
    nonisolated static func composeQueuedDelivery(
        _ entries: [QueuedDeliveryEntry]
    ) -> QueuedDelivery {
        var wireSections: [String] = []
        var displayTurns: [QueuedDeliveryTurn] = []

        var runStart = entries.startIndex
        while runStart < entries.endIndex {
            let kind = entries[runStart].kind
            var runEnd = runStart
            while runEnd < entries.endIndex, entries[runEnd].kind == kind { runEnd += 1 }
            let run = entries[runStart..<runEnd]
            runStart = runEnd
            let partitioned = partitionQueuedDeliveryRun(run)
            appendQueuedDeliveryRun(
                partitioned, kind: kind,
                wireSections: &wireSections, displayTurns: &displayTurns
            )
        }

        // A blank line between runs — the only separation a mixed batch gets, since the
        // notice carries no delimiters. Within a run the join stays "\n", byte-identical to
        // what a single-kind batch has always produced.
        return QueuedDelivery(
            wirePrompt: wireSections.joined(separator: "\n\n"),
            displayTurns: displayTurns
        )
    }

    private nonisolated struct PartitionedDeliveryRun {
        let allBodies: String
        let freshBodies: String
        let hasFresh: Bool
        let authorRuns: [(label: String?, automated: Bool, bodies: [String])]
    }

    private nonisolated static func partitionQueuedDeliveryRun(
        _ run: ArraySlice<QueuedDeliveryEntry>
    ) -> PartitionedDeliveryRun {
        var allParts: [String] = []
        var freshParts: [String] = []
        var hasFresh = false
        var authorRuns: [(label: String?, automated: Bool, bodies: [String])] = []
        for entry in run {
            allParts.append(entry.body)
            guard !entry.isRedelivery else { continue }
            freshParts.append(entry.body)
            if let last = authorRuns.indices.last,
               authorRuns[last].label == entry.authorLabel,
               authorRuns[last].automated == entry.isFromAutomatedSupervisor {
                authorRuns[last].bodies.append(entry.body)
            } else {
                authorRuns.append((entry.authorLabel, entry.isFromAutomatedSupervisor, [entry.body]))
            }
            hasFresh = true
        }
        return PartitionedDeliveryRun(
            allBodies: allParts.joined(separator: "\n"),
            freshBodies: freshParts.joined(separator: "\n"),
            hasFresh: hasFresh,
            authorRuns: authorRuns
        )
    }

    private nonisolated static func appendQueuedDeliveryRun(
        _ partitioned: PartitionedDeliveryRun,
        kind: QuickCaptureFormState.QueuedChatMessage.Kind,
        wireSections: inout [String],
        displayTurns: inout [QueuedDeliveryTurn]
    ) {
        switch kind {
        case .supervisorSpeech:
            let prefix = MessageSourceContext.supervisorMessagePrefix
            wireSections.append(prefix + partitioned.allBodies)
            for authorRun in partitioned.authorRuns {
                displayTurns.append(QueuedDeliveryTurn(
                    content: prefix + authorRun.bodies.joined(separator: "\n"),
                    sourceContext: .supervisorMessage,
                    sourceRole: .supervisor,
                    authorLabel: authorRun.label,
                    isFromAutomatedSupervisor: authorRun.automated
                ))
            }
        case .autovisorEventNotice:
            wireSections.append(partitioned.allBodies)
            if partitioned.hasFresh {
                displayTurns.append(QueuedDeliveryTurn(
                    content: partitioned.freshBodies,
                    sourceContext: .autovisorEvent,
                    sourceRole: nil
                ))
            }
        }
    }

    /// Re-inserts a batch of popped messages at the **head** of the queue,
    /// preserving their internal FIFO order. Using insert-at-head (not append)
    /// matters under concurrent arrivals: if the user queues another message
    /// while this consumption is `await`-ing finalization or persistence, and
    /// the operation then fails, appending would push the original messages
    /// BEHIND the newcomer — inverting FIFO. Prepending restores the exact
    /// head-of-queue position the batch held before the pop.
    private func requeueAll(
        _ messages: [QuickCaptureFormState.QueuedChatMessage],
        formState: QuickCaptureFormState,
        taskID: Int
    ) {
        formState.prependQueuedMessages(messages, for: taskID)
    }

    /// `LLMStateDelegate.notifyQueuedMessageBackstop` witness — bridges the
    /// step-mutation side of the LLM pipeline to the queued-message backstop
    /// owned by `SupervisorMessageQueueService` (`messageQueue`).
    ///
    /// `taskID` is unused for now — `tryFlushQueuedMessages` iterates every
    /// task with a non-empty queue regardless of the trigger source. The
    /// parameter is kept on the protocol for symmetry with other taskID-keyed
    /// hooks and to keep future per-task scoping low-friction. If
    /// `tryFlushQueuedMessages` ever gains a scoped overload, this witness must
    /// be updated to forward the taskID, or the parameter dropped from the
    /// protocol — leaving it silently unused at the bridge point would mask the
    /// intended scope.
    // periphery:ignore - protocol conformance (LLMStateDelegate)
    func notifyQueuedMessageBackstop(taskID _: Int) {
        messageQueue.tryFlushQueuedMessages()
    }

    /// `LLMStateDelegate.requeueSupervisorMessageAtHead` witness — the planning-phase boundary's
    /// undo for a message it is about to discard.
    ///
    /// Rebuilt rather than restored: the pipeline hands the LLM a composed prompt (attachments
    /// finalized, clips inlined) and does not keep the original `QueuedChatMessage`, so what comes
    /// back is the text. Attachments were finalized on first delivery and their paths are already
    /// inside that text, so nothing is lost by re-queueing without them — and re-staging them
    /// would duplicate files on disk.
    ///
    /// `targetRoleID` is set so the redelivery goes to the same role rather than to whichever role
    /// asks first: this message was already routed once, and re-routing it on the way back would
    /// silently change who the human was talking to.
    ///
    /// `kind` takes its `.supervisorSpeech` default, and cannot be anything else: the caller
    /// finds re-queueable turns with `PlanningPhasePolicy.discardedSupervisorMessages`, which
    /// matches on the `Supervisor:` prefix — so an `.autovisorEvent` run, which ships unmarked,
    /// is never handed back here. That is a boundary the Autovisor structurally cannot reach
    /// anyway (`PlanningPhasePolicy.isEligible` carries `!isAutovisor`), and a still-standing
    /// condition re-notifies on the next fresh-pass wake regardless.
    // periphery:ignore - protocol conformance (LLMStateDelegate)
    func requeueSupervisorMessageAtHead(taskID: Int, roleID: String, text: String) {
        guard let formState = messageQueue.activeFormState,
              let message = QuickCaptureFormState.QueuedChatMessage(
                  text: text, attachments: [], clippedTexts: [], targetRoleID: roleID,
                  isRedelivery: true)
        else { return }
        formState.prependQueuedMessages([message], for: taskID)
    }
}
