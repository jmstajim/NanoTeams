import Foundation

/// Extension for conversation state management between tool loop iterations:
/// queued Supervisor message injection, loop detection warnings, and Supervisor
/// auto-answer during tool loops.
extension LLMExecutionService {

    // MARK: - Queued Supervisor Message Injection

    /// Consumes the next queued Supervisor message targeted at this role (or the
    /// untargeted Team queue) and appends it to `conversationMessages` as a user
    /// turn for this iteration's LLM request.
    ///
    /// The delegate performs attachment finalization AND persists the matching
    /// `LLMMessage` to `step.llmConversation` atomically — we must NOT also call
    /// `appendLLMMessage` here (double-append).
    ///
    /// Returns whether a turn was actually appended. That answer is the ONLY in-band
    /// signal the iteration has that information reached the model without a tool call
    /// of its own producing it, and `ToolCallLoopDetector` needs it: `nil` from the
    /// delegate is ambiguous by construction (no form state / nothing queued / finalize
    /// or persist failure), so the caller cannot re-derive it. Not `@discardableResult`
    /// — every caller must decide what the arrival means.
    func injectQueuedSupervisorMessage(
        stepID: String,
        taskID: Int,
        roleID: String,
        conversationMessages: inout [ChatMessage]
    ) async -> Bool {
        guard let delegate else { return false }
        guard let content = await delegate.consumeQueuedSupervisorMessage(
            taskID: taskID, roleID: roleID, stepID: stepID
        ) else { return false }
        let wireContent = isAutovisorStep(stepID: stepID, taskID: taskID)
            ? AutovisorClockContext.prepending(to: content)
            : content
        conversationMessages.append(ChatMessage(role: .user, content: wireContent))
        return true
    }

    // MARK: - Loop Detection

    /// Checks for looping patterns and injects a warning message if detected —
    /// at most ONCE per distinct condition per step.
    ///
    /// The gate is the whole point. `detectLoopPattern` is stateless and reads the tail of
    /// the tracker, so a condition it reports stays true for as long as the model keeps
    /// behaving that way; with `maxToolIterations = 0` (unbounded) and a read loop counting
    /// as a PRODUCTIVE turn — so no escalation ceiling advances — this appended the same
    /// sentence to `conversationMessages` and to `step.llmConversation` on every iteration,
    /// forever, on a transport that resends the whole array each time. Neither request
    /// builder dedupes: Ollama MERGES consecutive user turns and LM Studio flattens them,
    /// so every copy is paid for in full.
    ///
    /// The signature excludes the repeat COUNT, or the growing count would make each
    /// iteration's message a new string and defeat the gate. Accepted trade-off: a role that
    /// ignores the warning is not told twice. That is the right side to err on — repeating a
    /// directive the model already declined is what burned the budget, and the condition is
    /// still visible to the Supervisor in the feed.
    func checkAndInjectLoopWarning(
        stepID: String,
        taskID: Int,
        tracker: ToolCallTracker,
        allowedToolNames: Set<String>,
        conversationMessages: inout [ChatMessage],
        mode: ToolCallingMode? = nil
    ) async {
        let calls = tracker.recentCalls(limit: ToolCallLoopDetector.windowSize)
        guard let loopDetection = ToolCallLoopDetector.detectLoopPattern(in: calls) else { return }

        let stepKey = TaskStepKey(taskID: taskID, stepID: stepID)
        // The epoch of the DETECTED RUN, not the tracker's current one: an arrival that has
        // not yet reached a single visible call must not re-arm this gate (see
        // `epochOfTrailingRun`).
        let signature = Self.loopWarningSignature(
            loopDetection, epoch: ToolCallLoopDetector.epochOfTrailingRun(in: calls))
        guard executionStates[stepKey]?.warnedLoopSignatures.contains(signature) != true else { return }
        executionStates[stepKey]?.warnedLoopSignatures.insert(signature)

        let resolvedMode = mode
            ?? delegate?.loadedTask(taskID)?.runs.last?.steps.first(where: { $0.id == stepID })?.replayToolCallingMode
            ?? .promptTaught
        let warningMessage = Self.loopWarningMessage(
            loopDetection: loopDetection, allowedToolNames: allowedToolNames, mode: resolvedMode
        )
        Self.appendLoopWarningToWire(warningMessage, conversationMessages: &conversationMessages)
        // Persist with the SAME role that went over the wire. A `.system` copy
        // (the pre-fix behavior) put a mid-conversation system message into
        // every stateless rebuild (HTTP 400 fallback, resume, revision) —
        // violating the one-system-message chain structure.
        //
        // `.retryNudge` for the same reason every nudge in `+StepFlowControl` carries it:
        // `ActivityFeedBuilder` drops a `.user` turn with no `sourceRole` AND no
        // `sourceContext`, so without it the Supervisor watched a role read the same files
        // forever with nothing on screen saying the app had noticed.
        await appendLLMMessage(
            stepID: stepID, taskID: taskID, role: .user, content: warningMessage,
            sourceContext: .retryNudge)
    }

