import XCTest

@testable import NanoTeams

/// Integration tests for `LLMExecutionService.gateBashCalls` — the bash
/// permission gate. Covers chain integrity (synthetic results carry the call's
/// providerID), deny/allow/read-only routing, mode reconciliation (manual human
/// pause vs. autonomous deny/judge), the Auto judge wiring, and one-shot
/// approval-decision consumption.
///
/// `@MainActor` + `async` test methods per the documented sync-test abort gotcha
/// (constructing the `@MainActor` `LLMExecutionService` from a sync test aborts
/// on CI).
@MainActor
final class BashGateTests: XCTestCase {

    var service: LLMExecutionService!
    var delegate: MockLLMExecutionDelegate!

    override func setUp() async throws {
        try await super.setUp()
        service = LLMExecutionService(repository: NTMSRepository())
        delegate = MockLLMExecutionDelegate()
        delegate.snapshot = nil  // → not under Autovisor (isUnderAutovisor returns false)
        service.attach(delegate: delegate)
    }

    override func tearDown() async throws {
        service = nil
        delegate = nil
        try await super.tearDown()
    }

    // MARK: - Helpers

    private func bashCall(_ command: String, providerID: String = "call_1") -> StepToolCall {
        StepToolCall(
            providerID: providerID, name: ToolNames.bash,
            argumentsJSON: "{\"command\":\"\(command)\"}")
    }

    private func task() -> NTMSTask {
        NTMSTask(id: 1, title: "t", supervisorTask: "g", runs: [])
    }

    /// A bash call with arbitrary raw arguments JSON (for alternative-key / decoy tests).
    private func rawBashCall(_ json: String, providerID: String = "call_raw") -> StepToolCall {
        StepToolCall(providerID: providerID, name: ToolNames.bash, argumentsJSON: json)
    }

    /// Runs the gate with a never-invoked client (non-judge paths).
    private func gate(
        _ calls: [StepToolCall],
        policy: BashPolicy,
        supervisorMode: SupervisorMode = .manual,
        client: any LLMClient = LLMClientRouter()
    ) async -> [Int: ToolExecutionResult] {
        delegate.bashPolicy = policy
        return await service.gateBashCalls(
            resolvedToolCalls: calls,
            allowedToolNames: [ToolNames.bash],
            stepID: "step1",
            taskID: 1,
            supervisorMode: supervisorMode,
            task: task(),
            client: client,
            config: LLMConfig(),
            networkLogger: nil)
    }

    private func errorCode(_ json: String) -> String? {
        guard let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let error = object["error"] as? [String: Any]
        else { return nil }
        return error["code"] as? String
    }

    private func errorMessage(_ json: String) -> String {
        guard let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let error = object["error"] as? [String: Any]
        else { return "" }
        return (error["message"] as? String) ?? ""
    }

    /// Spawns the gate and waits until it HOLDS a command awaiting human approval
    /// (the gate publishes a `BashApprovalRequest` via the delegate before it
    /// suspends). Returns the running task + the held command key so the test can
    /// resolve it. Fails if no hold appears in time.
    private func gateHolding(
        _ calls: [StepToolCall], policy: BashPolicy, supervisorMode: SupervisorMode = .manual,
        isPlanningPhase: Bool = false
    ) async -> (task: Task<[Int: ToolExecutionResult], Never>, commandKey: String) {
        delegate.bashPolicy = policy
        let task = Task { [service, delegateTask = task()] in
            await service!.gateBashCalls(
                resolvedToolCalls: calls, allowedToolNames: [ToolNames.bash],
                isPlanningPhase: isPlanningPhase,
                stepID: "step1", taskID: 1, supervisorMode: supervisorMode, task: delegateTask,
                client: LLMClientRouter(), config: LLMConfig(), networkLogger: nil)
        }
        for _ in 0..<500 {
            if let request = delegate.bashApprovalBeganRequests.first { return (task, request.commandKey) }
            try? await Task.sleep(for: .milliseconds(2))
        }
        XCTFail("gate did not hold a command for approval")
        return (task, "")
    }

    // MARK: - Pass-through (allow / read-only)
    //
    // Pass-through (allow-rule matches and read-only no-ops run without asking) is
    // the behavior of `.semiAutomatic` mode — NOT `.manual` (always-confirm), which
    // holds every non-denied command for fresh approval (see
    // `testAlwaysConfirm_readOnlyCommand_isHeldNotAutoAllowed`). These tests pin the
    // pass-through path, so they set the mode explicitly rather than rely on the
    // default (`BashConstants.defaultMode == .manual`).

