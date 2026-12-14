import XCTest

@testable import NanoTeams

/// The orchestrator's "Ask AI" seam: `hasPendingBashApproval` mirrors gate state,
/// and `requestBashJudgeAdvice` returns per-command advice WITHOUT consuming the
/// pending approval or recording a decision (the human still answers).
@MainActor
final class BashAdviceOrchestratorTests: NTMSOrchestratorTestBase, @unchecked Sendable {

    @discardableResult
    private func seedPending(
        taskID: Int, stepID: String, commands: [String],
        judgePolicy: BashPolicy = BashPolicy()
    ) -> Date {
        let token = MonotonicClock.shared.now()
        sut.llmExecutionService.pendingBashApprovals[TaskStepKey(taskID: taskID, stepID: stepID)] =
            PendingBashApproval(
                commands: commands,
                workingDirectories: commands.map { _ in nil },
                judgeConfig: LLMConfig(),
                judgePolicy: judgePolicy,
                createdAt: token)
        return token
    }

    func testPendingBashApproval_reflectsGateStateAndIsScoped() {
        XCTAssertNil(sut.llmExecutionService.pendingBashApproval(stepID: "role", taskID: 1))
        let token = seedPending(taskID: 1, stepID: "role", commands: ["ls"])
        XCTAssertEqual(sut.llmExecutionService.pendingBashApproval(stepID: "role", taskID: 1)?.createdAt, token)
        // Scoped by (taskID, stepID): a different step/task does not match.
        XCTAssertNil(sut.llmExecutionService.pendingBashApproval(stepID: "role", taskID: 2))
        XCTAssertNil(sut.llmExecutionService.pendingBashApproval(stepID: "other", taskID: 1))
    }