    /// Identity of a loop CONDITION, deliberately without the repeat count — but WITH the
    /// information epoch it was observed in.
    ///
    /// The count is excluded because a growing run is the same condition, and including it
    /// would make every additional repeat a fresh "new" condition to warn about. The epoch
    /// is included for the opposite reason: after information reaches the model that no
    /// call of its own produced, a role that resumes repeating is in a genuinely new
    /// situation — it was told something and looped anyway — and the previous warning
    /// answered a question that no longer stands. Without this the gate silently retires
    /// the mechanism after one use, since the run that follows a boundary is detected and
    /// then suppressed by the signature the pre-boundary run inserted.
    nonisolated static func loopWarningSignature(_ loopDetection: LoopDetection, epoch: Int) -> String {
        switch loopDetection {
        case .repetitivePlanning: return "planning@\(epoch)"
        case .repetitiveTool(let tool, _): return "repetitive:\(tool)@\(epoch)"
        // The error code is part of the CONDITION: the same call switching from
        // `INVALID_ARGS` to `ANCHOR_NOT_FOUND` is a different problem and deserves to be
        // said once more. The count stays out, for the same reason as its siblings.
        case .repetitiveFailure(let tool, _, let code):
            return "failing:\(tool):\(code ?? "-")@\(epoch)"
        // Distinct from the line above even at the same (tool, code): the two describe
        // different conditions — arguments held vs arguments varied — and a model that
        // moves from one to the other has changed its behaviour and earns a second word.
        case .persistentToolError(let tool, _, let code, let messagesIdentical):
            return "persistent:\(tool):\(code):\(messagesIdentical ? "held" : "moving")@\(epoch)"
        }
    }