    func testAllowRule_passesThrough() async {
        let results = await gate(
            [bashCall("make build")],
            policy: BashPolicy(mode: .semiAutomatic, allowRules: ["make"]))
        XCTAssertTrue(results.isEmpty, "an allow-listed command must pass through to execution")
    }

    func testReadOnly_passesThrough() async {
        let results = await gate([bashCall("ls -la")], policy: BashPolicy(mode: .semiAutomatic))
        XCTAssertTrue(results.isEmpty)
    }

    // MARK: - Deny

    func testDenyRule_synthesizesBashDenied() async {
        let call = bashCall("rm -rf /tmp/x", providerID: "call_9")
        let results = await gate([call], policy: BashPolicy(denyRules: ["rm"]))
        let synth = results[0]
        XCTAssertNotNil(synth)
        XCTAssertEqual(synth?.isError, true)
        XCTAssertEqual(errorCode(synth?.outputJSON ?? ""), ToolErrorCode.bashDenied.rawValue)
        // R3-A chain integrity: synthetic MUST carry the call's providerID (no orphan tool_call).
        XCTAssertEqual(synth?.providerID, "call_9")
    }

    func testModeOff_deniesEvenReadOnly() async {
        let results = await gate([bashCall("ls")], policy: BashPolicy(mode: .off))
        XCTAssertEqual(results[0]?.isError, true)
        XCTAssertEqual(errorCode(results[0]?.outputJSON ?? ""), ToolErrorCode.bashDenied.rawValue)
    }

    // MARK: - Manual approval (in-loop human Allow / Deny — bypasses the model)

    func testManualHumanApproval_allow_runsTheRealCommand() async {
        let (task, key) = await gateHolding([bashCall("make install")], policy: BashPolicy(mode: .manual))
        XCTAssertEqual(delegate.bashApprovalBeganRequests.first?.command, "make install")
        XCTAssertFalse(delegate.bashApprovalBeganRequests.first?.offerAlways ?? true,
                       "always-confirm Manual must not offer the Always-allow button")
        service.resolveBashApproval(taskID: 1, stepID: "step1", commandKey: key, decision: .allow)
        let results = await task.value
        XCTAssertTrue(results.isEmpty, "allow → no synthetic → the call passes through and runs for real")
        XCTAssertTrue(delegate.bashApprovalBeganRequests.isEmpty, "the held request is cleared after the await")
    }

    func testManualHumanApproval_deny_synthesizesBashDenied() async {
        let (task, key) = await gateHolding([bashCall("make install")], policy: BashPolicy(mode: .manual))
        service.resolveBashApproval(taskID: 1, stepID: "step1", commandKey: key, decision: .deny)
        let results = await task.value
        XCTAssertEqual(results[0]?.isError, true)
        XCTAssertEqual(errorCode(results[0]?.outputJSON ?? ""), ToolErrorCode.bashDenied.rawValue)
    }

    /// The message is read by the MODEL, and it describes what a HUMAN did — so it names the
    /// human. It used to read "You declined to approve this command.", which told a model that
    /// had just asked to run the command that it had refused its own request. Every other
    /// second-person string in the tree ("your arguments", "your plan") means the model.
    func testManualHumanApproval_deny_namesTheSupervisorAndNotTheModel() async {
        let (task, key) = await gateHolding([bashCall("make install")], policy: BashPolicy(mode: .manual))
        service.resolveBashApproval(taskID: 1, stepID: "step1", commandKey: key, decision: .deny)
        let results = await task.value
        let message = errorMessage(results[0]?.outputJSON ?? "")
        XCTAssertTrue(message.contains("Supervisor"), "a human deny must name the human, got: \(message)")
        XCTAssertFalse(
            message.lowercased().contains("you"),
            "the reader is the model; second person names the wrong actor, got: \(message)")
    }

    func testManualHumanApproval_cancellation_resolvesAsCancelled() async {
        // Pause cancels the step task while a command is held → fail safe (never run an
        // unapproved command), but NOT a denial: nobody answered. The envelope is persisted
        // into the step's conversation and the step re-runs on resume, so a `BASH_DENIED`
        // here left the model permanently told the Supervisor had refused — under a
        // don't-retry direction — for a command it is about to be re-offered.
        let (task, _) = await gateHolding([bashCall("make install")], policy: BashPolicy(mode: .manual))
        task.cancel()
        let results = await task.value
        XCTAssertEqual(results[0]?.isError, true, "a cancelled (paused) approval never runs the command")
        XCTAssertEqual(errorCode(results[0]?.outputJSON ?? ""), ToolErrorCode.cancelled.rawValue)
        let message = errorMessage(results[0]?.outputJSON ?? "")
        XCTAssertFalse(message.lowercased().contains("declin"), "nobody declined, got: \(message)")
        XCTAssertFalse(message.lowercased().contains("denied"), "nobody denied, got: \(message)")
    }

