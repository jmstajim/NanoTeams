import Foundation

// MARK: - Bash approval types

/// A human's verdict on a `bash` command awaiting approval — plus the case where
/// there is no verdict at all.
nonisolated enum BashApprovalDecision: Hashable {
    case allow
    case deny
    /// The hold ended WITHOUT a human answer: Pause, work-folder switch, or teardown
    /// cancelled the step task. Fail-safe is unchanged — the command still does not
    /// run — but the outcome is not a refusal, and the model must not be told it was
    /// one. A two-case enum could not say this, so every one of those paths resolved
    /// `.deny` and shipped the human-declined envelope for a decision nobody made
    /// (CLAUDE.md #152).
    case cancelled
}

/// The command a step is currently HOLDING for the human's in-loop approval.
/// Carried only for the duration of `awaitBashApproval` so the on-demand "Ask AI"
/// advisor (`requestBashJudgeAdvice`) can judge the exact held command under the
/// cwd the run would use.
nonisolated struct PendingBashApproval: Hashable {
    /// The raw commands, in gate order.
    let commands: [String]
    /// Per-command working directory (parallel to `commands`), captured from the
    /// tool-call args at gate time — the same value the Auto judge would see.
    let workingDirectories: [String?]
    /// The effective LLM config the gate would judge with (global + role override),
    /// snapshotted so the advisor hits the same judge endpoint/model as the real gate.
    let judgeConfig: LLMConfig
    /// The policy the gate would judge with, snapshotted for the same reason as `judgeConfig`:
    /// during a planning-phase hold the real confinement is the write-disabled one, and
    /// `sandboxConfinementDescription` renders whatever it is handed straight into the prompt.
    /// Reading the LIVE policy here would tell the advisor "writes are confined to the project
    /// work folder" about a command that cannot write at all.
    let judgePolicy: BashPolicy
    /// Monotonic per-instance discriminator. The approval UI keys its advisory state
    /// to this token, so a later (or byte-identical re-held) approval gets a fresh
    /// advisory pass instead of rendering the prior instance's verdicts.
    let createdAt: Date
}

// MARK: - The gate

extension LLMExecutionService {