    /// Builds the loop-break message. Tool-aware: names ONLY tools in the
    /// role's current schema — the pre-fix text unconditionally steered every
    /// role toward `edit_file`/`git_commit`/`create_artifact`, sending
    /// read-only and chat roles into a `tool_not_authorized` ping-pong (the
    /// error guidance says "don't retry" while the loop warning says "call
    /// it"). One directive beats a conditional menu for small models.
    ///
    /// This function now owns the ADVICE for every branch, not just the scratchpad ladder.
    /// While `LoopDetection` carried its own text, two branches escaped the contract above:
    /// the since-deleted `.readOnlyLoop` told the built-in Code Reviewer — read-only plus
    /// `create_artifact` — to "make a code change or commit", and the generic tail appended
    /// "change the arguments" directly after the GUI advice that exists to say the opposite.
    /// (`.readOnlyLoop` itself died later, for a detection defect its tool-aware rewrite
    /// couldn't cure: it fired on six DISTINCT reads — prescribed exploration — and its text
    /// was false for them; see the `LoopDetection` doc.)
    /// Internal (not private) for test pinning.
    nonisolated static func loopWarningMessage(
        loopDetection: LoopDetection,
        allowedToolNames: Set<String>,
        mode: ToolCallingMode = .promptTaught
    ) -> String {
        let escalation = Self.escalationClause(code: nil, tool: nil, allowedToolNames: allowedToolNames)

        switch loopDetection {
        case .repetitivePlanning(let count):
            // No prohibition and no exception clause. "Do not call update_scratchpad again
            // except to mark a completed step" made the model re-judge the predicate on
            // every later request — and the implementation seed tells the same role to mark
            // every step complete via update_scratchpad, so the exception was the normal
            // case (R4.4.1). The spin is detected by `ToolCallLoopDetector`, which is where
            // the guard lives; the note only says what to do instead.
            return "Plan already recorded (\(count) scratchpad updates). "
                + "\(executeNowDirective(allowedToolNames: allowedToolNames))\(escalation)"

        case .repetitiveTool(let tool, let count):
            // For GUI tools "try different arguments" is the wrong cure — a repeated
            // identical click means the model is probing a UI it can no longer see; the fix
            // is a fresh look. `screen_capture` is only NAMED when the role holds it.
            let directive: String
            if ToolHandlerRegistry.computerUseTools.contains(tool) {
                directive = allowedToolNames.contains(ToolNames.screenCapture)
                    ? "Take a fresh screen_capture to see the current UI, then aim at an "
                    + "element's cx/cy."
                    : "Aim at a different element — the one you are clicking is not responding."
            } else {
                directive = "Change the arguments or move on to the next step of your plan."
            }
            return "Loop detected: you've called '\(tool)' with identical arguments "
                + "\(count) times in a row and the state isn't changing. \(directive)\(escalation)"

        case .repetitiveFailure(let tool, let count, let code):
            // The opposite advice from `.repetitiveTool`: nothing is stale, the call is
            // simply not valid as written. Saying "the state isn't changing" here would be
            // false — no state was ever reached.
            let codeClause = code.map { " with the same error (\($0))" } ?? ""
            let directive: String
            if code == "INVALID_ARGS" {
                directive = mode == .native
                    ? "Check the latest error message for \(tool)'s required parameters and send every required argument with valid values."
                    : "Check the latest error message for \(tool)'s required parameters and send every required argument inside the `arguments` object."
            } else {
                directive = "Repeating it cannot succeed — read the error message, change "
                    + "the arguments, or take a different step."
            }
            return "Loop detected: '\(tool)' has failed \(count) times in a row with "
                + "identical arguments\(codeClause). \(directive)"
                + Self.escalationClause(code: code, tool: tool, allowedToolNames: allowedToolNames)

        case .persistentToolError(let tool, let count, let code, let messagesIdentical):
            // The inverse of every other arm's advice. "Change the arguments" is what
            // the model has already done \(count) times, so repeating it would send it
            // back into the loop that produced this warning.
            let directive: String
            if code == "ANCHOR_NOT_FOUND", allowedToolNames.contains(ToolNames.readFile) {
                // The one code whose way out is measured rather than guessed: in the run
                // this arm was written for, the model escaped by re-reading the file and
                // anchoring on a line with no leading whitespace — first try, after four
                // failures spent adjusting spaces.
                directive = "Your anchor text is the problem, not the replacement. "
                    + "Call read_file, then anchor on a short line that starts at "
                    + "column 0 and is unique in the file."
            } else if code == ToolErrorCode.invalidArgs.rawValue, !messagesIdentical {
                // The runtime's message MOVED between the failures: each call fixed what
                // the previous excerpt named and the next excerpt named a new place — a
                // converging repair, not a loop (MeditationApp task 52 run 11, 2026-09-11:
                // `ask_supervisor_form`, characters 150 → 1102 → 1141, abandoned one
                // character from success on the directive below). The message is the
                // thing to follow; "not working" and "a different step" are both false.
                directive = "Each error message names the fault in that call — fix exactly "
                    + "what the latest one names and keep the rest."
            } else {
                directive = "Changing the arguments is not working — read the error "
                    + "message and take a different step."
            }
            return "Loop detected: '\(tool)' has failed \(count) times in a row with the "
                + "same error (\(code)) despite different arguments. \(directive)"
                + Self.escalationClause(code: code, tool: tool, allowedToolNames: allowedToolNames)
        }
    }