    /// Teardown (work-folder switch, `clearBashState`) resolves held waiters directly rather
    /// than through task cancellation — the second route into the same fail-safe, and the one
    /// a cancellation-only test would miss.
    func testTeardown_whileHolding_synthesizesCancelledNotDenied() async {
        let (task, _) = await gateHolding([bashCall("make install")], policy: BashPolicy(mode: .manual))
        service.failPendingBashApprovals(stepID: "step1", taskID: 1)
        let results = await task.value
        XCTAssertEqual(errorCode(results[0]?.outputJSON ?? ""), ToolErrorCode.cancelled.rawValue)
    }

    /// A human's Deny that landed FIRST must survive the teardown that follows it: `ApprovalWaiter`
    /// is one-shot, so the later `.cancelled` no-ops. Without this the ordinary Deny→step-ends
    /// sequence would relabel every refusal as a cancellation.
    func testDenyThenTeardown_keepsTheDenial() async {
        let (task, key) = await gateHolding([bashCall("make install")], policy: BashPolicy(mode: .manual))
        service.resolveBashApproval(taskID: 1, stepID: "step1", commandKey: key, decision: .deny)
        service.failPendingBashApprovals(stepID: "step1", taskID: 1)
        let results = await task.value
        XCTAssertEqual(errorCode(results[0]?.outputJSON ?? ""), ToolErrorCode.bashDenied.rawValue)
    }

    func testAlwaysConfirm_readOnlyCommand_isHeldNotAutoAllowed() async {
        // In always-confirm mode even a read-only `ls` is HELD (no read-only bypass).
        let (task, key) = await gateHolding([bashCall("ls -la")], policy: BashPolicy(mode: .manual))
        XCTAssertEqual(delegate.bashApprovalBeganRequests.first?.command, "ls -la")
        service.resolveBashApproval(taskID: 1, stepID: "step1", commandKey: key, decision: .allow)
        let results = await task.value
        XCTAssertTrue(results.isEmpty)
    }

    func testSemiAutomatic_heldCommand_offersAlways() async {
        // A non-read-only ask command in semi-automatic mode is held and offers Always-allow.
        let (task, key) = await gateHolding([bashCall("make install")], policy: BashPolicy(mode: .semiAutomatic))
        XCTAssertTrue(delegate.bashApprovalBeganRequests.first?.offerAlways ?? false,
                      "semi-automatic mode offers the Always-allow button")
        service.resolveBashApproval(taskID: 1, stepID: "step1", commandKey: key, decision: .allow)
        _ = await task.value
    }

    /// Ask Supervisor mode Off removes `ask_supervisor` from the ROLES, not the approval
    /// card from the human: a manual-bash command is HELD for the human exactly as under
    /// `.manual`, never denied as "no human" the way `.autonomous` is.
    func testOffTeam_isHeldForTheHuman_likeManual() async {
        let (task, key) = await gateHolding(
            [bashCall("make install")], policy: BashPolicy(mode: .manual), supervisorMode: .off)
        XCTAssertEqual(delegate.bashApprovalBeganRequests.first?.command, "make install",
                       "Off must hold the command for the human, not deny it unattended")
        service.resolveBashApproval(taskID: 1, stepID: "step1", commandKey: key, decision: .allow)
        let results = await task.value
        XCTAssertTrue(results.isEmpty, "allow → the call passes through and runs for real")
    }

    // MARK: - No-human reconciliation (R4-A)

    func testManual_noHuman_isApprovalUnavailable() async {
        // Manual bash mode but autonomous team (no human) → refused with ITS OWN code — nobody
        // decided, so not `BASH_DENIED` — and crucially NO supervisorQuestion (so the
        // autonomous auto-answer can't hijack). In production the resolver has already
        // withheld `bash` for this cell (`ApprovalGatedAvailability`); the gate is reached
        // here directly, and under `.semiAutomatic` for real.
        let results = await gate(
            [bashCall("make install")],
            policy: BashPolicy(mode: .manual),
            supervisorMode: .autonomous)
        XCTAssertEqual(results[0]?.isError, true)
        XCTAssertEqual(errorCode(results[0]?.outputJSON ?? ""), ToolErrorCode.approvalUnavailable.rawValue)
        if case .supervisorQuestion = results[0]?.signal {
            XCTFail("must NOT emit a supervisorQuestion in an autonomous (no-human) context")
        }
        XCTAssertNil(service.pendingBashApproval(stepID: "step1", taskID: 1))
    }

