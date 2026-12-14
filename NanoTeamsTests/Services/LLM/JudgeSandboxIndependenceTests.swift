import XCTest

@testable import NanoTeams

/// Black-box acceptance tests verifying complete orthogonal independence between
/// Bash LLM judges (`judgeEnabled` / `bashJudgeEnabled`) and Seatbelt sandbox
/// restrictions (`sandboxEnabled` / `bashSandboxEnabled`) across all four state
/// combinations `(judgeEnabled: true/false × sandboxEnabled: true/false)`, plus
/// removal of legacy `BashRestrictionLevel.off`.
@MainActor
final class JudgeSandboxIndependenceTests: XCTestCase {

    private static let allCombinations: [(judgeEnabled: Bool, sandboxEnabled: Bool)] = [
        (true, true),
        (false, false),
        (true, false),
        (false, true),
    ]

    // MARK: - Helpers

    private func makePolicy(
        mode: BashExecutionMode = .auto,
        judgeEnabled: Bool = true,
        restrictionLevel: BashRestrictionLevel = .standard,
        allowRules: [String] = [],
        askRules: [String] = [],
        denyRules: [String] = [],
        sandboxEnabled: Bool = true,
        sandboxPermissions: BashSandboxPermissions = BashSandboxPermissions(),
        allowUnsandboxedFallback: Bool = false,
        judgeOverride: LLMOverride? = nil
    ) -> BashPolicy {
        var policy = BashPolicy(
            mode: mode,
            restrictionLevel: restrictionLevel,
            allowRules: allowRules,
            askRules: askRules,
            denyRules: denyRules,
            sandboxEnabled: sandboxEnabled,
            sandboxPermissions: sandboxPermissions,
            allowUnsandboxedFallback: allowUnsandboxedFallback,
            judgeOverride: judgeOverride
        )
        policy.judgeEnabled = judgeEnabled
        return policy
    }

    private func bashCall(_ command: String, providerID: String = "call_1") -> StepToolCall {
        StepToolCall(
            providerID: providerID,
            name: ToolNames.bash,
            argumentsJSON: "{\"command\":\"\(command)\"}"
        )
    }

    private func errorCode(_ json: String) -> String? {
        guard let data = json.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let err = obj["error"] as? [String: Any]
        else { return nil }
        return err["code"] as? String
    }

    private func isAllow(_ decision: BashPermissionDecision) -> Bool {
        decision == .allow
    }

    private func isDeny(_ decision: BashPermissionDecision) -> Bool {
        if case .deny = decision { return true }
        return false
    }

    private func isAsk(_ decision: BashPermissionDecision) -> Bool {
        if case .ask = decision { return true }
        return false
    }

    // MARK: - 1. BashPermissionService across all 4 combinations

    func testPermissionService_autoMode_respectsJudgeEnabledIndependentlyOfSandbox() {
        for combo in Self.allCombinations {
            let policy = makePolicy(
                mode: .auto,
                judgeEnabled: combo.judgeEnabled,
                allowRules: ["make"],
                askRules: ["npm"],
                denyRules: ["rm"],
                sandboxEnabled: combo.sandboxEnabled
            )
            let ctx = "judge=\(combo.judgeEnabled) sandbox=\(combo.sandboxEnabled)"

            // Deny rules and empty commands always deny regardless of judge/sandbox.
            XCTAssertTrue(
                isDeny(BashPermissionService.evaluate(command: "rm -rf build", policy: policy)),
                "deny rule must always block (\(ctx))"
            )
            XCTAssertTrue(
                isDeny(BashPermissionService.evaluate(command: "   ", policy: policy)),
                "empty command must always block (\(ctx))"
            )

            // Read-only and allow-listed commands always allow regardless of judge/sandbox.
            XCTAssertTrue(
                isAllow(BashPermissionService.evaluate(command: "ls -la", policy: policy)),
                "read-only must always allow (\(ctx))"
            )
            XCTAssertTrue(
                isAllow(BashPermissionService.evaluate(command: "make build", policy: policy)),
                "allow rule must always allow (\(ctx))"
            )

            // Ask rules and unknown commands route to `.ask` iff judgeEnabled == true.
            let unknownDecision = BashPermissionService.evaluate(command: "curl https://example.com", policy: policy)
            let askRuleDecision = BashPermissionService.evaluate(command: "npm publish", policy: policy)
            if combo.judgeEnabled {
                XCTAssertTrue(isAsk(unknownDecision), "unknown command must ask when judge ON (\(ctx))")
                XCTAssertTrue(isAsk(askRuleDecision), "ask rule must ask when judge ON (\(ctx))")
            } else {
                XCTAssertTrue(isAllow(unknownDecision), "unknown command must short-circuit to allow when judge OFF (\(ctx))")
                XCTAssertTrue(isAllow(askRuleDecision), "ask rule must short-circuit to allow when judge OFF (\(ctx))")
            }
        }
    }