    /// The "If you are blocked, call X." tail every loop warning ends on — or nothing, when
    /// the role holds no channel OR when the channel cannot help. The second case is
    /// `APPROVAL_UNAVAILABLE`: the block is the absence of a human, and the channel a role
    /// holds (`ask_supervisor`) reaches the same answerer that cannot approve — offering it
    /// sent the 2026-09-07 audit's role in a ring (KNOWN_ISSUES A15). Computed per arm, not
    /// once: `.persistentToolError` is the arm that fires when the model rewords a refused
    /// command, and it appended the clause too. Case-insensitive because the executor spells
    /// the same code in lowercase for a call the resolver had already withheld.
    ///
    /// Suppressed as well when the FAILING tool is itself a supervisor ask (`tool`): the
    /// channel offered is the plain ask, and what a role whose `ask_supervisor_form` keeps
    /// failing would send through it is the questionnaire's shape — which the plain ask
    /// refuses (`QUESTIONNAIRE_REQUIRED`) with `next` pointing back at the form. A ring
    /// (MeditationApp task 52 run 11, 2026-09-11). Nil for the arms that describe no
    /// failing call.
    /// Internal (not private) for test pinning.
    nonisolated static func escalationClause(
        code: String?, tool: String?, allowedToolNames: Set<String>
    ) -> String {
        if let code, code.lowercased() == ToolErrorCode.approvalUnavailable.rawValue.lowercased() {
            return ""
        }
        if let tool, ToolNames.supervisorAskTools.contains(tool) { return "" }
        return LoopRecoveryPolicy.escalationChannel(in: allowedToolNames)
            .map { " If you are blocked, call \($0)." } ?? ""
    }

    /// The "stop planning, act" rung, shared by the scratchpad ladder.
    private nonisolated static func executeNowDirective(allowedToolNames: Set<String>) -> String {
        let writeTools = [ToolNames.editFile, ToolNames.writeFile].filter(allowedToolNames.contains)
        if !writeTools.isEmpty {
            return "Execute step 1 of your plan now — start with \(writeTools.joined(separator: " or "))."
        }
        if allowedToolNames.contains(ToolNames.createArtifact) {
            return "Execute your plan now and submit the deliverable via create_artifact."
        }
        return "Execute step 1 of your plan now."
    }

    // MARK: - No-Tool-Call Nudges (tool-aware)
    //
    // Same contract as `loopWarningMessage` above and for the same reason: name ONLY
    // tools in the role's CURRENT schema. `allowedToolNames` is the set
    // `executeToolCalls` authorizes against (narrowed during the planning phase), so a
    // name that isn't in it can only ever come back `tool_not_authorized`.
    //
    // This is not hypothetical: `resolveToolSchemas` strips `ask_supervisor` from the
    // Autovisor manager unconditionally, yet every branch below used to name it — the
    // manager was told to call a tool it provably does not have, on the very turn it
    // was already failing to act.