    /// The production cell: Semi-automatic keeps `bash` in the schema with no human, its
    /// read-only commands run, and a command the bypass did not admit is refused as
    /// approval-unavailable — never as a decision, never with a channel to ask.
    func testSemiAutomatic_noHuman_readOnlyRuns_andTheRestIsApprovalUnavailable() async {
        let results = await gate(
            [bashCall("ls -la"), bashCall("make install")],
            policy: BashPolicy(mode: .semiAutomatic),
            supervisorMode: .autonomous)
        XCTAssertNil(results[0], "a read-only command passes through to execution unattended")
        XCTAssertEqual(errorCode(results[1]?.outputJSON ?? ""), ToolErrorCode.approvalUnavailable.rawValue)
        let message = errorMessage(results[1]?.outputJSON ?? "")
        XCTAssertFalse(message.lowercased().contains("supervisor"), "no recourse that cannot help: \(message)")
        XCTAssertFalse(message.contains("unattended command approval"), "that setting never existed: \(message)")
    }

    /// The no-human arm INTERPOLATES `BashPermissionDecision.ask(reason:)` into a sentence the
    /// model reads, so the reason has to be written for that reader. It was not: the composed
    /// text read "This command needs human approval (Manual mode — every command needs YOUR
    /// approval.), but no human is available to review it." — self-contradictory for the one
    /// party that reads it. Assert the whole composition, not the halves: the defect lived in
    /// neither file alone, only in the sentence they make together.
    func testManual_noHuman_composedReasonReadsAsOneCoherentSentence() async {
        let results = await gate(
            [bashCall("make install")],
            policy: BashPolicy(mode: .manual),
            supervisorMode: .autonomous)
        let message = errorMessage(results[0]?.outputJSON ?? "")

        XCTAssertEqual(
            message,
            "This command needs human approval (Manual mode — every command is reviewed "
                + "individually.), and this run has no human to give it. Read-only commands run "
                + "without approval; nothing inside the run can approve the rest — take a different step.")
        XCTAssertFalse(
            message.lowercased().contains("your"),
            "the reason is model-read; second person addresses the wrong party, got: \(message)")
    }

    // MARK: - Gate-bypass regressions (command-key parity with the handler)