    /// Pre-pass over a turn's resolved tool calls that decides, for each `bash`
    /// command, whether it may execute. Returns a sparse map `index → synthetic
    /// result` for the calls it intercepts; indices NOT present pass through to
    /// `executeToolCalls` unchanged (i.e. they run for real).
    ///
    /// Every synthetic result carries the call's `providerID` (via
    /// `ToolExecutionResult.synthetic(for:)`) so the wire `tool_call_id` resolves
    /// and the model never sees an orphaned tool call.
    ///
    /// Resolution per `bash` command (deny > ask > allow already applied inside
    /// `BashPermissionService`):
    /// - `.deny` rule → `BASH_DENIED`
    /// - `.allow` / read-only → pass through (runs)
    /// - `.ask` → AUTO judge (mode `.auto`) — a judge call the run's cancellation cut short
    ///   is a `CANCELLED` envelope, never a denial; or, with a human present, the command
    ///   is HELD and the gate AWAITS the human's Allow/Deny in-loop — the model is
    ///   never asked to re-issue. On Allow the call passes through (runs for real);
    ///   on Deny a denial is synthesized; on `.cancelled` (Pause / teardown, no human
    ///   answer) a `CANCELLED` envelope is synthesized instead — same fail-safe, a
    ///   different fact. With no human (autonomous / Autovisor / headless) the `.ask`
    ///   command is denied — set Auto to run unattended.
    func gateBashCalls(
        resolvedToolCalls: [StepToolCall],
        allowedToolNames: Set<String>,
        isPlanningPhase: Bool = false,
        stepID: String,
        taskID: Int,
        supervisorMode: SupervisorMode,
        task: NTMSTask,
        client: any LLMClient,
        config: LLMConfig,
        networkLogger: NetworkLogger?
    ) async -> [Int: ToolExecutionResult] {
        // Cheap exit: nothing to gate unless the role can actually run bash and a
        // bash call is present.
        guard allowedToolNames.contains(ToolNames.bash),
              resolvedToolCalls.contains(where: { ToolRegistry.resolveToolName($0.name) == ToolNames.bash })
        else { return [:] }

        let policy = delegate?.bashPolicy ?? BashPolicy()
        // What the REVIEWERS must reason about. During the planning phase `BashTool` rebuilds
        // its profile with every write scope off, so the live policy no longer describes the
        // confinement in force — and both reviewers render it verbatim:
        // `BashJudgeService.sandboxConfinementDescription` into the judge's system prompt, and
        // the "Ask AI" advisor behind a human approval card through the same function. Told the
        // wrong sandbox, the judge is permissive about writes that cannot happen and strict
        // about reads that are harmless.
        //
        // `BashPermissionService.evaluate` below keeps the UNNARROWED `policy` on purpose: it
        // never reads a sandbox field, so passing either one is equivalent — and passing the
        // real one keeps "the deny/ask/allow tiering is identical during planning" true by
        // construction rather than by inspection.
        let judgePolicy = isPlanningPhase ? policy.withWritesDisabled() : policy
        // The one predicate the schema resolver reads too (`ApprovalPresence`): under `.manual`
        // with no human the resolver has already withheld `bash`, so the no-human arm below is
        // reachable in production only under `.semiAutomatic` — for the commands that are not
        // read-only.
        let humanPresent = approvalHumanPresent(task: task, supervisorMode: supervisorMode)

        var synthetic: [Int: ToolExecutionResult] = [:]
        for (index, call) in resolvedToolCalls.enumerated() {
            if let refusal = await evaluateBashCall(
                call, policy: policy, judgePolicy: judgePolicy,
                isPlanningPhase: isPlanningPhase, humanPresent: humanPresent,
                stepID: stepID, taskID: taskID,
                client: client, config: config, networkLogger: networkLogger)
            {
                synthetic[index] = refusal
            }
        }
        return synthetic
    }

    private func evaluateBashCall(
        _ call: StepToolCall,
        policy: BashPolicy,
        judgePolicy: BashPolicy,
        isPlanningPhase: Bool,
        humanPresent: Bool,
        stepID: String,
        taskID: Int,
        client: any LLMClient,
        config: LLMConfig,
        networkLogger: NetworkLogger?
    ) async -> ToolExecutionResult? {
        guard ToolRegistry.resolveToolName(call.name) == ToolNames.bash,
              let command = BashArguments.command(fromJSON: call.argumentsJSON)
        else { return nil }
        switch BashPermissionService.evaluate(command: command, policy: policy) {
        case .allow:
            return nil
        case .deny(let reason):
            return makeBashDeniedResult(call: call, reason: reason)
        case .ask(let reason):
            return await resolveBashAsk(
                call: call, command: command, reason: reason, policy: policy,
                judgePolicy: judgePolicy, isPlanningPhase: isPlanningPhase,
                humanPresent: humanPresent, stepID: stepID, taskID: taskID,
                client: client, config: config, networkLogger: networkLogger)
        }
    }

    private func resolveBashAsk(
        call: StepToolCall,
        command: String,
        reason: String,
        policy: BashPolicy,
        judgePolicy: BashPolicy,
        isPlanningPhase: Bool,
        humanPresent: Bool,
        stepID: String,
        taskID: Int,
        client: any LLMClient,
        config: LLMConfig,
        networkLogger: NetworkLogger?
    ) async -> ToolExecutionResult? {
        if policy.mode == .auto {
            return await resolveBashAutoJudge(
                call: call, command: command, judgePolicy: judgePolicy,
                client: client, config: config, networkLogger: networkLogger)
        }
        guard humanPresent else {
            return makeApprovalUnavailableResult(
                call: call,
                reason: "This command needs human approval (\(reason)), and this run has no human to give it. "
                    + "Read-only commands run without approval; nothing inside the run can approve the rest — "
                    + "take a different step.")
        }
        return await resolveBashHumanApproval(
            call: call, command: command, policy: policy, judgePolicy: judgePolicy,
            isPlanningPhase: isPlanningPhase, stepID: stepID, taskID: taskID, config: config)
    }