    /// runtime-prompt
    /// The completion-channel nudge for a role that replied with text and no tool call:
    /// the defect, then ONE action — and never a predicate about the model's own output.
    ///
    /// Until 2026-09-11 the `ask_supervisor` arm read "If the reply is complete, send it via
    /// ask_supervisor; otherwise call the next tool you need to continue." A model that
    /// cannot decide whether its reply is complete resolves the question the only way it
    /// can — by asking — and "the tool you need to continue" is where it put the
    /// questionnaire: with `ask_supervisor_form` in its list, one form per turn with a
    /// question per unknown; without it, a numbered list through the plain ask. A chat
    /// role gets this nudge for every prose reply, up to 19 copies a step, none retired
    /// (R3.1.5, R4.4.1; `Ratchet/NudgeTextPinTests` Rule 6 pins the predicate). The same
    /// arm claimed "plain text does not reach the Supervisor" — the human reads the feed,
    /// only the park does not happen, and the mode-Off reminder (`plainReplyStepEnding`)
    /// says the opposite in the same request; the manager arm had dropped that claim on
    /// 2026-07-25 and every other arm kept it.
    ///
    /// `wait_for_events` is checked first because it identifies the Autovisor manager,
    /// whose pass ends on the idle park rather than on a reply. Keyed on the schema rather
    /// than on team identity so a role that holds the tool gets the right text however it
    /// acquired it.
    ///
    /// `ask_supervisor_form` is named in ONE case, added 2026-09-11: the turn's own text
    /// carried the questionnaire's shape (`questionnaire`, from
    /// `SupervisorQuestionShape.isQuestionnaire` at the call site) AND the role holds the
    /// form. Both halves are required — the shape, because a nudge for the wrong failure is
    /// a false diagnosis (R3.8.2), and the schema, because a nudge naming a tool the role
    /// lacks is the 2026-07-25 defect. Without them the plain-ask arm is unchanged. The gate
    /// reads the same predicate, which is the point: run 10 of MeditationApp task 52 (2026-09-11)
    /// spent two turns going nudge → `ask_supervisor` → `QUESTIONNAIRE_REQUIRED` → form,
    /// because this text named the channel the gate was about to refuse.
    ///
    /// - Parameter questionnaire: whether the no-tool turn's TEXT had the form's shape — two
    ///   or more questions, or one with its options enumerated. No default: a default hides
    ///   the axis from every value scan (`Ratchet/NudgeTextPinTests` renders both).
    nonisolated static func noToolCallNudge(
        allowedToolNames: Set<String>, questionnaire: Bool, mode: ToolCallingMode = .promptTaught
    ) -> String {
        let shape = mode == .promptTaught ? Self.callShapeClause(allowedToolNames: allowedToolNames, mode: .promptTaught) : ""
        // Anchored to the note, never to the reader's present ("You replied…" until
        // 2026-09-07): a nudge is never retired, and after the next tool call the sentence
        // must still name the turn it was about (R3.8.4).
        if allowedToolNames.contains(ToolNames.waitForEvents) {
            return "The turn immediately before this note was text and did not call any tools; "
                + "the text is recorded. Call the next tool you need, or wait_for_events to go "
                + "idle for this pass.\(shape)"
        }
        if questionnaire, allowedToolNames.contains(ToolNames.askSupervisorForm) {
            return "The turn immediately before this note was text and did not call any tools, "
                + "and it asked the Supervisor more than one thing. Send those questions as "
                + "ask_supervisor_form: one `questions` entry per question, a choice as "
                + "single_choice with its options."
        }
        // "your full response", never "that text": the note outlives its turn, and on Splash
        // (pt5, 2026-11-30) the role read "that text" turns later as the Supervisor's latest
        // answer and echoed it back as its own message, deliberating 26–59k characters each time.
        // These are the words of the step's own `## Final reminder` (`advisoryStepEnding`).
        if allowedToolNames.contains(ToolNames.askSupervisor) {
            return "The turn immediately before this note was text and did not call any tools. "
                + "Reply by calling ask_supervisor with your full response in its `question` field.\(shape)"
        }
        return "The turn immediately before this note was text and did not call any tools. "
            + "Call the next tool you need to continue.\(shape)"
    }