    func testRequestAdvice_perCommand_doesNotMutateGateState() async {
        let key = TaskStepKey(taskID: 1, stepID: "role")
        seedPending(taskID: 1, stepID: "role", commands: ["ls", "rm -rf x"])

        let advices = await sut.requestBashJudgeAdvice(
            taskID: 1, stepID: "role",
            client: FixedVerdictClient(verdict: #"{"decision":"OK"}"#))

        XCTAssertEqual(advices.map(\.command), ["ls", "rm -rf x"])
        XCTAssertTrue(advices.allSatisfy(\.allowed))
        // Advisory is read-only: the pending approval survives untouched.
        XCTAssertNotNil(sut.llmExecutionService.pendingBashApprovals[key])
    }

    func testRequestAdvice_noPending_returnsEmpty_withoutCallingJudge() async {
        let client = FixedVerdictClient(verdict: #"{"decision":"OK"}"#)
        let advices = await sut.requestBashJudgeAdvice(taskID: 5, stepID: "missing", client: client)
        XCTAssertTrue(advices.isEmpty)
        XCTAssertEqual(client.callCount, 0)
    }

    func testRequestAdvice_judgeDisabled_stillEvaluatesWithoutOverrideAndRecordsPrefixCacheSuspect() async {
        let config = LLMConfig()
        for sandboxEnabled in [false, true] {
            let taskID = sandboxEnabled ? 11 : 12
            let stepID = "role"
            _ = await sut.llmExecutionService.prefixLedger.record(
                baseURL: config.baseURLString,
                model: config.modelName,
                owner: .step(taskID: taskID, stepID: stepID),
                messages: [ChatMessage(role: .user, content: "brief")],
                toolSchemaText: "")

            sut.configuration.bashJudgeEnabled = false
            sut.configuration.bashRestrictionLevel = .strict
            sut.configuration.bashJudgeLLMOverride = LLMOverride(modelName: "disabled-judge-override")
            let heldPolicy = BashPolicy(
                mode: .manual,
                judgeEnabled: false,
                restrictionLevel: .permissive,
                sandboxEnabled: sandboxEnabled,
                judgeOverride: LLMOverride(modelName: "stale-judge-override"))
            seedPending(
                taskID: taskID,
                stepID: stepID,
                commands: ["make install"],
                judgePolicy: heldPolicy)

            let client = FixedVerdictClient(verdict: #"{"decision":"DENY","reason":"modifies system"}"#)
            let advices = await sut.requestBashJudgeAdvice(
                taskID: taskID, stepID: stepID, client: client)

            XCTAssertEqual(client.callCount, 2, "judge + explain run for on-demand Ask AI when judgeEnabled == false (sandboxEnabled=\(sandboxEnabled))")
            XCTAssertEqual(advices.count, 1, "sandboxEnabled=\(sandboxEnabled)")
            XCTAssertFalse(advices[0].allowed, "sandboxEnabled=\(sandboxEnabled)")
            XCTAssertEqual(advices[0].reason, "modifies system", "sandboxEnabled=\(sandboxEnabled)")
            XCTAssertEqual(
                client.configs.map(\.modelName),
                [config.modelName, config.modelName],
                "Ask AI falls back to active config and ignores disabled judge override (sandboxEnabled=\(sandboxEnabled))")
            var expectedPolicy = heldPolicy
            expectedPolicy.restrictionLevel = .standard
            expectedPolicy.judgeOverride = nil
            XCTAssertEqual(
                client.systemPrompts.first,
                BashJudgeService.judgeSystemPrompt(policy: expectedPolicy),
                "Ask AI must fall back to .standard strictness when judgeEnabled == false (sandboxEnabled=\(sandboxEnabled))")

            let nextObservation = await sut.llmExecutionService.prefixLedger.record(
                baseURL: config.baseURLString,
                model: config.modelName,
                owner: .step(taskID: taskID, stepID: stepID),
                messages: [ChatMessage(role: .user, content: "brief")],
                toolSchemaText: "")
            XCTAssertEqual(
                nextObservation.suspect,
                LLMCallOwner.oneShot(label: "bash advice").key,
                "on-demand Ask AI must still record 'bash advice' interleaving (sandboxEnabled=\(sandboxEnabled))")
        }
    }

    func testRequestAdvice_heldCardLiveToggleOff_stillEvaluatesAndDropsJudgeOverride() async {
        let config = LLMConfig()
        let taskID = 14
        let stepID = "role"
        _ = await sut.llmExecutionService.prefixLedger.record(
            baseURL: config.baseURLString,
            model: config.modelName,
            owner: .step(taskID: taskID, stepID: stepID),
            messages: [ChatMessage(role: .user, content: "brief")],
            toolSchemaText: "")

        // Held card was captured while bashJudgeEnabled was true with custom strictness + dedicated judge override.
        sut.configuration.bashJudgeEnabled = true
        sut.configuration.bashRestrictionLevel = .strict
        sut.configuration.bashJudgeLLMOverride = LLMOverride(modelName: "dedicated-judge-override")
        let snapshottedPolicy = BashPolicy(
            mode: .manual,
            judgeEnabled: true,
            restrictionLevel: .strict,
            sandboxEnabled: true,
            judgeOverride: LLMOverride(modelName: "dedicated-judge-override")
        ).withWritesDisabled()
        seedPending(
            taskID: taskID,
            stepID: stepID,
            commands: ["make install"],
            judgePolicy: snapshottedPolicy)

        // Live setting is toggled off before the user clicks Ask AI.
        sut.configuration.bashJudgeEnabled = false

        let client = FixedVerdictClient(verdict: #"{"decision":"OK","reason":"safe"}"#)
        let advices = await sut.requestBashJudgeAdvice(
            taskID: taskID, stepID: stepID, client: client)

        XCTAssertEqual(advices.count, 1, "on-demand Ask AI remains available after toggling bashJudgeEnabled off")
        XCTAssertTrue(advices[0].allowed)
        XCTAssertEqual(client.callCount, 2)
        XCTAssertEqual(
            client.configs.map(\.modelName),
            [config.modelName, config.modelName],
            "live bashJudgeEnabled == false must drop the hidden judge override")
        var expectedPolicy = snapshottedPolicy
        expectedPolicy.judgeEnabled = false
        expectedPolicy.restrictionLevel = .standard
        expectedPolicy.judgeOverride = nil
        XCTAssertEqual(
            client.systemPrompts.first,
            BashJudgeService.judgeSystemPrompt(policy: expectedPolicy),
            "must preserve batch write-disabled sandbox while resetting hidden strictness to .standard when judge is toggled off")

        let nextObservation = await sut.llmExecutionService.prefixLedger.record(
            baseURL: config.baseURLString,
            model: config.modelName,
            owner: .step(taskID: taskID, stepID: stepID),
            messages: [ChatMessage(role: .user, content: "brief")],
            toolSchemaText: "")
        XCTAssertEqual(nextObservation.suspect, LLMCallOwner.oneShot(label: "bash advice").key)
    }

    func testRequestAdvice_heldCardLiveToggleOn_preservesBatchSandboxAndAppliesLiveJudgeSettings() async {
        let taskID = 15
        let stepID = "role"
        // Held during a planning-phase batch when bashJudgeEnabled was false.
        sut.configuration.bashJudgeEnabled = false
        sut.configuration.bashSandboxPermissions = BashSandboxPermissions(workFolderWrite: true, tempWrite: true)
        let snapshottedPolicy = BashPolicy(
            mode: .semiAutomatic,
            judgeEnabled: false,
            restrictionLevel: .permissive,
            sandboxEnabled: true,
            sandboxPermissions: BashSandboxPermissions(workFolderWrite: true, tempWrite: true),
            allowUnsandboxedFallback: true
        ).withWritesDisabled()
        seedPending(
            taskID: taskID,
            stepID: stepID,
            commands: ["git status"],
            judgePolicy: snapshottedPolicy)

        // Toggle judge on and change live strictness + override while card is held.
        sut.configuration.bashJudgeEnabled = true
        sut.configuration.bashRestrictionLevel = .strict
        sut.configuration.bashJudgeLLMOverride = LLMOverride(modelName: "live-judge-override")

        let client = FixedVerdictClient(verdict: #"{"decision":"OK","reason":"clean"}"#)
        let advices = await sut.requestBashJudgeAdvice(
            taskID: taskID, stepID: stepID, client: client)

        XCTAssertEqual(client.callCount, 2)
        XCTAssertEqual(advices.count, 1)
        XCTAssertTrue(advices[0].allowed)
        XCTAssertEqual(client.configs.map(\.modelName), ["live-judge-override", "live-judge-override"])

        var expectedPolicy = snapshottedPolicy
        expectedPolicy.judgeEnabled = true
        expectedPolicy.restrictionLevel = .strict
        expectedPolicy.judgeOverride = LLMOverride(modelName: "live-judge-override")
        XCTAssertEqual(
            client.systemPrompts.first,
            BashJudgeService.judgeSystemPrompt(policy: expectedPolicy),
            "must preserve pending.judgePolicy's write-disabled sandbox while applying live judge settings")
    }

    func testRequestAdvice_judgeEnabled_recordsPrefixCacheSuspect() async {
        let config = LLMConfig()
        let taskID = 13
        let stepID = "role"
        _ = await sut.llmExecutionService.prefixLedger.record(
            baseURL: config.baseURLString,
            model: config.modelName,
            owner: .step(taskID: taskID, stepID: stepID),
            messages: [ChatMessage(role: .user, content: "brief")],
            toolSchemaText: "")

        seedPending(
            taskID: taskID,
            stepID: stepID,
            commands: ["make install"],
            judgePolicy: BashPolicy(mode: .manual, judgeEnabled: true))

        let client = FixedVerdictClient(verdict: #"{"decision":"OK"}"#)
        _ = await sut.requestBashJudgeAdvice(taskID: taskID, stepID: stepID, client: client)

        XCTAssertEqual(client.callCount, 2, "judge + explain")
        let nextObservation = await sut.llmExecutionService.prefixLedger.record(
            baseURL: config.baseURLString,
            model: config.modelName,
            owner: .step(taskID: taskID, stepID: stepID),
            messages: [ChatMessage(role: .user, content: "brief")],
            toolSchemaText: "")
        XCTAssertEqual(nextObservation.suspect, LLMCallOwner.oneShot(label: "bash advice").key)
    }

    func testRequestAdvice_activeDedicatedOverride_recordsPrefixCacheSuspectAgainstOverrideModel() async {
        let stepConfig = LLMConfig(modelName: "step-model")
        let override = LLMOverride(modelName: "dedicated-judge-model")
        let overrideConfig = JudgeConfig.forVerdict(stepConfig, override: override)
        let taskID = 16
        let stepID = "role"
        _ = await sut.llmExecutionService.prefixLedger.record(
            baseURL: stepConfig.baseURLString,
            model: stepConfig.modelName,
            owner: .step(taskID: taskID, stepID: stepID),
            messages: [ChatMessage(role: .user, content: "brief")],
            toolSchemaText: "")
        _ = await sut.llmExecutionService.prefixLedger.record(
            baseURL: overrideConfig.baseURLString,
            model: overrideConfig.modelName,
            owner: .step(taskID: 99, stepID: "other"),
            messages: [ChatMessage(role: .user, content: "brief")],
            toolSchemaText: "")

        sut.configuration.bashMode = .manual
        sut.configuration.bashJudgeEnabled = true
        sut.configuration.bashJudgeLLMOverride = override
        sut.llmExecutionService.pendingBashApprovals[TaskStepKey(taskID: taskID, stepID: stepID)] =
            PendingBashApproval(
                commands: ["make install"],
                workingDirectories: [nil],
                judgeConfig: stepConfig,
                judgePolicy: BashPolicy(mode: .manual, judgeEnabled: true),
                createdAt: MonotonicClock.shared.now())

        let client = FixedVerdictClient(verdict: #"{"decision":"OK"}"#)
        _ = await sut.requestBashJudgeAdvice(taskID: taskID, stepID: stepID, client: client)

        let stepObservation = await sut.llmExecutionService.prefixLedger.record(
            baseURL: stepConfig.baseURLString,
            model: stepConfig.modelName,
            owner: .step(taskID: taskID, stepID: stepID),
            messages: [ChatMessage(role: .user, content: "brief")],
            toolSchemaText: "")
        XCTAssertNil(
            stepObservation.suspect,
            "separate override model must not falsely blame 'bash advice' on the untouched step model")

        let overrideObservation = await sut.llmExecutionService.prefixLedger.record(
            baseURL: overrideConfig.baseURLString,
            model: overrideConfig.modelName,
            owner: .step(taskID: 99, stepID: "other"),
            messages: [ChatMessage(role: .user, content: "brief")],
            toolSchemaText: "")
        XCTAssertEqual(
            overrideObservation.suspect,
            LLMCallOwner.oneShot(label: "bash advice").key,
            "prefix-cache interleaving must be recorded against the override model actually called")
    }

    // MARK: - resolveBashApproval (the Allow / Deny / Always-allow buttons)

    @discardableResult
    private func beginRequest(command: String, offerAlways: Bool, taskID: Int = 1, stepID: String = "role") -> Date {
        let createdAt = MonotonicClock.shared.now()
        sut.bashApprovalDidBegin(
            BashApprovalRequest(
                taskID: taskID, stepID: stepID, commandKey: "key:\(command)", command: command,
                workingDirectory: nil, offerAlways: offerAlways, createdAt: createdAt))
        return createdAt
    }

    func testBashApprovalDidBeginAndEnd_publishAndClearTheRequest() {
        let key = TaskStepKey(taskID: 1, stepID: "role")
        XCTAssertNil(sut.bashApprovalRequests[key])
        let createdAt = beginRequest(command: "ls", offerAlways: true)
        XCTAssertEqual(sut.bashApprovalRequests[key]?.command, "ls")
        sut.bashApprovalDidEnd(taskID: 1, stepID: "role", commandKey: "key:ls", createdAt: createdAt)
        XCTAssertNil(sut.bashApprovalRequests[key], "the request is cleared when the gate stops holding it")
    }

    func testBashApprovalDidEnd_staleCreatedAt_doesNotClearFreshCard() {
        // A second hold of the SAME command (same commandKey, new createdAt) replaces
        // the card. A late `didEnd` from the FIRST hold must NOT clear the fresh card
        // — otherwise the step is wedged with no Allow/Deny button. Only a matching
        // `createdAt` clears it.
        let key = TaskStepKey(taskID: 1, stepID: "role")
        let firstCreatedAt = beginRequest(command: "ls", offerAlways: true)
        let secondCreatedAt = beginRequest(command: "ls", offerAlways: true)   // overwrites the card
        XCTAssertEqual(sut.bashApprovalRequests[key]?.createdAt, secondCreatedAt)

        sut.bashApprovalDidEnd(taskID: 1, stepID: "role", commandKey: "key:ls", createdAt: firstCreatedAt)
        XCTAssertEqual(sut.bashApprovalRequests[key]?.createdAt, secondCreatedAt,
                       "a stale didEnd from a prior hold must not clear the freshly-republished card")

        sut.bashApprovalDidEnd(taskID: 1, stepID: "role", commandKey: "key:ls", createdAt: secondCreatedAt)
        XCTAssertNil(sut.bashApprovalRequests[key], "the matching didEnd clears the card")
    }

    func testClearAllBashApprovalRequests_dropsEveryCard() {
        beginRequest(command: "ls", offerAlways: true, taskID: 1, stepID: "role")
        beginRequest(command: "make", offerAlways: true, taskID: 2, stepID: "other")
        XCTAssertEqual(sut.bashApprovalRequests.count, 2)
        sut.clearAllBashApprovalRequests()
        XCTAssertTrue(sut.bashApprovalRequests.isEmpty, "full teardown drops every published card")
    }

    func testResolveAlwaysAllow_semiAutomatic_persistsAllowRule() {
        sut.configuration.bashMode = .semiAutomatic
        beginRequest(command: "rm foo", offerAlways: true)
        sut.resolveBashApproval(taskID: 1, stepID: "role", commandKey: "key:rm foo", choice: .alwaysAllow)
        XCTAssertTrue(sut.configuration.bashAllowRules.contains("rm foo"))
    }

    func testResolveAlwaysAllow_alwaysConfirmManual_doesNotPersist() {
        // Always-confirm Manual never persists a standing allow — even an
        // (offerAlways=false) command resolved as alwaysAllow stays one-shot.
        sut.configuration.bashMode = .manual
        beginRequest(command: "rm foo", offerAlways: false)
        sut.resolveBashApproval(taskID: 1, stepID: "role", commandKey: "key:rm foo", choice: .alwaysAllow)
        XCTAssertFalse(sut.configuration.bashAllowRules.contains("rm foo"))
    }

    func testResolveAllow_doesNotPersistAnyRule() {
        sut.configuration.bashMode = .semiAutomatic
        beginRequest(command: "rm foo", offerAlways: true)
        sut.resolveBashApproval(taskID: 1, stepID: "role", commandKey: "key:rm foo", choice: .allow)
        XCTAssertTrue(sut.configuration.bashAllowRules.isEmpty)
    }

    func testResolveAlwaysAllow_staleCommandKey_doesNotPersist() {
        // The persist must key off the SAME command the button resolved: a stale-card
        // tap whose commandKey no longer matches the currently-held request must not
        // persist a mismatched command into the allow rules.
        sut.configuration.bashMode = .semiAutomatic
        beginRequest(command: "rm foo", offerAlways: true)   // request.commandKey == "key:rm foo"
        sut.resolveBashApproval(taskID: 1, stepID: "role", commandKey: "key:stale", choice: .alwaysAllow)
        XCTAssertFalse(sut.configuration.bashAllowRules.contains("rm foo"),
                       "a commandKey that doesn't match the held request must not persist its command")
    }
}

/// Returns the same verdict for every command; counts calls.
private final class FixedVerdictClient: LLMClient, @unchecked Sendable {
    let verdict: String
    private(set) var callCount = 0
    private(set) var configs: [LLMConfig] = []
    private(set) var systemPrompts: [String] = []
    init(verdict: String) { self.verdict = verdict }

    func streamChat(
        config: LLMConfig,
        messages: [ChatMessage],
        tools _: [ToolSchema],
        logger _: NetworkLogger?,
        stepID _: String?,
        roleName _: String?
    ) -> AsyncThrowingStream<StreamEvent, Error> {
        callCount += 1
        configs.append(config)
        systemPrompts.append(messages.first { $0.role == .system }?.content ?? "")
        let text = verdict
        return AsyncThrowingStream { continuation in
            continuation.yield(StreamEvent(contentDelta: text))
            continuation.finish()
        }
    }
    func fetchModels(config _: LLMConfig, visionOnly _: Bool) async throws -> [LLMModelInfo] { [] }
}