    private func resolveBashAutoJudge(
        call: StepToolCall,
        command: String,
        judgePolicy: BashPolicy,
        client: any LLMClient,
        config: LLMConfig,
        networkLogger: NetworkLogger?
    ) async -> ToolExecutionResult? {
        let workingDir = BashArguments.workingDirectory(fromJSON: call.argumentsJSON)
        let ruling = await askApprovalJudge(label: "bash judge", config: config) {
            await BashJudgeService.judge(
                command: command, workingDirectory: workingDir,
                policy: judgePolicy, config: config, client: client, logger: networkLogger)
        }
        switch ruling {
        case .decided(let verdict) where verdict.allowed:
            return nil
        case .decided(let verdict):
            return makeBashDeniedResult(call: call, reason: verdict.reason)
        case .cancelled:
            return makeCancelledResult(for: call)
        }
    }

    private func resolveBashHumanApproval(
        call: StepToolCall,
        command: String,
        policy: BashPolicy,
        judgePolicy: BashPolicy,
        isPlanningPhase: Bool,
        stepID: String,
        taskID: Int,
        config: LLMConfig
    ) async -> ToolExecutionResult? {
        let commandKey = BashPermissionService.decisionKey(for: command)
        let decision = await awaitBashApproval(
            taskID: taskID, stepID: stepID, command: command, commandKey: commandKey,
            workingDirectory: BashArguments.workingDirectory(fromJSON: call.argumentsJSON),
            offerAlways: policy.mode != .manual && !isPlanningPhase,
            judgeConfig: config, judgePolicy: judgePolicy)
        switch decision {
        case .allow:
            return nil
        case .deny:
            return makeBashDeniedResult(call: call, reason: "The Supervisor denied this command.")
        case .cancelled:
            return makeCancelledResult(for: call)
        }
    }

    // MARK: - Approval lookup (read by the "Ask AI" advisor)

    func pendingBashApproval(stepID: String, taskID: Int) -> PendingBashApproval? {
        pendingBashApprovals[TaskStepKey(taskID: taskID, stepID: stepID)]
    }

    // MARK: - Synthetic result builders

    func makeErrorResult(
        call: StepToolCall, code: ToolErrorCode, message: String
    ) -> ToolExecutionResult {
        ToolExecutionResult.synthetic(
            for: call,
            outputJSON: makeErrorEnvelope(code: code, message: message),
            isError: true)
    }

    nonisolated static func noApproverMessage(
        approval: String, unavailability: String, scope: String, reason: String
    ) -> String {
        "This call needs \(approval) (\(reason)), and \(unavailability). "
            + "Nothing inside \(scope) can approve it — take a different step."
    }

    func makeBashDeniedResult(call: StepToolCall, reason: String) -> ToolExecutionResult {
        makeErrorResult(call: call, code: .bashDenied, message: reason)
    }

    /// The no-human refusal of BOTH gates — see `ToolErrorCode.approvalUnavailable`.
    func makeApprovalUnavailableResult(call: StepToolCall, reason: String) -> ToolExecutionResult {
        makeErrorResult(call: call, code: .approvalUnavailable, message: reason)
    }

    // MARK: - Helpers