    /// runtime-prompt
    /// The nudge for N near-identical no-tool responses (`.repetitiveNonTool`): the
    /// defect, one action per rung, and no predicate about the model's own output — the
    /// "If you've finished your work…" / "If your reply is complete…" rungs shared the
    /// generic nudge's defect (see `noToolCallNudge`) until 2026-09-11.
    ///
    /// Discriminates on the SCHEMA, not on `producesArtifacts`: a producing role in the
    /// planning phase has `create_artifact` withheld, and this branch runs ABOVE the
    /// planning-phase handler, so the config signal would steer it straight into the
    /// phase's `plan_required` rejection.
    ///
    /// - Parameter questionnaire: as in `noToolCallNudge` — the repeated text carried the
    ///   form's shape. Read only inside the ask rung, so the ladder's order is untouched.
    nonisolated static func repetitiveNonToolNudge(
        count: Int, allowedToolNames: Set<String>, questionnaire: Bool, mode: ToolCallingMode = .promptTaught
    ) -> String {
        let escalation = allowedToolNames.contains(ToolNames.askSupervisor)
            ? " If you're blocked, call ask_supervisor with a specific question."
            : ""
        let action: String
        if allowedToolNames.contains(ToolNames.createArtifact) {
            action = "Call create_artifact to submit a deliverable, or the tool that advances "
                + "your next step.\(escalation)"
        } else if allowedToolNames.contains(ToolNames.waitForEvents) {
            action = "Call the next tool you need, or wait_for_events to go idle for this pass."
        } else if questionnaire, allowedToolNames.contains(ToolNames.askSupervisorForm) {
            action = "Send those questions as ask_supervisor_form: one `questions` entry per "
                + "question, a choice as single_choice with its options."
        } else if allowedToolNames.contains(ToolNames.askSupervisor) {
            action = "Reply by calling ask_supervisor with your full response in its `question` field."
        } else {
            action = "Call the tool that advances your next step."
        }
        let shape = Self.repetitiveNonToolShapeClause(allowedToolNames: allowedToolNames, questionnaire: questionnaire, mode: mode)
        // Anchored to this note's own position (playbook R3.8.4): the note is never retired,
        // and "your last N responses" stops being true one turn later. The tail names its
        // referent the same way — "the text of those turns", the N turns this note opens with —
        // never "that text", which a model re-binds turns later to the last text it sees
        // (rule #419; it said "that text" until 2026-11-30).
        return "The \(count) turns immediately before this note were near-identical and "
            + "contained no tool calls. \(action) Do not repeat the text of those turns outside a tool call.\(shape)"
    }

    /// Illustrative tool ids for the "missing top-level `name`" explainer, filtered to
    /// the role's schema and capped at three. `nil` when none survive — the caller then
    /// drops the parenthetical rather than shipping an empty one. An example naming a
    /// tool the role lacks teaches a vocabulary the runtime rejects.
    /// Illustration candidates, most-teachable first. Shared so the quoted list and the
    /// single bare name below can never disagree about which tool a role is shown.
    nonisolated private static let preferredExampleTools = [
        ToolNames.createArtifact, ToolNames.writeFile, ToolNames.askSupervisor,
        ToolNames.readFile, ToolNames.updateScratchpad, ToolNames.waitForEvents,
    ]

    nonisolated static func toolNameExamples(allowedToolNames: Set<String>) -> String? {
        let picked = preferredExampleTools.filter(allowedToolNames.contains).prefix(3)
        guard !picked.isEmpty else { return nil }
        return picked.map { "\"\($0)\"" }.joined(separator: ", ")
    }

    /// One bare tool id for an example that must be syntactically valid — a Harmony
    /// `to=NAME` recipient, or the `name` field of a call envelope. Returns nil when the
    /// role holds none of the candidates, so the caller can drop the illustration rather
    /// than teach a tool the runtime would reject.
    nonisolated static func toolNameExample(allowedToolNames: Set<String>) -> String? {
        preferredExampleTools.first(where: allowedToolNames.contains)
    }