    func testPermissionService_manualSemiAutomaticAndOff_unaffectedByJudgeOrSandbox() {
        for combo in Self.allCombinations {
            let ctx = "judge=\(combo.judgeEnabled) sandbox=\(combo.sandboxEnabled)"

            let manual = makePolicy(
                mode: .manual,
                judgeEnabled: combo.judgeEnabled,
                allowRules: ["make"],
                denyRules: ["rm"],
                sandboxEnabled: combo.sandboxEnabled
            )
            XCTAssertTrue(isAsk(BashPermissionService.evaluate(command: "make install", policy: manual)), ctx)
            XCTAssertTrue(isAsk(BashPermissionService.evaluate(command: "ls -la", policy: manual)), ctx)
            XCTAssertTrue(isAsk(BashPermissionService.evaluate(command: "make build", policy: manual)), ctx)
            XCTAssertTrue(isDeny(BashPermissionService.evaluate(command: "rm -rf /", policy: manual)), ctx)

            let semi = makePolicy(
                mode: .semiAutomatic,
                judgeEnabled: combo.judgeEnabled,
                allowRules: ["make"],
                denyRules: ["rm"],
                sandboxEnabled: combo.sandboxEnabled
            )
            XCTAssertTrue(isAsk(BashPermissionService.evaluate(command: "curl https://example.com", policy: semi)), ctx)
            XCTAssertTrue(isAllow(BashPermissionService.evaluate(command: "ls -la", policy: semi)), ctx)
            XCTAssertTrue(isAllow(BashPermissionService.evaluate(command: "make build", policy: semi)), ctx)
            XCTAssertTrue(isDeny(BashPermissionService.evaluate(command: "rm -rf /", policy: semi)), ctx)

            let off = makePolicy(
                mode: .off,
                judgeEnabled: combo.judgeEnabled,
                sandboxEnabled: combo.sandboxEnabled
            )
            XCTAssertTrue(isDeny(BashPermissionService.evaluate(command: "ls -la", policy: off)), ctx)
        }
    }

    // MARK: - 2. BashGate across all 4 combinations