    /// Asks an approval judge on a gate's behalf — the one place both gates (`bash`,
    /// computer-use) do it.
    ///
    /// The judge runs against the SAME (server, model) as the step whose tool loop we are inside,
    /// so its presence is noted on the prompt-prefix ledger first: if the server later reports it
    /// re-processed this step's prompt, this is the caller to name.
    ///
    /// Unless the run has already stopped. A batch can hold several calls that need a verdict,
    /// and a Pause that cut the first judge short leaves the gate's loop running under the
    /// cancelled task: every later call used to note a judge — a suspect `serverDroppedCache`
    /// could name for a request that never went out — and then reach `JudgeCall.run`, which sends
    /// nothing for a stopped run. It is answered `.cancelled` here instead, like the judge the
    /// Pause interrupted, so the gate writes the same cancellation envelope for each of them.
    func askApprovalJudge(
        label: String, config: LLMConfig, _ judge: () async -> JudgeRuling
    ) async -> JudgeRuling {
        if Task.isCancelled { return .cancelled }
        await noteInterleavingCall(label: label, config: config)
        return await judge()
    }

    func runFencedAutoJudge(
        call: StepToolCall,
        label: String,
        config: LLMConfig,
        override: LLMOverride?,
        makeDeniedResult: (StepToolCall, String) -> ToolExecutionResult,
        makeUnavailableResult: (StepToolCall, String) -> ToolExecutionResult,
        deniedEnvelopeMessage: (String) -> String,
        judge: () async -> JudgeRuling
    ) async -> ToolExecutionResult? {
        let ruling = await askApprovalJudge(
            label: label, config: JudgeConfig.forVerdict(config, override: override), judge)
        switch ruling {
        case .cancelled:
            return makeCancelledResult(for: call)
        case .decided(let verdict) where verdict.allowed:
            return nil
        case .decided(let verdict) where JudgeFailClosedReason.isFailClosed(verdict.reason):
            return makeUnavailableResult(call, verdict.reason)
        case .decided(let verdict):
            return makeDeniedResult(call, deniedEnvelopeMessage(verdict.reason))
        }
    }

    func isUnderAutovisor(task: NTMSTask) -> Bool {
        guard let settings = delegate?.snapshot?.workFolder.settings else { return false }
        return AutovisorPolicy.supervisesTask(
            taskID: task.id,
            parentTaskID: task.parentTaskID,
            autovisorEnabled: settings.autovisorEnabled,
            activation: settings.autovisorActivation,
            autovisorTaskID: delegate?.snapshot?.workFolder.state.autovisorTaskID,
            driver: settings.autovisorDriver,
            origin: task.origin
        )
    }

    /// Whether nobody but the Autovisor stands behind this task's approval cards — the
    /// `underAutovisor:` that `ApprovalPresence.humanPresent` reads for the schema resolver and both
    /// gates. Wider than `isUnderAutovisor` by one case: a DELEGATED child (`parentTaskID != nil`)
    /// whose root task an external agent created, while the external driver is on and the Autovisor
    /// is enabled. Such a child inherits its root's absence of a person — it has no `origin` of its
    /// own, and its cards would wait on a person the agent's task never had. Supervision itself does
    /// not widen: `isUnderAutovisor` (the manager's wake, the auto-answer suppression) stays
    /// top-level only, so the child's questions still go through its own team's
    /// `SupervisorMode` — an autonomous child team still answers itself. A child of a person's task
    /// is unchanged under either driver: its root has no agent origin, so a person approves.
    func underAutovisorForApproval(task: NTMSTask) -> Bool {
        if isUnderAutovisor(task: task) {
            return true
        }
        guard let settings = delegate?.snapshot?.workFolder.settings,
              settings.autovisorEnabled,
              settings.autovisorDriver == .externalAgent,
              task.parentTaskID != nil else {
            return false
        }
        return rootTaskOriginIsExternalAgent(for: task)
    }

    private func rootTaskOriginIsExternalAgent(for task: NTMSTask) -> Bool {
        guard let snapshot = delegate?.snapshot else { return false }
        let ancestorIDs = snapshot.tasksIndex.ancestorIDs(of: task.id)
        guard let rootID = ancestorIDs.first,
              let rootSummary = snapshot.tasksIndex.tasks.first(where: { $0.id == rootID }) else {
            return false
        }
        return rootSummary.origin?.isExternalAgent == true
    }
}