    /// The one-line `<|call|>…<|end|>` illustration a correction attaches, or `""` when the
    /// role holds none of the candidate tools.
    ///
    /// Empty rather than a `TOOL_NAME` placeholder, deliberately. A placeholder is itself
    /// copyable — the same corpus that produced this change shows a model copying
    /// `{"param":"value"}` verbatim into `read_file` — and a nudge without an illustration
    /// still carries its instruction, while one with a fake id teaches an id that dispatches
    /// to `tool_not_found`. Leading newline included so callers interpolate it directly
    /// after a sentence.
    ///
    /// Under `.native` there is no envelope to illustrate — the provider renders the model's
    /// own call syntax and the model was trained on it — so the clause names a tool the role
    /// holds and nothing about its shape: an illustration in ANY text syntax would teach a
    /// format the native parser does not read.
    nonisolated static func callShapeClause(
        allowedToolNames: Set<String>, mode: ToolCallingMode = .promptTaught
    ) -> String {
        switch mode {
        case .native:
            guard let name = HarmonyCallExample.toolAndArguments(preferring: allowedToolNames)?.name
            else { return "" }
            return " For example, call `\(name)`."
        case .promptTaught:
            guard let envelope = HarmonyCallExample.envelope(preferring: allowedToolNames) else {
                return ""
            }
            return "\n`\(envelope)`"
        }
    }

    // MARK: - Supervisor Auto-Answer in Tool Loop

    /// Handles Supervisor auto-answer when in auto-answer mode.
    /// Returns `.continueLoop` if auto-answered, `nil` if not applicable.
    func handleSupervisorAutoAnswer(
        outcome: ToolResultsOutcome,
        stepID: String,
        supervisorMode: SupervisorMode,
        task: NTMSTask,
        runIndex: Int,
        stepIndex: Int,
        client: any LLMClient,
        config: LLMConfig,
        networkLogger: NetworkLogger? = nil,
        conversationMessages: inout [ChatMessage]
    ) async throws -> LLMStepStop? {
        // Autovisor as the folder's Supervisor: suppress the generic auto-answer
        // so the step parks at `.needsSupervisorInput`. The engine pauses on any
        // parked step (TeamEngine+RunLoop — mode-independent), which is what the
        // manager's needs-supervisor wake trigger (or external agent event feed)
        // observes via live engine state.
        if isUnderAutovisor(task: task) {
            return nil
        }
        guard let q = outcome.supervisorQuestion, supervisorMode == .autonomous else { return nil }
        let inquiry = outcome.supervisorInquiry
        // Interactive Autovisor pass asking the Supervisor via `ask_supervisor_form`:
        // park for the real Supervisor instead of self-answering in autonomous mode.
        if inquiry != nil,
           task.runs.indices.contains(runIndex),
           task.runs[runIndex].steps.indices.contains(stepIndex),
           isAutovisorStep(stepID: stepID, taskID: task.id),
           approvalHumanPresent(
               task: task,
               step: task.runs[runIndex].steps[stepIndex],
               supervisorMode: supervisorMode) {
            return nil
        }

        // `nil` means CANCELLED, not "no answer". Returning `nil` here leaves the question
        // standing and lets the caller park the step at `.needsSupervisorInput`, which is
        // what a Pause should look like — the alternative was persisting a canned decision
        // and reporting `.continueLoop` on a task the user had just stopped.
        // A refusal of the step's own configuration is thrown through (`refusesTheConfiguration`):
        // the step fails with its remedy instead of continuing on a decision nobody made.
        guard let reply = try await generateAutoSupervisorAnswer(
            question: q,
            inquiry: inquiry,
            task: task,
            runIndex: runIndex,
            stepIndex: stepIndex,
            client: client,
            config: config,
            networkLogger: networkLogger,
            stepID: stepID
        ) else { return nil }

        // The same composition the parked paths run in `StepMessagingService`: an LLM's prose
        // read back against the questionnaire, and a question its reply never named comes back
        // unanswered — nothing is chosen in its place. One silence semantics for every
        // answerer, human included: the asking role must not have to know which kind of
        // Supervisor it got in order to read the answer. What keeps an autonomous run moving
        // is the instruction to answer every question (`replyContract`, `questionnaireTail`),
        // not a substitution this seam makes on the answerer's behalf. No answer at all reaches a
        // form the same way — every question unanswered, under the form's own direction — and a
        // plain ask as `SupervisorAutoAnswerService.fallbackAnswer` (`Reply.replyText(for:)`).
        let composed = SupervisorInquiryReply.compose(inquiry: inquiry, reply: reply.replyText(for: inquiry))
        let answer = composed.text
        await recordAutoSupervisorAnswer(
            stepID: stepID, taskID: task.id, question: q, answer: answer,
            inquiry: inquiry, inquiryAnswer: composed.answer)

        // Replace EVERY pending `ask_supervisor` tool result with the answer. The questions were
        // merged, so one answer resolves all of them — but each call appended its own
        // `{"status":"pending"}`, and resolving only the first left the others pending on the wire
        // for the rest of the step, resent every iteration.
        let answerContent = buildCollaborationToolResult(toolName: ToolNames.askSupervisor, response: answer)
        let replacedAny = SupervisorAskWireResolution.resolve(
            ids: outcome.supervisorToolCallProviderIDs, with: answerContent, in: &conversationMessages)
        if !replacedAny {
            // Fallback: append as user message
            conversationMessages.append(
                ChatMessage(role: .user, content: "\(MessageSourceContext.supervisorAnswerPrefix)\(answer)")
            )
        }
        // The team's own auto-answer is an automated author, recorded on the turn: the step's
        // flag set above describes only this latest answer (DEBTS D-M15).
        await appendLLMMessage(
            stepID: stepID, taskID: task.id, role: .user,
            content: "\(MessageSourceContext.supervisorAnswerPrefix)\(answer)",
            sourceRole: .supervisor,
            sourceContext: .supervisorAnswer,
            authorLabel: nil,
            isFromAutomatedSupervisor: true)
        return .continueLoop
    }