    func testBashGate_autoMode_callsJudgeIffJudgeEnabled_regardlessOfSandbox() async {
        for combo in Self.allCombinations {
            let service = LLMExecutionService(repository: NTMSRepository())
            let delegate = MockLLMExecutionDelegate()
            delegate.snapshot = nil
            delegate.bashPolicy = makePolicy(
                mode: .auto,
                judgeEnabled: combo.judgeEnabled,
                denyRules: ["rm"],
                sandboxEnabled: combo.sandboxEnabled
            )
            service.attach(delegate: delegate)

            let ctx = "judge=\(combo.judgeEnabled) sandbox=\(combo.sandboxEnabled)"
            let task = NTMSTask(id: 1, title: "t", supervisorTask: "g", runs: [])

            // Non-read-only, non-denied command: hits judge iff judgeEnabled == true.
            let allowClient = CountingJudgeClient { _ in #"{"decision":"OK","reason":"safe"}"# }
            let allowResults = await service.gateBashCalls(
                resolvedToolCalls: [bashCall("npm run build")],
                allowedToolNames: [ToolNames.bash],
                stepID: "step1",
                taskID: 1,
                supervisorMode: .manual,
                task: task,
                client: allowClient,
                config: LLMConfig(),
                networkLogger: nil
            )
            XCTAssertTrue(allowResults.isEmpty, "approved/bypassed command must pass through (\(ctx))")
            XCTAssertEqual(allowClient.callCount, combo.judgeEnabled ? 1 : 0, ctx)
            if combo.judgeEnabled {
                XCTAssertEqual(
                    allowClient.systemPrompts,
                    [BashJudgeService.judgeSystemPrompt(policy: delegate.bashPolicy)],
                    ctx
                )
            }

            // When judge is ON, a DENY verdict blocks the command; when judge is OFF,
            // 0 LLM calls occur and the non-denied command passes through.
            let denyClient = CountingJudgeClient { _ in #"{"decision":"DENY","reason":"too risky"}"# }
            let denyResults = await service.gateBashCalls(
                resolvedToolCalls: [bashCall("npm run deploy")],
                allowedToolNames: [ToolNames.bash],
                stepID: "step1",
                taskID: 1,
                supervisorMode: .manual,
                task: task,
                client: denyClient,
                config: LLMConfig(),
                networkLogger: nil
            )
            if combo.judgeEnabled {
                XCTAssertEqual(denyClient.callCount, 1, ctx)
                XCTAssertEqual(denyResults[0]?.isError, true, ctx)
                XCTAssertEqual(errorCode(denyResults[0]?.outputJSON ?? ""), ToolErrorCode.bashDenied.rawValue, ctx)
            } else {
                XCTAssertEqual(denyClient.callCount, 0, ctx)
                XCTAssertTrue(denyResults.isEmpty, "judge OFF must not consult judge or deny (\(ctx))")
            }

            // Deny rules always block with 0 LLM calls across all 4 combinations.
            let staticDenyClient = CountingJudgeClient { _ in #"{"decision":"OK"}"# }
            let staticDenyResults = await service.gateBashCalls(
                resolvedToolCalls: [bashCall("rm -rf build")],
                allowedToolNames: [ToolNames.bash],
                stepID: "step1",
                taskID: 1,
                supervisorMode: .manual,
                task: task,
                client: staticDenyClient,
                config: LLMConfig(),
                networkLogger: nil
            )
            XCTAssertEqual(staticDenyClient.callCount, 0, ctx)
            XCTAssertEqual(errorCode(staticDenyResults[0]?.outputJSON ?? ""), ToolErrorCode.bashDenied.rawValue, ctx)
        }
    }

    func testBashGate_manualAndSemiAutomaticWithJudgeOff_stillRequireApproval() async {
        for mode in [BashExecutionMode.manual, BashExecutionMode.semiAutomatic] {
            for sandboxEnabled in [true, false] {
                let service = LLMExecutionService(repository: NTMSRepository())
                let delegate = MockLLMExecutionDelegate()
                delegate.snapshot = nil
                delegate.bashPolicy = makePolicy(
                    mode: mode,
                    judgeEnabled: false,
                    sandboxEnabled: sandboxEnabled
                )
                service.attach(delegate: delegate)

                let client = CountingJudgeClient { _ in #"{"decision":"OK"}"# }
                let task = NTMSTask(id: 1, title: "t", supervisorTask: "g", runs: [])
                let results = await service.gateBashCalls(
                    resolvedToolCalls: [bashCall("make install")],
                    allowedToolNames: [ToolNames.bash],
                    stepID: "step1",
                    taskID: 1,
                    supervisorMode: .autonomous,
                    task: task,
                    client: client,
                    config: LLMConfig(),
                    networkLogger: nil
                )
                let ctx = "mode=\(mode) sandbox=\(sandboxEnabled)"
                XCTAssertEqual(client.callCount, 0, ctx)
                XCTAssertEqual(
                    errorCode(results[0]?.outputJSON ?? ""),
                    ToolErrorCode.approvalUnavailable.rawValue,
                    "judgeEnabled=false must not auto-allow in \(mode) (\(ctx))"
                )
            }
        }
    }

    // MARK: - 3. BashAdviceService across all 4 combinations

    func testBashAdviceService_acrossAllFourCombinations() async {
        for combo in Self.allCombinations {
            let client = CountingJudgeClient { userPrompt in
                userPrompt.contains("whether it is safe")
                    ? "Runs a build step inside the project."
                    : #"{"decision":"DENY","reason":"modifies build output"}"#
            }
            let policy = makePolicy(
                mode: .auto,
                judgeEnabled: combo.judgeEnabled,
                restrictionLevel: .strict,
                sandboxEnabled: combo.sandboxEnabled,
                judgeOverride: LLMOverride(modelName: "dedicated-judge-model")
            )
            let advices = await BashAdviceService.advise(
                commands: ["make install", "npm test"],
                workingDirectories: [nil, nil],
                policy: policy,
                config: LLMConfig(modelName: "active-role-model"),
                client: client
            )
            let ctx = "judge=\(combo.judgeEnabled) sandbox=\(combo.sandboxEnabled)"

            XCTAssertEqual(advices.count, 2, ctx)
            XCTAssertEqual(advices.map(\.id), [0, 1], ctx)
            XCTAssertEqual(advices.map(\.command), ["make install", "npm test"], ctx)
            XCTAssertEqual(client.callCount, 4, "2 commands × (judge + explain) (\(ctx))")
            var expectedPolicy = policy
            if !combo.judgeEnabled {
                expectedPolicy.restrictionLevel = .standard
                expectedPolicy.judgeOverride = nil
            }
            let expectedJudgeSystem = BashJudgeService.judgeSystemPrompt(policy: expectedPolicy)
            let expectedExplainSystem = BashExplainService.explainSystemPrompt(policy: expectedPolicy)
            XCTAssertEqual(
                client.systemPrompts,
                [expectedJudgeSystem, expectedExplainSystem, expectedJudgeSystem, expectedExplainSystem],
                ctx
            )
            let expectedModel = combo.judgeEnabled ? "dedicated-judge-model" : "active-role-model"
            XCTAssertEqual(
                client.modelNames,
                Array(repeating: expectedModel, count: 4),
                "judgeOverride applies only when judgeEnabled == true (\(ctx))"
            )
            for advice in advices {
                XCTAssertFalse(advice.allowed, ctx)
                XCTAssertEqual(advice.reason, "modifies build output", ctx)
                XCTAssertEqual(advice.explanation, "Runs a build step inside the project.", ctx)
            }
        }
    }

    // MARK: - 4. Judge & Explain System Prompts Decoupled from Sandbox Permissions When Sandbox Off

    func testJudgeAndExplainPrompts_sandboxOff_ignoreAllSandboxPermissions() {
        let baseline = makePolicy(
            judgeEnabled: true,
            sandboxEnabled: false,
            sandboxPermissions: BashSandboxPermissions()
        )
        let baselineConfinement = BashJudgeService.sandboxConfinementDescription(policy: baseline)
        let baselineJudgePrompt = BashJudgeService.judgeSystemPrompt(policy: baseline)
        let baselineExplainPrompt = BashExplainService.explainSystemPrompt(policy: baseline)

        XCTAssertTrue(baselineConfinement.lowercased().contains("no filesystem sandbox"))
        XCTAssertFalse(baselineConfinement.contains("INTENDED access policy"))
        XCTAssertFalse(baselineConfinement.contains("Nothing enforces this"))
        XCTAssertFalse(baselineConfinement.contains("outside the intended policy"))
        XCTAssertFalse(baselineJudgePrompt.contains("INTENDED access policy"))
        XCTAssertFalse(baselineExplainPrompt.contains("INTENDED access policy"))

        let permissionVariants: [BashSandboxPermissions] = [
            BashSandboxPermissions(workFolderWrite: false, tempWrite: false),
            BashSandboxPermissions(everythingElseWrite: true),
            BashSandboxPermissions(credentialRead: true),
            BashSandboxPermissions(homeWrite: true, everythingElseWrite: true),
            BashSandboxPermissions(
                workFolderRead: false,
                tempRead: false,
                credentialRead: true,
                homeRead: false,
                everythingElseRead: false
            ),
        ]

        for perms in permissionVariants {
            let mutated = makePolicy(
                judgeEnabled: true,
                sandboxEnabled: false,
                sandboxPermissions: perms
            )
            XCTAssertEqual(
                BashJudgeService.sandboxConfinementDescription(policy: mutated),
                baselineConfinement,
                "sandboxEnabled == false must not read sandboxPermissions: \(perms)"
            )
            XCTAssertEqual(
                BashJudgeService.judgeSystemPrompt(policy: mutated),
                baselineJudgePrompt,
                "judgeSystemPrompt must be identical regardless of sandboxPermissions when sandbox OFF: \(perms)"
            )
            XCTAssertEqual(
                BashExplainService.explainSystemPrompt(policy: mutated),
                baselineExplainPrompt,
                "explainSystemPrompt must be identical regardless of sandboxPermissions when sandbox OFF: \(perms)"
            )
        }
    }

    func testJudgeAndExplainPrompts_sandboxOn_reflectPermissionsAndIgnoreJudgeEnabled() {
        let judgeOn = makePolicy(
            judgeEnabled: true,
            sandboxEnabled: true,
            sandboxPermissions: BashSandboxPermissions()
        )
        let judgeOff = makePolicy(
            judgeEnabled: false,
            sandboxEnabled: true,
            sandboxPermissions: BashSandboxPermissions()
        )

        XCTAssertEqual(
            BashJudgeService.sandboxConfinementDescription(policy: judgeOn),
            BashJudgeService.sandboxConfinementDescription(policy: judgeOff)
        )
        XCTAssertEqual(
            BashJudgeService.judgeSystemPrompt(policy: judgeOn),
            BashJudgeService.judgeSystemPrompt(policy: judgeOff)
        )
        XCTAssertEqual(
            BashExplainService.explainSystemPrompt(policy: judgeOn),
            BashExplainService.explainSystemPrompt(policy: judgeOff)
        )

        let broadWrite = makePolicy(
            judgeEnabled: true,
            sandboxEnabled: true,
            sandboxPermissions: BashSandboxPermissions(everythingElseWrite: true)
        )
        XCTAssertNotEqual(
            BashJudgeService.judgeSystemPrompt(policy: broadWrite),
            BashJudgeService.judgeSystemPrompt(policy: judgeOn)
        )
        XCTAssertNotEqual(
            BashExplainService.explainSystemPrompt(policy: broadWrite),
            BashExplainService.explainSystemPrompt(policy: judgeOn)
        )
    }

    // MARK: - 5. SeatbeltSandbox & BashTool across all 4 combinations

    func testSeatbeltSandboxAndBashTool_activeIffSandboxEnabled_unaffectedByJudgeEnabled() async throws {
        let fm = FileManager.default
        let workDir = fm.temporaryDirectory
            .appendingPathComponent("JudgeSandboxIndependence-\(UUID().uuidString)", isDirectory: true)
            .standardizedFileURL
        try fm.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: workDir) }

        let readOnlyPermissions = BashSandboxPermissions(workFolderWrite: false, tempWrite: false)

        // Profile generation depends only on sandbox permissions, never judgeEnabled.
        let profileJudgeOn = SeatbeltSandbox.profile(
            workFolderRoot: workDir,
            permissions: makePolicy(judgeEnabled: true, sandboxEnabled: true, sandboxPermissions: readOnlyPermissions).sandbox.permissions
        )
        let profileJudgeOff = SeatbeltSandbox.profile(
            workFolderRoot: workDir,
            permissions: makePolicy(judgeEnabled: false, sandboxEnabled: true, sandboxPermissions: readOnlyPermissions).sandbox.permissions
        )
        XCTAssertEqual(profileJudgeOn, profileJudgeOff)

        let tool = BashTool(
            workFolderRoot: workDir,
            resolver: SandboxPathResolver(workFolderRoot: workDir),
            fileManager: .default
        )

        let hasSandboxExec = fm.isExecutableFile(atPath: BashConstants.sandboxExecPath)

        for combo in Self.allCombinations {
            if combo.sandboxEnabled && !hasSandboxExec {
                continue
            }
            let policy = makePolicy(
                mode: .auto,
                judgeEnabled: combo.judgeEnabled,
                sandboxEnabled: combo.sandboxEnabled,
                sandboxPermissions: readOnlyPermissions
            )
            XCTAssertEqual(policy.sandbox.enabled, combo.sandboxEnabled)

            let context = ToolExecutionContext(
                workFolderRoot: workDir,
                taskID: 1,
                runID: 0,
                roleID: "r",
                bashSandbox: policy.sandbox
            )

            let probeName = "probe_\(combo.judgeEnabled)_\(combo.sandboxEnabled).txt"
            let result = await tool.handle(
                context: context,
                args: ["command": "echo OK > \(probeName)"]
            )
            let json = (try? JSONSerialization.jsonObject(with: Data(result.outputJSON.utf8)) as? [String: Any]) ?? [:]
            let data = json["data"] as? [String: Any] ?? [:]
            let ctx = "judge=\(combo.judgeEnabled) sandbox=\(combo.sandboxEnabled)"

            XCTAssertEqual(data["sandboxed"] as? Bool, combo.sandboxEnabled, ctx)
            if combo.sandboxEnabled {
                XCTAssertNotEqual(data["exit_code"] as? Int, 0, "sandbox must block write (\(ctx))")
                XCTAssertFalse(
                    fm.fileExists(atPath: workDir.appendingPathComponent(probeName).path),
                    "sandboxed command must not create file (\(ctx))"
                )
            } else {
                XCTAssertEqual(data["exit_code"] as? Int, 0, "unsandboxed command must run unconfined (\(ctx))")
                XCTAssertTrue(
                    fm.fileExists(atPath: workDir.appendingPathComponent(probeName).path),
                    "unsandboxed command must write file (\(ctx))"
                )
            }
        }
        if !hasSandboxExec {
            throw XCTSkip("sandbox-exec unavailable on this host — skipped sandboxEnabled=true BashTool assertions")
        }
    }

    // MARK: - 6. PlanningPhasePolicy & withWritesDisabled() admission

    func testPlanningPhaseAdmission_dependsOnSandboxEnabledAndNotJudgeEnabled() async {
        let tools: [ToolSchema] = [
            ToolSchema(name: ToolNames.updateScratchpad, description: "Scratchpad", parameters: .object(properties: [:])),
            ToolSchema(name: ToolNames.search, description: "Search", parameters: .object(properties: [:])),
            ToolSchema(name: ToolNames.bash, description: "Shell", parameters: .object(properties: [:])),
        ]
        let role = TeamRoleDefinition(
            id: "test_step",
            name: "Software Engineer",
            prompt: "",
            toolIDs: [],
            usePlanningPhase: true,
            dependencies: RoleDependencies(requiredArtifacts: [], producesArtifacts: ["Notes"])
        )

        for mode in [BashExecutionMode.auto, BashExecutionMode.semiAutomatic] {
            for combo in Self.allCombinations {
                let service = LLMExecutionService(repository: NTMSRepository())
                let delegate = MockLLMExecutionDelegate()
                let step = StepExecution(id: "test_step", role: .softwareEngineer, title: "Notes", status: .running)
                let task = NTMSTask(id: 0, title: "Test", supervisorTask: "goal", runs: [Run(id: 0, steps: [step])])
                delegate.taskToMutate = task
                delegate.bashPolicy = makePolicy(
                    mode: mode,
                    judgeEnabled: combo.judgeEnabled,
                    sandboxEnabled: combo.sandboxEnabled
                )
                service.attach(delegate: delegate)
                service._testRegisterStepTask(stepID: step.id, taskID: task.id)

                var conversation = [
                    ChatMessage(role: .system, content: "You are Software Engineer."),
                    ChatMessage(role: .user, content: "Build the thing"),
                ]
                let auth = await service.applyPlanningPhase(
                    stepID: step.id,
                    taskID: task.id,
                    tools: tools,
                    step: step,
                    team: nil,
                    conversationMessages: &conversation,
                    roleDefinition: role
                )

                let ctx = "mode=\(mode) judge=\(combo.judgeEnabled) sandbox=\(combo.sandboxEnabled)"
                XCTAssertEqual(auth.allowed.contains(ToolNames.bash), combo.sandboxEnabled, ctx)
                XCTAssertEqual(auth.withheldByPhase.contains(ToolNames.bash), !combo.sandboxEnabled, ctx)
                let brief = conversation.last?.content ?? ""
                XCTAssertEqual(brief.contains(ToolNames.bash), combo.sandboxEnabled, ctx)
            }
        }
    }

    func testBashPolicyWithWritesDisabled_preservesJudgeEnabledAndDisablesWrites() {
        for combo in Self.allCombinations {
            let policy = makePolicy(
                mode: .auto,
                judgeEnabled: combo.judgeEnabled,
                restrictionLevel: .strict,
                sandboxEnabled: combo.sandboxEnabled,
                sandboxPermissions: BashSandboxPermissions(
                    workFolderWrite: true,
                    tempWrite: true,
                    homeWrite: true,
                    everythingElseWrite: true
                ),
                allowUnsandboxedFallback: true
            )
            let narrowed = policy.withWritesDisabled()
            XCTAssertEqual(narrowed.judgeEnabled, combo.judgeEnabled)
            XCTAssertEqual(narrowed.sandboxEnabled, combo.sandboxEnabled)
            XCTAssertEqual(narrowed.restrictionLevel, .strict)
            XCTAssertFalse(narrowed.allowUnsandboxedFallback)
            XCTAssertFalse(narrowed.sandboxPermissions.workFolderWrite)
            XCTAssertFalse(narrowed.sandboxPermissions.tempWrite)
            XCTAssertFalse(narrowed.sandboxPermissions.homeWrite)
            XCTAssertFalse(narrowed.sandboxPermissions.everythingElseWrite)
        }
    }

    // MARK: - 7. StoreConfiguration independence & bashJudgeIsActive

    func testStoreConfiguration_togglingJudgeAndSandboxIsOrthogonal() {
        let storage = InMemoryConfigurationStorage()
        let config = StoreConfiguration(storage: storage)

        XCTAssertEqual(config.bashJudgeEnabled, BashConstants.defaultJudgeEnabled)
        XCTAssertEqual(config.bashSandboxEnabled, BashConstants.defaultSandboxEnabled)

        let customPermissions = BashSandboxPermissions(
            workFolderWrite: false,
            credentialRead: true,
            everythingElseWrite: true
        )
        let customOverride = LLMOverride(baseURLString: "http://127.0.0.1:9999", modelName: "judge-model")
        config.bashSandboxPermissions = customPermissions
        config.bashAllowUnsandboxedFallback = true
        config.bashRestrictionLevel = .strict
        config.bashJudgeLLMOverride = customOverride

        // Toggling bashJudgeEnabled leaves all sandbox settings unchanged.
        config.bashJudgeEnabled = false
        XCTAssertTrue(config.bashSandboxEnabled)
        XCTAssertEqual(config.bashSandboxPermissions, customPermissions)
        XCTAssertTrue(config.bashAllowUnsandboxedFallback)
        XCTAssertFalse(config.bashPolicy.judgeEnabled)
        XCTAssertTrue(config.bashPolicy.sandboxEnabled)
        XCTAssertEqual(config.bashPolicy.sandboxPermissions, customPermissions)
        XCTAssertTrue(config.bashPolicy.allowUnsandboxedFallback)

        // Persists across reload without altering sandbox.
        let reloadedAfterJudgeOff = StoreConfiguration(storage: storage)
        XCTAssertFalse(reloadedAfterJudgeOff.bashJudgeEnabled)
        XCTAssertTrue(reloadedAfterJudgeOff.bashSandboxEnabled)
        XCTAssertEqual(reloadedAfterJudgeOff.bashSandboxPermissions, customPermissions)
        XCTAssertTrue(reloadedAfterJudgeOff.bashAllowUnsandboxedFallback)

        // Re-enable judge, then toggle bashSandboxEnabled — leaves all judge settings unchanged.
        config.bashJudgeEnabled = true
        config.bashSandboxEnabled = false
        XCTAssertTrue(config.bashJudgeEnabled)
        XCTAssertEqual(config.bashRestrictionLevel, .strict)
        XCTAssertEqual(config.bashJudgeLLMOverride, customOverride)
        XCTAssertTrue(config.bashPolicy.judgeEnabled)
        XCTAssertFalse(config.bashPolicy.sandboxEnabled)
        XCTAssertEqual(config.bashPolicy.restrictionLevel, .strict)
        XCTAssertEqual(config.bashPolicy.judgeOverride, customOverride)

        let reloadedAfterSandboxOff = StoreConfiguration(storage: storage)
        XCTAssertTrue(reloadedAfterSandboxOff.bashJudgeEnabled)
        XCTAssertFalse(reloadedAfterSandboxOff.bashSandboxEnabled)
        XCTAssertEqual(reloadedAfterSandboxOff.bashRestrictionLevel, .strict)
        XCTAssertEqual(reloadedAfterSandboxOff.bashJudgeLLMOverride, customOverride)

        // Reset restores defaults independently.
        config.resetToDefaults()
        XCTAssertEqual(config.bashJudgeEnabled, BashConstants.defaultJudgeEnabled)
        XCTAssertEqual(config.bashSandboxEnabled, BashConstants.defaultSandboxEnabled)
        let reloadedAfterReset = StoreConfiguration(storage: storage)
        XCTAssertEqual(reloadedAfterReset.bashJudgeEnabled, BashConstants.defaultJudgeEnabled)
        XCTAssertEqual(reloadedAfterReset.bashSandboxEnabled, BashConstants.defaultSandboxEnabled)
    }

    func testStoreConfiguration_bashJudgeIsActive_tracksModeAndJudgeEnabledOnly() {
        let base = "http://127.0.0.1:1234"
        let storage = InMemoryConfigurationStorage()
        let config = StoreConfiguration(storage: storage)
        config.llmBaseURLString = base
        config.llmModelName = "global-model"
        config.bashJudgeLLMOverride = LLMOverride(modelName: "judge-model")

        for mode in BashExecutionMode.allCases {
            for combo in Self.allCombinations {
                config.bashMode = mode
                config.bashJudgeEnabled = combo.judgeEnabled
                config.bashSandboxEnabled = combo.sandboxEnabled
                let expectedActive = (mode != .off) && combo.judgeEnabled
                XCTAssertEqual(
                    config.referencesModel("judge-model", base: base),
                    expectedActive,
                    "mode=\(mode) judge=\(combo.judgeEnabled) sandbox=\(combo.sandboxEnabled)"
                )
            }
        }
    }

    // MARK: - 8. No backward compatibility for legacy BashRestrictionLevel.off

    func testBashRestrictionLevel_legacyOffRemovedWithNoBackwardCompatibility() throws {
        XCTAssertNil(BashRestrictionLevel(rawValue: "off"))
        XCTAssertEqual(BashRestrictionLevel.allCases, [.permissive, .standard, .strict])

        XCTAssertThrowsError(
            try JSONDecoder().decode(BashRestrictionLevel.self, from: Data(#""off""#.utf8)),
            "legacy \"off\" raw value must not decode as BashRestrictionLevel"
        ) { error in
            XCTAssertTrue(error is DecodingError, "expected DecodingError, got \(error)")
        }

        XCTAssertThrowsError(
            try JSONDecoder().decode(BashPolicy.self, from: Data(#"{"restrictionLevel":"off"}"#.utf8)),
            "legacy {\"restrictionLevel\":\"off\"} must throw DecodingError"
        ) { error in
            XCTAssertTrue(error is DecodingError, "expected DecodingError, got \(error)")
        }

        // In StoreConfiguration, an unrecognised legacy `"off"` stored under
        // bashRestrictionLevel falls back to `.standard` without turning off bashJudgeEnabled.
        let storage = InMemoryConfigurationStorage()
        storage.set("off", forKey: UserDefaultsKeys.bashRestrictionLevel)
        let config = StoreConfiguration(storage: storage)
        XCTAssertEqual(config.bashRestrictionLevel, BashConstants.defaultRestrictionLevel)
        XCTAssertTrue(config.bashJudgeEnabled)
    }

    // MARK: - 9. Cross-subsystem 2×2 independence (Bash × Computer Use × MCP)

    func testComputerUse2x2Independence_judgeEnabledVsRestrictions() {
        for judgeEnabled in [true, false] {
            for hasRestrictions in [false, true] {
                let policy = ComputerUsePolicy(
                    mode: .auto,
                    judgeEnabled: judgeEnabled,
                    restrictionLevel: .standard,
                    targetAppAllowlist: hasRestrictions ? ["TextEdit"] : [],
                    blockedTypingPatterns: hasRestrictions ? ["sudo"] : [],
                    blockedKeyCombos: hasRestrictions ? ["command+q"] : []
                )
                let ctx = "cuJudge=\(judgeEnabled) hasRestrictions=\(hasRestrictions)"

                // Restrictions always block regardless of judgeEnabled.
                if hasRestrictions {
                    let blockedByPattern = ComputerUsePermissionService.evaluate(
                        ComputerUseEvalInput(
                            action: .typeText(text: "sudo rm -rf /", target: "TextEdit"),
                            isSelfTarget: false,
                            targetAllowedByAllowlist: true,
                            sessionPreApproved: false,
                            clickInBounds: nil,
                            captureAlreadyOccurredThisRun: true
                        ),
                        policy: policy
                    )
                    XCTAssertTrue({
                        if case .deny = blockedByPattern { return true }
                        return false
                    }(), "blocked typing pattern must deny regardless of judgeEnabled (\(ctx))")

                    let blockedByAllowlist = ComputerUsePermissionService.evaluate(
                        ComputerUseEvalInput(
                            action: .typeText(text: "hello", target: "Terminal"),
                            isSelfTarget: false,
                            targetAllowedByAllowlist: false,
                            sessionPreApproved: false,
                            clickInBounds: nil,
                            captureAlreadyOccurredThisRun: true
                        ),
                        policy: policy
                    )
                    XCTAssertTrue({
                        if case .deny = blockedByAllowlist { return true }
                        return false
                    }(), "allowlist must deny regardless of judgeEnabled (\(ctx))")
                }

                // Non-restricted action in .auto asks judge iff judgeEnabled == true.
                let allowedTargetDecision = ComputerUsePermissionService.evaluate(
                    ComputerUseEvalInput(
                        action: .typeText(text: "hello", target: "TextEdit"),
                        isSelfTarget: false,
                        targetAllowedByAllowlist: true,
                        sessionPreApproved: false,
                        clickInBounds: nil,
                        captureAlreadyOccurredThisRun: true
                    ),
                    policy: policy
                )
                if judgeEnabled {
                    XCTAssertTrue({
                        if case .ask = allowedTargetDecision { return true }
                        return false
                    }(), "auto with judge ON must ask judge (\(ctx))")
                } else {
                    XCTAssertEqual(allowedTargetDecision, .allow, "auto with judge OFF must allow non-restricted action (\(ctx))")
                }
            }
        }
    }

    func testMCP2x2Independence_judgeEnabledVsPinningAndTrusted() {
        let annotations = MCPToolAnnotations(title: nil, stated: [:])
        let pin = MCPToolPin(
            toolName: "write_note",
            hash: "hash1",
            approvedAt: Date(),
            alwaysAllow: false
        )
        for judgeEnabled in [true, false] {
            for pinnedValid in [true, false] {
                let liveHash = pinnedValid ? "hash1" : "hash_changed"
                let decision = MCPPermissionService.evaluate(
                    approvalMode: .auto,
                    judgeEnabled: judgeEnabled,
                    serverTrusted: false,
                    annotations: annotations,
                    pin: pin,
                    liveHash: liveHash,
                    priorServerNames: [],
                    targetServerName: "Desk"
                )
                let ctx = "mcpJudge=\(judgeEnabled) pinnedValid=\(pinnedValid)"
                if !pinnedValid {
                    XCTAssertTrue({
                        if case .deny = decision { return true }
                        return false
                    }(), "rug-pull / hash mismatch must deny regardless of judgeEnabled (\(ctx))")
                } else if judgeEnabled {
                    XCTAssertTrue({
                        if case .ask = decision { return true }
                        return false
                    }(), "auto with judge ON must ask judge (\(ctx))")
                } else {
                    XCTAssertTrue({
                        if case .allow = decision { return true }
                        return false
                    }(), "auto with judge OFF must allow pinned tool (\(ctx))")
                }
            }
        }
    }

    func testCrossSubsystemIndependence_storeConfigurationSlotsStayIsolated() {
        let base = "http://127.0.0.1:1234"
        let storage = InMemoryConfigurationStorage()
        let config = StoreConfiguration(storage: storage)
        config.llmBaseURLString = base
        config.llmModelName = "global-model"

        config.bashMode = .auto
        config.bashJudgeEnabled = true
        config.bashSandboxEnabled = true
        config.bashJudgeLLMOverride = LLMOverride(modelName: "bash-judge-model")

        config.computerUseMode = .auto
        config.computerUseJudgeEnabled = true
        config.computerUseJudgeLLMOverride = LLMOverride(modelName: "cu-judge-model")

        // Disabling Bash judge does not disable Computer Use judge or Bash sandbox.
        config.bashJudgeEnabled = false
        XCTAssertTrue(config.bashSandboxEnabled)
        XCTAssertTrue(config.computerUseJudgeEnabled)
        XCTAssertFalse(config.referencesModel("bash-judge-model", base: base))
        XCTAssertTrue(config.referencesModel("cu-judge-model", base: base))

        // Disabling Computer Use judge does not affect Bash judge or sandbox.
        config.bashJudgeEnabled = true
        config.computerUseJudgeEnabled = false
        XCTAssertTrue(config.bashJudgeEnabled)
        XCTAssertTrue(config.bashSandboxEnabled)
        XCTAssertTrue(config.referencesModel("bash-judge-model", base: base))
        XCTAssertFalse(config.referencesModel("cu-judge-model", base: base))

        // Disabling Bash sandbox leaves both judges untouched.
        config.computerUseJudgeEnabled = true
        config.bashSandboxEnabled = false
        XCTAssertTrue(config.bashJudgeEnabled)
        XCTAssertTrue(config.computerUseJudgeEnabled)
        XCTAssertTrue(config.referencesModel("bash-judge-model", base: base))
        XCTAssertTrue(config.referencesModel("cu-judge-model", base: base))
    }
}

// MARK: - Counting / Scripted Judge Client

private final class CountingJudgeClient: LLMClient, @unchecked Sendable {
    private let lock = NSLock()
    private let respond: @Sendable (String) -> String
    private var _callCount = 0
    private var _systemPrompts: [String] = []
    private var _modelNames: [String] = []

    init(respond: @escaping @Sendable (String) -> String) {
        self.respond = respond
    }

    var callCount: Int {
        lock.withLock { _callCount }
    }

    var systemPrompts: [String] {
        lock.withLock { _systemPrompts }
    }

    var modelNames: [String] {
        lock.withLock { _modelNames }
    }

    func streamChat(
        config: LLMConfig,
        messages: [ChatMessage],
        tools _: [ToolSchema],
        logger _: NetworkLogger?,
        stepID _: String?,
        roleName _: String?
    ) -> AsyncThrowingStream<StreamEvent, Error> {
        lock.withLock {
            _callCount += 1
            _systemPrompts.append(messages.first { $0.role == .system }?.content ?? "")
            _modelNames.append(config.modelName)
        }
        let text = respond(messages.last?.content ?? "")
        return AsyncThrowingStream { continuation in
            continuation.yield(StreamEvent(contentDelta: text))
            continuation.finish()
        }
    }

    func fetchModels(config _: LLMConfig, visionOnly _: Bool) async throws -> [LLMModelInfo] { [] }
}