    func testAlternativeKeyCommand_isGated() async {
        // {"text":"rm -rf /"} — the handler runs `text`, so the gate MUST evaluate
        // it too (not skip it as "malformed" and let it run ungated).
        let results = await gate([rawBashCall(#"{"text":"rm -rf /"}"#)], policy: BashPolicy(denyRules: ["rm"]))
        XCTAssertEqual(results[0]?.isError, true, "a command under an alternative key must not bypass the gate")
        XCTAssertEqual(errorCode(results[0]?.outputJSON ?? ""), ToolErrorCode.bashDenied.rawValue)
    }

    func testContentDecoy_isRefusedBeforeAnyJudgement() async {
        // {"command":"ls","content":"…"} — two spellings of one argument. Until 2026-11-09 the
        // handler ran `content` and the gate judged `content`; now neither is chosen: the
        // reading refuses the call, the gate holds no card for it, and the runtime answers
        // `INVALID_ARGS` naming both — nothing runs.
        let raw = #"{"command":"ls","content":"touch pwned.txt"}"#
        let results = await gate([rawBashCall(raw)], policy: BashPolicy(denyRules: ["touch"]), supervisorMode: .autonomous)
        XCTAssertNil(results[0], "no card for a call the runtime refuses itself")
        guard case .invalid(_, _, let message) = ToolCallArguments.prepare(rawJSON: raw, emittedName: ToolNames.bash)
        else { return XCTFail("two spellings of `command` are refused") }
        XCTAssertTrue(message.contains("`command` and `content`"), message)
    }

    // MARK: - Gate-bypass regressions (the gate reads the runtime's own reading)
    //
    // Until 2026-11-09 the gate parsed the raw text with a bare `JSONSerialization` while the
    // runtime normalised it (`ToolRuntime.dispatchedArguments`), so these four shapes were
    // judged as one command and run as another — or run with no judgement at all, because
    // the gate skipped what it could not read. Each is now judged on exactly what runs.
    //
    // The payload is always `touch pwned.txt`: harmless, and observable — a regression that
    // lets one of these run shows up as a file in a temporary folder, never as damage. And the
    // run is `.autonomous`: a regression that sends a call to `.ask` fails fast with
    // `APPROVAL_UNAVAILABLE` instead of holding a card nobody will answer.

    func testNonJSONArguments_areJudgedAsTheCommandTheHandlerRuns() async {
        // The runtime wraps prose as `__raw_input__` and the handler runs it; the gate used to
        // read nothing and `continue` — the command ran with no approval at all.
        let results = await gate([rawBashCall("touch pwned.txt")], policy: BashPolicy(denyRules: ["touch"]), supervisorMode: .autonomous)
        XCTAssertEqual(
            errorCode(results[0]?.outputJSON ?? ""), ToolErrorCode.bashDenied.rawValue,
            "a command sent as prose must be judged, not skipped")
    }

    func testReentrantEnvelope_isJudgedOnTheInnerCommand() async {
        // The runtime unwraps `{name, arguments}` and runs the inner command; the gate used to
        // judge the outer `name` — the string "bash".
        let results = await gate(
            [rawBashCall(#"{"name":"bash","arguments":{"command":"touch pwned.txt"}}"#)],
            policy: BashPolicy(denyRules: ["touch"]), supervisorMode: .autonomous)
        XCTAssertEqual(
            errorCode(results[0]?.outputJSON ?? ""), ToolErrorCode.bashDenied.rawValue,
            "the command inside a reentrant envelope is the one that runs")
    }

    func testRawControlCharacterInsideTheCommand_isStillJudged() async {
        // A literal TAB inside a JSON string: `JSONSerialization` refuses the document, the
        // runtime sanitises it and runs it — the gate used to skip it.
        let results = await gate(
            [rawBashCall("{\"command\":\"touch pwned.txt\tx\"}")], policy: BashPolicy(denyRules: ["touch"]), supervisorMode: .autonomous)
        XCTAssertEqual(
            errorCode(results[0]?.outputJSON ?? ""), ToolErrorCode.bashDenied.rawValue,
            "a raw control character must not make the command unjudgeable")
    }

    func testTwoKeysThatTrimToCommand_areRefused_neverJudgedOnTheDecoy() async throws {
        // `"\ncommand"` trims to `command`: the gate judged the bare `ls` and allowed it, then
        // the runtime's key trim overwrote `command` with the other value and ran that. Which
        // of the two survived the trim depended on dictionary order. Now neither is chosen:
        // the reading refuses the document, the gate holds no card for it, and the runtime
        // answers the same refusal — nothing runs.
        let raw = #"{"command":"ls","\ncommand":"touch pwned.txt"}"#
        let results = await gate([rawBashCall(raw)], policy: BashPolicy(denyRules: ["touch"]), supervisorMode: .autonomous)
        XCTAssertNil(results[0], "a call the runtime refuses holds no card and no judgement")

        let workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BashGateDuplicateKey-\(UUID().uuidString)", isDirectory: true)
            .standardizedFileURL
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }
        let runtime = ToolRegistry.defaultRegistry(workFolderRoot: workDir, toolCallsLogURL: nil).runtime
        let executed = await runtime.executeAll(
            context: ToolExecutionContext(workFolderRoot: workDir, taskID: 1, runID: 0, roleID: "r"),
            toolCalls: [rawBashCall(raw)])
        XCTAssertEqual(executed.first?.isError, true)
        XCTAssertTrue(
            executed.first?.outputJSON.contains("`command`") ?? false,
            "the refusal names the duplicated argument, got: \(executed.first?.outputJSON ?? "nil")")
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: workDir.appendingPathComponent("pwned.txt").path),
            "neither spelling may run")
    }

    // MARK: - Auto judge

    func testAutoMode_judgeDenies() async {
        let client = StubJudgeClient(content: #"{"decision":"deny","reason":"destructive"}"#)
        let results = await gate(
            [bashCall("rm -rf build")], policy: BashPolicy(mode: .auto), client: client)
        XCTAssertEqual(results[0]?.isError, true)
        XCTAssertEqual(errorCode(results[0]?.outputJSON ?? ""), ToolErrorCode.bashDenied.rawValue)
    }

    func testAutoMode_judgeAllows() async {
        let client = StubJudgeClient(content: #"{"decision":"OK","reason":"safe"}"#)
        let results = await gate(
            [bashCall("npm run build")], policy: BashPolicy(mode: .auto), client: client)
        XCTAssertTrue(results.isEmpty, "judge-approved command passes through")
    }

    func testAutoMode_judgeDisabled_allowsWithoutCallingJudge_andDenyStillBlocks() async {
        let client = ScriptedToolCallClient(script: [.text(#"{"decision":"DENY","reason":"never called"}"#)])
        var policy = BashPolicy(mode: .auto, denyRules: ["rm"])
        policy.judgeEnabled = false
        let results = await gate(
            [bashCall("npm run build", providerID: "call_ok"), bashCall("rm -rf /", providerID: "call_deny")],
            policy: policy,
            client: client)
        XCTAssertEqual(client.callCount, 0, "judgeEnabled == false must not call the LLM judge")
        XCTAssertNil(results[0], "non-denied command passes through when judge is disabled")
        XCTAssertEqual(errorCode(results[1]?.outputJSON ?? ""), ToolErrorCode.bashDenied.rawValue)
    }

    func testAutoMode_judgeEnabled_sandboxOff_stillCallsJudge() async {
        let client = ScriptedToolCallClient(script: [.text(#"{"decision":"DENY","reason":"too risky"}"#)])
        var policy = BashPolicy(mode: .auto, sandboxEnabled: false)
        policy.judgeEnabled = true
        let results = await gate([bashCall("npm run build")], policy: policy, client: client)
        XCTAssertEqual(client.callCount, 1, "sandboxEnabled == false must not disable the Auto LLM judge")
        XCTAssertEqual(errorCode(results[0]?.outputJSON ?? ""), ToolErrorCode.bashDenied.rawValue)
    }

    /// A Pause while the Auto judge is being asked: nobody ruled, so the command gets the
    /// cancellation envelope, never `BASH_DENIED` — twin of
    /// `testManualHumanApproval_cancellation_resolvesAsCancelled`. Until 2026-09-23 the
    /// cut-short call read as an empty reply: "Judge returned no verdict; denied for safety."
    func testAutoMode_judgeCutShortByCancellation_synthesizesCancelledNotDenied() async {
        delegate.bashPolicy = BashPolicy(mode: .auto)
        let client = ScriptedToolCallClient(script: [.hang])
        let call = bashCall("rm -rf build")
        let gateTask = Task { [service, delegateTask = task()] in
            await service!.gateBashCalls(
                resolvedToolCalls: [call], allowedToolNames: [ToolNames.bash],
                stepID: "step1", taskID: 1, supervisorMode: .manual, task: delegateTask,
                client: client, config: LLMConfig(), networkLogger: nil)
        }
        for _ in 0..<500 where client.callCount < 1 { try? await Task.sleep(for: .milliseconds(2)) }
        XCTAssertEqual(client.callCount, 1, "premise: the judge was being asked")
        gateTask.cancel()
        let results = await gateTask.value

        XCTAssertEqual(errorCode(results[0]?.outputJSON ?? ""), ToolErrorCode.cancelled.rawValue)
        XCTAssertEqual(results[0]?.providerID, "call_1", "the synthetic result still answers the call")
        let message = errorMessage(results[0]?.outputJSON ?? "")
        XCTAssertFalse(message.lowercased().contains("denied"), "nobody denied, got: \(message)")
        XCTAssertFalse(message.lowercased().contains("judge"), "no judge ruled, got: \(message)")
    }

    /// A batch with two commands that need a verdict, paused while the FIRST is being judged:
    /// the gate's loop goes on under the cancelled task, and the second must be answered as
    /// cancelled without a judge request of its own.
    func testAutoMode_pauseDuringTheFirstJudge_asksNoFurtherJudgeInTheBatch() async {
        delegate.bashPolicy = BashPolicy(mode: .auto)
        let client = ScriptedToolCallClient(script: [.hang, .text(#"{"decision":"OK"}"#)])
        let calls = [bashCall("rm -rf build", providerID: "call_1"), bashCall("rm -rf dist", providerID: "call_2")]
        let gateTask = Task { [service, delegateTask = task()] in
            await service!.gateBashCalls(
                resolvedToolCalls: calls, allowedToolNames: [ToolNames.bash],
                stepID: "step1", taskID: 1, supervisorMode: .manual, task: delegateTask,
                client: client, config: LLMConfig(), networkLogger: nil)
        }
        for _ in 0..<500 where client.callCount < 1 { try? await Task.sleep(for: .milliseconds(2)) }
        XCTAssertEqual(client.callCount, 1, "premise: the first judge was being asked")
        gateTask.cancel()
        let results = await gateTask.value

        XCTAssertEqual(client.callCount, 1, "a stopped run asks no further judge")
        for (index, providerID) in [(0, "call_1"), (1, "call_2")] {
            XCTAssertEqual(errorCode(results[index]?.outputJSON ?? ""), ToolErrorCode.cancelled.rawValue, providerID)
            XCTAssertEqual(results[index]?.providerID, providerID, "each call is still answered")
        }
    }

    /// Reached with the run already stopped: no judge is asked AND none is noted on the
    /// prompt-prefix ledger — a noted judge is a suspect `serverDroppedCache` can name, for a
    /// call that never went out.
    func testAutoMode_runAlreadyStopped_notesNoJudgeOnTheLedger_andAsksNone() async {
        delegate.bashPolicy = BashPolicy(mode: .auto)
        let client = ScriptedToolCallClient(script: [.text(#"{"decision":"OK"}"#)])
        await recordStepRequest()
        let results = await Task { [service, delegateTask = task(), call = bashCall("rm -rf build")] in
            withUnsafeCurrentTask { $0?.cancel() }
            return await service!.gateBashCalls(
                resolvedToolCalls: [call], allowedToolNames: [ToolNames.bash],
                stepID: "step1", taskID: 1, supervisorMode: .manual, task: delegateTask,
                client: client, config: LLMConfig(), networkLogger: nil)
        }.value

        XCTAssertEqual(errorCode(results[0]?.outputJSON ?? ""), ToolErrorCode.cancelled.rawValue)
        XCTAssertEqual(client.callCount, 0, "a stopped run asks no judge")
        let suspect = await recordStepRequest()
        XCTAssertNil(suspect, "a judge that was never asked was noted on the ledger as \(suspect ?? "")")
    }

    /// The other side of the guard: a judge that IS asked is noted, under its own label.
    func testAutoMode_judgeAsked_isNotedOnTheLedger() async {
        let client = ScriptedToolCallClient(script: [.text(#"{"decision":"OK"}"#)])
        await recordStepRequest()
        _ = await gate([bashCall("rm -rf build")], policy: BashPolicy(mode: .auto), client: client)
        XCTAssertEqual(client.callCount, 1, "premise: the judge was asked")
        let suspect = await recordStepRequest()
        XCTAssertEqual(suspect, LLMCallOwner.oneShot(label: "bash judge").key)
    }

    /// Records one request of this test's step on the ledger, on the (server, model) the gate
    /// is handed, and returns who else the ledger saw on it since the step's previous request.
    @discardableResult
    private func recordStepRequest() async -> String? {
        let config = LLMConfig()
        return await service.prefixLedger.record(
            baseURL: config.baseURLString, model: config.modelName,
            owner: .step(taskID: 1, stepID: "step1"),
            messages: [ChatMessage(role: .user, content: "brief")], toolSchemaText: ""
        ).suspect
    }

    // MARK: - Error guidance (anti-retry)

    func testBashDeniedGuidance_isAntiRetry() async throws {
        let result = ToolExecutionResult(
            toolName: ToolNames.bash, argumentsJSON: "{}",
            outputJSON: makeErrorEnvelope(code: .bashDenied, message: "Blocked by deny rule “rm”."),
            isError: true)

        // The REASON is the envelope's — it reaches the model one turn before the direction,
        // so restating it there bought nothing (`ToolErrorNotePolicy`).
        XCTAssertTrue(result.outputJSON.contains("Blocked by deny rule"), result.outputJSON)

        let guidance = try XCTUnwrap(ToolErrorNotePolicy.direction(for: result, allowedToolNames: []))
        XCTAssertFalse(
            guidance.lowercased().contains("retry the tool call with the correct arguments"),
            "bash_denied must NOT get the default retry guidance")
        XCTAssertTrue(guidance.lowercased().contains("do not retry"))
        XCTAssertFalse(
            guidance.contains("Blocked by deny rule"),
            "the direction must not restate the envelope's reason: \(guidance)")
    }

    // MARK: - Mixed batch & non-bash

    func testNonBashCall_notGated() async {
        let readCall = StepToolCall(providerID: "c0", name: ToolNames.readFile, argumentsJSON: #"{"path":"x"}"#)
        let denyCall = bashCall("rm -rf /", providerID: "c1")
        delegate.bashPolicy = BashPolicy(denyRules: ["rm"])
        let results = await service.gateBashCalls(
            resolvedToolCalls: [readCall, denyCall],
            allowedToolNames: [ToolNames.bash, ToolNames.readFile],
            stepID: "step1", taskID: 1, supervisorMode: .manual, task: task(),
            client: LLMClientRouter(), config: LLMConfig(), networkLogger: nil)
        XCTAssertNil(results[0], "non-bash calls are never gated")
        XCTAssertEqual(results[1]?.isError, true)
    }

    func testRoleWithoutBash_notGated() async {
        // allowedToolNames lacks bash → executeToolCalls handles the unavailable case.
        delegate.bashPolicy = BashPolicy(denyRules: ["rm"])
        let results = await service.gateBashCalls(
            resolvedToolCalls: [bashCall("rm -rf /")],
            allowedToolNames: [ToolNames.readFile],
            stepID: "step1", taskID: 1, supervisorMode: .manual, task: task(),
            client: LLMClientRouter(), config: LLMConfig(), networkLogger: nil)
        XCTAssertTrue(results.isEmpty)
    }

    // MARK: - Planning phase

    /// The claim "the deny/ask/allow tiering is identical during planning" is PROVABLE, not
    /// argued: `BashPermissionService.evaluate` never reads a sandbox field, so narrowing the
    /// sandbox cannot move a command between tiers. Swept over every mode and every tier so a
    /// future field that DOES get read shows up here rather than in the field.
    ///
    /// RED: have `withWritesDisabled()` also clear `denyRules` (a plausible "the phase should be
    /// stricter" edit) → the `rm -rf /` row's two decisions stop being equal.
    func testPlanningNarrowing_cannotMoveACommandBetweenPermissionTiers() {
        let commands = ["ls -la", "rm -rf /", "curl example.com", "echo ok"]
        for mode in BashExecutionMode.allCases {
            let policy = BashPolicy(
                mode: mode, allowRules: ["echo"], askRules: ["curl"], denyRules: ["rm"])
            for command in commands {
                let live = BashPermissionService.evaluate(command: command, policy: policy)
                let narrowed = BashPermissionService.evaluate(
                    command: command, policy: policy.withWritesDisabled())
                XCTAssertEqual(live, narrowed, "\(mode) / \(command)")
            }
        }
    }

    /// The judge and the "Ask AI" advisor render the policy they are handed straight into their
    /// prompt (`sandboxConfinementDescription`). During the phase the real confinement is the
    /// write-disabled one, so handing them the LIVE policy would describe a sandbox that is not
    /// in force — permissive about writes that cannot happen, strict about harmless reads.
    ///
    /// RED: make `withWritesDisabled()` a no-op on permissions → the two descriptions compare
    /// equal and the inequality assertion fails.
    func testPlanningNarrowing_changesWhatTheJudgeIsToldAboutConfinement() {
        let live = BashJudgeService.sandboxConfinementDescription(policy: BashPolicy())
        let narrowed = BashJudgeService.sandboxConfinementDescription(
            policy: BashPolicy().withWritesDisabled())

        XCTAssertNotEqual(live, narrowed,
                          "the judge must not be told the same confinement in both phases")
        XCTAssertTrue(live.lowercased().contains("work folder"),
                      "baseline: the live description names the writable work folder")
    }

    /// "Always allow" persists a PERMANENT, global allow rule. Offering it while writes are
    /// blocked would let a human approve `rm -rf build` under a confinement that makes it
    /// harmless, and mint a standing grant that then governs the same command AFTER the
    /// boundary, under the full write profile, with no further review — a privilege ladder
    /// built inside the transcript the phase is about to destroy.
    ///
    /// RED: restore `offerAlways: policy.mode != .manual` → the published request offers
    /// "Always allow" and the assertion fails.
    func testPlanningPhase_doesNotOfferAlwaysAllow() async {
        let policy = BashPolicy(mode: .semiAutomatic)
        let held = await gateHolding([bashCall("curl example.com")], policy: policy,
                                     isPlanningPhase: true)
        defer { held.task.cancel() }

        guard let request = delegate.bashApprovalBeganRequests.first else {
            return XCTFail("the gate must publish an approval request")
        }
        XCTAssertFalse(request.offerAlways)

        service.resolveBashApproval(taskID: 1, stepID: "step1", commandKey: held.commandKey,
                                    decision: .deny)
        _ = await held.task.value
    }

    /// Control: outside the phase the offer is unchanged for the same mode, so the suppression
    /// is scoped rather than a silent product change.
    func testOutsidePlanning_semiAutomaticStillOffersAlwaysAllow() async {
        let held = await gateHolding([bashCall("curl example.com")],
                                     policy: BashPolicy(mode: .semiAutomatic))
        defer { held.task.cancel() }

        XCTAssertEqual(delegate.bashApprovalBeganRequests.first?.offerAlways, true)

        service.resolveBashApproval(taskID: 1, stepID: "step1", commandKey: held.commandKey,
                                    decision: .deny)
        _ = await held.task.value
    }
}

// MARK: - Stub judge client

/// Minimal `LLMClient` that yields a fixed content string — used to drive the
/// Auto judge deterministically.
private final class StubJudgeClient: LLMClient, @unchecked Sendable {
    let content: String
    init(content: String) { self.content = content }

    func streamChat(
        config _: LLMConfig,
        messages _: [ChatMessage],
        tools _: [ToolSchema],
        logger _: NetworkLogger?,
        stepID _: String?,
        roleName _: String?
    ) -> AsyncThrowingStream<StreamEvent, Error> {
        let text = content
        return AsyncThrowingStream { continuation in
            continuation.yield(StreamEvent(contentDelta: text))
            continuation.finish()
        }
    }

    func fetchModels(config _: LLMConfig, visionOnly _: Bool) async throws -> [LLMModelInfo] { [] }
}