    /// Folds a loop warning onto the trailing unsent `.tool` message when one is present so
    /// no standalone `.user` turn breaks prefix-cache continuity (Playbook R3.8.3). Leaves
    /// `carriesErrorDirection` untouched so valid calls are not blamed by HTTP-500 repair.
    private nonisolated static func appendLoopWarningToWire(
        _ warningMessage: String, conversationMessages: inout [ChatMessage]
    ) {
        if let last = conversationMessages.last, last.role == .tool {
            conversationMessages[conversationMessages.count - 1].content =
                Self.appendingDirection(warningMessage, to: last.content ?? "")
        } else {
            conversationMessages.append(ChatMessage(role: .user, content: warningMessage))
        }
    }

    /// Appends the Harmony call-shape illustration to non-questionnaire `.promptTaught` arms
    /// of `repetitiveNonToolNudge`. Suppressed on the questionnaire arm so `preferredExampleTools`
    /// never illustrates `ask_supervisor` beside an `ask_supervisor_form` directive.
    private nonisolated static func repetitiveNonToolShapeClause(
        allowedToolNames: Set<String>, questionnaire: Bool, mode: ToolCallingMode
    ) -> String {
        guard mode == .promptTaught else { return "" }
        let isQuestionnaireArm = !allowedToolNames.contains(ToolNames.createArtifact)
            && !allowedToolNames.contains(ToolNames.waitForEvents)
            && questionnaire && allowedToolNames.contains(ToolNames.askSupervisorForm)
        return isQuestionnaireArm
            ? "" : Self.callShapeClause(allowedToolNames: allowedToolNames, mode: .promptTaught)
    }
}
