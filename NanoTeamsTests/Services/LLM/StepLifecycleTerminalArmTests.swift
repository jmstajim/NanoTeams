import XCTest

@testable import NanoTeams

/// The terminal arms of `startStepExecution`'s tool loop, driven end-to-end
/// through the REAL pipeline (stub client → real streaming → real `ToolRuntime`
/// → real completion), with no network and a temp work folder.
///
/// Every arm follows the same three-beat contract — persist the wire transcript,
/// persist the token usage, then complete — and the ORDER is load-bearing: the
/// transcript is what `ConversationReplay` replays on re-entry, so a completion
/// that lands before the persist leaves the next run rebuilding from the lossy
/// display record. The `.toolFailure` arm and the outer catch arms are already
/// covered elsewhere; `.completed` and `.needsSupervisorInput` were not.
@MainActor
final class StepLifecycleTerminalArmTests: XCTestCase {

    private var service: LLMExecutionService!
    private var mockDelegate: MockLLMExecutionDelegate!
    private var tempDir: URL!

    private let stepID = "swe"
    private let taskID = 33

    override func setUp() async throws {
        try await super.setUp()
        MonotonicClock.shared.reset()
        service = LLMExecutionService(repository: NTMSRepository())
        service.retryDelaySeconds = 1
        mockDelegate = MockLLMExecutionDelegate()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lifecycle-\(UUID().uuidString)", isDirectory: true)
            .standardizedFileURL
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        mockDelegate.workFolderURL = tempDir
        service.attach(delegate: mockDelegate)
    }

    override func tearDown() async throws {
        if let tempDir { try? FileManager.default.removeItem(at: tempDir) }
        tempDir = nil
        mockDelegate = nil
        service = nil
        try await super.tearDown()
    }

    // MARK: - .completed

    /// A producing role that submits its expected artifact auto-completes.
    /// `checkArtifactCompleteness` is the only producer of `.completed`, so this
    /// is the arm every pipeline step exits through on success.
    func testCompleted_expectedArtifactSubmitted_persistsTranscriptThenCompletes() async throws {
        seed(producesArtifacts: ["Design Spec"])
        let client = ScriptedToolCallClient(script: [
            .toolCall(name: ToolNames.createArtifact,
                      argumentsJSON: #"{"name":"Design Spec","content":"the spec"}"#),
        ])
        attach(client)

        service.startStepExecution(
            stepID: stepID, taskID: taskID, task: mockDelegate.taskToMutate!,
            runIndex: 0, stepIndex: 0)
        try await waitUntil { self.step()?.status == .done }

        let s = step()
        XCTAssertEqual(s?.artifacts.map(\.name), ["Design Spec"],
                       "the deliverable must be on the step, not just on disk")
        XCTAssertFalse(s?.wireTranscript.isEmpty ?? true,
                       "the wire transcript must be persisted BEFORE completing — it is what a "
                           + "later revision replays instead of rebuilding from the display record")
        XCTAssertNil(s?.supervisorQuestion,
                     "a completed step must not also be parked for input")
    }

    /// Completion is gated on the FULL expected set. A role that submits one of
    /// two artifacts must keep going — auto-completing there would strand every
    /// downstream role waiting on the artifact that never arrived.
    func testCompleted_partialArtifactSet_doesNotComplete() async throws {
        seed(producesArtifacts: ["Design Spec", "Research Report"])
        let client = ScriptedToolCallClient(script: [
            .toolCall(name: ToolNames.createArtifact,
                      argumentsJSON: #"{"name":"Design Spec","content":"partial"}"#),
            .hang,
        ])
        attach(client)

        service.startStepExecution(
            stepID: stepID, taskID: taskID, task: mockDelegate.taskToMutate!,
            runIndex: 0, stepIndex: 0)
        try await waitUntil { self.step()?.artifacts.count == 1 }

        XCTAssertNotEqual(step()?.status, .done,
                          "one of two expected artifacts must not complete the step")
        await service.cancelStepExecution(stepID: stepID, taskID: taskID)
    }

    // MARK: - .needsSupervisorInput

    /// `ask_supervisor` in a manual-mode team parks the step with the question
    /// recorded. The question is the ONLY thing the composer and the Quick
    /// Capture overlay can render, so losing it wedges the run with no visible
    /// prompt to answer.
    func testNeedsSupervisorInput_askSupervisor_parksWithTheQuestionRecorded() async throws {
        seed(producesArtifacts: [], extraTools: [ToolNames.askSupervisor])
        let client = ScriptedToolCallClient(script: [
            .toolCall(name: ToolNames.askSupervisor,
                      argumentsJSON: #"{"question":"Which database should I use?"}"#),
        ])
        attach(client)

        service.startStepExecution(
            stepID: stepID, taskID: taskID, task: mockDelegate.taskToMutate!,
            runIndex: 0, stepIndex: 0)
        try await waitUntil { self.step()?.status == .needsSupervisorInput }

        let s = step()
        XCTAssertEqual(s?.supervisorQuestion, "Which database should I use?")
        XCTAssertEqual(s?.needsSupervisorInput, true)
        XCTAssertFalse(s?.supervisorAnswerPendingDelivery ?? true,
                       "a fresh park must not claim an undelivered answer — that flag is what "
                           + "makes the re-entry append an ask_supervisor envelope")
        XCTAssertFalse(s?.wireTranscript.isEmpty ?? true,
                       "the transcript must be persisted so answering continues the SAME conversation")
        XCTAssertNotEqual(s?.status, .failed,
                          "a successful park must not fall through to the persist-failure arm")
    }

    /// The park must NOT auto-answer in manual mode — that is the whole
    /// distinction between `.manual` and `.autonomous`.
    func testNeedsSupervisorInput_manualMode_recordsNoAnswer() async throws {
        seed(producesArtifacts: [], extraTools: [ToolNames.askSupervisor])
        attach(ScriptedToolCallClient(script: [
            .toolCall(name: ToolNames.askSupervisor, argumentsJSON: #"{"question":"q?"}"#),
        ]))

        service.startStepExecution(
            stepID: stepID, taskID: taskID, task: mockDelegate.taskToMutate!,
            runIndex: 0, stepIndex: 0)
        try await waitUntil { self.step()?.status == .needsSupervisorInput }

        XCTAssertNil(step()?.supervisorAnswer,
                     "manual mode must wait for the human, not synthesize an answer")
    }

    /// Defense-in-depth arm: if the question fails to PERSIST, the step must be
    /// failed rather than returned from silently. A silent return leaves the
    /// engine pinned at `.needsSupervisorInput` with no question on the step —
    /// nothing to answer, nothing to resume, and no error anywhere.
    ///
    /// The failure is engineered the way it happens in production: the step's run
    /// is no longer the latest one (a recurrence fire or a restart appended a new
    /// run while this step's loop was still unwinding), so
    /// `setNeedsSupervisorInput`'s `runs.last`-scoped closure finds nothing to
    /// write and reports `false` even though `mutateTask` itself persisted.
    func testNeedsSupervisorInput_persistFails_failsTheStepInsteadOfParkingSilently() async throws {
        seedStepBehindANewerRun(extraTools: [ToolNames.askSupervisor])
        attach(ScriptedToolCallClient(script: [
            .toolCall(name: ToolNames.askSupervisor, argumentsJSON: #"{"question":"q?"}"#),
        ]))

        service.startStepExecution(
            stepID: stepID, taskID: taskID, task: mockDelegate.taskToMutate!,
            runIndex: 0, stepIndex: 0)
        try await waitUntil {
            self.mockDelegate.clearStreamingPreviewCalls.contains(self.stepID)
        }

        XCTAssertTrue(mockDelegate.notifyQueuedMessageBackstopCalls.isEmpty,
                      "the backstop fires only on a SUCCESSFUL park — premise: this park failed")
        XCTAssertTrue(mockDelegate.clearStreamingPreviewCalls.contains(stepID),
                      "the failure arm must run step completion, not return silently")
        let parked = mockDelegate.taskToMutate?.runs[0].steps[0]
        XCTAssertNotEqual(parked?.status, .needsSupervisorInput,
                          "a step whose question never persisted must not be left claiming to wait for one")
    }

    // MARK: - .toolFailure

    /// The failure arm, engineered the way the sibling persist-failure test is: the step's run
    /// is no longer the latest one, so the cap's escalation finds nothing to write and reports
    /// `false`, and the loop ends through `.toolFailure` — the step COMPLETES (preview
    /// cleared) instead of parking or returning silently. The cap here is the non-productive
    /// one: measured 2026-09-13, twenty byte-IDENTICAL unreadable envelopes run to
    /// `maxNonProductiveTurns` rather than the parse-failure 3-strike, while three DISTINCT
    /// ones take the strike (next test); the mechanism that breaks the streak on an identical
    /// envelope is not pinned here.
    func testToolFailure_capEscalationCannotPersist_completesTheStepAsFailed() async throws {
        seedStepBehindANewerRun(extraTools: [])
        let client = ScriptedToolCallClient(script: [
            .text(#"<|call|>{"name":"read_file",{"path":"a.swift"}}<|end|>"#),
        ])
        attach(client)

        service.startStepExecution(
            stepID: stepID, taskID: taskID, task: mockDelegate.taskToMutate!,
            runIndex: 0, stepIndex: 0)
        try await waitUntil { self.mockDelegate.clearStreamingPreviewCalls.contains(self.stepID) }

        XCTAssertEqual(client.callCount, LLMConstants.maxNonProductiveTurns,
                       "every no-call turn is non-productive; the cap's escalation is what cannot persist")
        XCTAssertTrue(mockDelegate.notifyQueuedMessageBackstopCalls.isEmpty,
                      "the backstop fires only on a successful park — this turn failed the step")
        let s = mockDelegate.taskToMutate?.runs[0].steps[0]
        XCTAssertNotEqual(s?.status, .needsSupervisorInput)
        XCTAssertNil(s?.supervisorQuestion, "no question was written, so none may be shown")
    }

    /// Same arm through the parse-failure cap: three DISTINCT unreadable envelopes (task 90's
    /// object-in-key-position, each with its own path) reach the 3-strike, whose escalation
    /// cannot persist, so the step fails on the third request.
    func testToolFailure_threeDistinctMalformedEnvelopes_failOnTheThirdRequest() async throws {
        seedStepBehindANewerRun(extraTools: [])
        let client = ScriptedToolCallClient(script: [
            .text(#"<|call|>{"name":"read_file",{"path":"a.swift"}}<|end|>"#),
            .text(#"<|call|>{"name":"read_file",{"path":"b.swift"}}<|end|>"#),
            .text(#"<|call|>{"name":"read_file",{"path":"c.swift"}}<|end|>"#),
            .text("done"),
        ])
        attach(client)

        service.startStepExecution(
            stepID: stepID, taskID: taskID, task: mockDelegate.taskToMutate!,
            runIndex: 0, stepIndex: 0)
        try await waitUntil { self.mockDelegate.clearStreamingPreviewCalls.contains(self.stepID) }

        XCTAssertEqual(client.callCount, 3, "two nudged turns, then the strike")
        XCTAssertTrue(mockDelegate.notifyQueuedMessageBackstopCalls.isEmpty)
    }

    // MARK: - Poisoned-tail repair arms the prefix-reset exemption

    /// The retry path repairs a poisoned tail by TRUNCATING it — a deliberate
    /// prefix reset. It must arm the one-shot exemption, or the prompt-prefix
    /// detector reports the app's own repair as a cache defect on the next
    /// request. The flag is armed only when the repair actually fired: arming it
    /// on a no-op would swallow a genuine miss instead.
    func testRetryAfterPoisonedTail_armsTheExpectedPrefixReset() async throws {
        seed(producesArtifacts: [], extraTools: [ToolNames.askSupervisor])
        // Turn 1 emits a tool call the role does NOT hold → rejected → the error
        // direction rides the tool turn itself (since 2026-09-14; until then a `.user`
        // turn of its own). That leaves exactly the shape the repair recognises:
        // assistant(toolCalls), tool(carriesErrorDirection). Turn 2 then throws a retryable 503,
        // which is where the repair runs.
        attach(ScriptedToolCallClient(script: [
            .toolCall(name: ToolNames.gitCommit, argumentsJSON: #"{"message":"x"}"#),
            .error(LLMClientError.badHTTPStatus(503, "loading")),
        ]))

        service.startStepExecution(
            stepID: stepID, taskID: taskID, task: mockDelegate.taskToMutate!,
            runIndex: 0, stepIndex: 0)
        try await waitUntil(timeout: 8) {
            self.service._testExpectedPrefixResetPending(stepID: self.stepID, taskID: self.taskID) == true
        }

        XCTAssertEqual(
            service._testExpectedPrefixResetPending(stepID: stepID, taskID: taskID), true,
            "a repair that truncated the tail must arm the prefix-reset exemption")
        await service.cancelStepExecution(stepID: stepID, taskID: taskID)
    }

    /// The negative half: a retry with NO poisoned tail must leave the exemption
    /// disarmed, so the very next real cache miss is still reported.
    func testRetryWithoutPoisonedTail_leavesTheExemptionDisarmed() async throws {
        seed(producesArtifacts: [], extraTools: [ToolNames.askSupervisor])
        attach(ScriptedToolCallClient(script: [.error(LLMClientError.badHTTPStatus(503, "loading"))]))

        service.startStepExecution(
            stepID: stepID, taskID: taskID, task: mockDelegate.taskToMutate!,
            runIndex: 0, stepIndex: 0)
        // Wait for the retry note — proof the retry path ran at all.
        try await waitUntil(timeout: 8) {
            self.step()?.llmConversation.contains {
                $0.content.hasPrefix(LLMConstants.llmServerErrorRetryNotePrefix)
            } ?? false
        }

        XCTAssertEqual(
            service._testExpectedPrefixResetPending(stepID: stepID, taskID: taskID), false,
            "no repair fired, so nothing may be exempted")
        await service.cancelStepExecution(stepID: stepID, taskID: taskID)
    }


    /// A failed call the policy adds nothing to — `ANCHOR_NOT_FOUND` with its typed diagnosis,
    /// the commonest `edit_file` failure — is not a poisoned tail. Until 2026-09-14 no `.user`
    /// turn followed it, so a retryable server error resent the batch untouched; flagging every
    /// error made the retry delete it and put a note blaming the call's arguments in its place.
    /// Read off the REQUESTS, not the prefix-reset flag: the retry notice is recorded BEFORE the
    /// repair runs and the flag is consumed by the next report, so neither brackets the repair.
    /// RED: the flag follows `result.isError` → the retried request ends on the repair note.
    func testRetryAfterAFailedCallWithoutADirection_resendsTheSameWire() async throws {
        try "let a = 1\n".write(
            to: tempDir.appendingPathComponent("a.swift"), atomically: true, encoding: .utf8)
        seed(producesArtifacts: [], extraTools: [ToolNames.editFile, ToolNames.askSupervisor])
        let recorder = RequestRecordingClient(ScriptedToolCallClient(script: [
            .toolCall(name: ToolNames.readFile, argumentsJSON: #"{"path":"a.swift"}"#),
            .toolCall(name: ToolNames.editFile,
                      argumentsJSON: #"{"path":"a.swift","old_text":"let b = 2","new_text":"let b = 3"}"#),
            .error(LLMClientError.badHTTPStatus(503, "loading")),
        ]))
        service = LLMExecutionService(repository: NTMSRepository(), clientFactory: { recorder })
        service.retryDelaySeconds = 1
        service.attach(delegate: mockDelegate)

        service.startStepExecution(
            stepID: stepID, taskID: taskID, task: mockDelegate.taskToMutate!,
            runIndex: 0, stepIndex: 0)
        try await waitUntil(timeout: 10) { recorder.requests.count >= 4 }
        await service.cancelStepExecution(stepID: stepID, taskID: taskID)

        let requests = recorder.requests
        let failed = requests[2], retried = requests[3]
        XCTAssertEqual(failed.last?.role, .tool)
        XCTAssertTrue((failed.last?.content ?? "").contains("ANCHOR_NOT_FOUND"),
                      "precondition: the request that failed ended on the edit_file error. got: \(failed.last?.content ?? "nil")")
        XCTAssertEqual(retried, failed,
                       "a batch whose error carried no direction must be resent exactly as it was")
        XCTAssertFalse(retried.contains { ($0.content ?? "").contains("caused a server error") },
                       "the repair note blames the call's arguments — false for an anchor that was not found")
    }

    // MARK: - HTTP 400 unrepaired fail-fast, non-LocalizedError fallback, custom-role fallback, and Autovisor vision refresh

    func testBadHTTP400OnCleanConversation_failsImmediatelyWithoutRetrying() async throws {
        seed(producesArtifacts: [], extraTools: [ToolNames.askSupervisor])
        let client = ScriptedToolCallClient(script: [
            .error(LLMClientError.badHTTPStatus(400, "invalid schema")),
            .text("should never be reached"),
        ])
        attach(client)

        service.startStepExecution(
            stepID: stepID, taskID: taskID, task: mockDelegate.taskToMutate!,
            runIndex: 0, stepIndex: 0)
        try await waitUntil { self.step()?.status == .failed }

        XCTAssertEqual(client.callCount, 1,
                       "unrepairable HTTP 400 must throw immediately rather than retrying an unchanged wire")
        let failureNotes = (step()?.messages.map(\.content) ?? []).joined(separator: "\n")
        XCTAssertTrue(failureNotes.contains("400"),
                      "expected HTTP 400 failure note, got: \(failureNotes)")
    }

    func testNonLocalizedError_usesLocalizedDescriptionFallback_andUnknownCustomRoleUsesFallbackTools() async throws {
        // Custom role absent from the team and not in `SystemTemplates.fallbackToolIDs` exercises
        // `fallbackCustomRoleToolIDs` in `resolveStepRuntime`, while a non-`LocalizedError` failure
        // exercises the `error.localizedDescription` fallback in `startStepExecution`'s catch block.
        let customRoleID = "custom_unlisted_specialist"
        let team = Team(
            name: "Pipeline", roles: [], artifacts: [],
            settings: TeamSettings(supervisorMode: .manual), graphLayout: TeamGraphLayout())
        let customStep = StepExecution(
            id: customRoleID,
            role: .custom(id: customRoleID),
            title: "Specialist",
            status: .running,
            llmConversation: [LLMMessage(role: .system, content: "System prompt")])
        var task = NTMSTask(
            id: taskID, title: "T", supervisorTask: "Do work",
            runs: [Run(id: 0, steps: [customStep])])
        task.preferredTeamID = team.id
        mockDelegate.taskToMutate = task
        mockDelegate.maxLLMRetries = 1
        mockDelegate.snapshot = WorkFolderContext(
            projection: WorkFolderProjection(
                state: WorkFolderState(name: "T", activeTeamID: team.id),
                settings: .defaults, teams: [team]),
            tasksIndex: TasksIndex(), toolDefinitions: [],
            activeTaskID: taskID, activeTask: task)

        let client = ScriptedToolCallClient(script: [
            .error(PlainNonLocalizedError()),
            .error(PlainNonLocalizedError()),
        ])
        attach(client)

        service.startStepExecution(
            stepID: customRoleID, taskID: taskID, task: mockDelegate.taskToMutate!,
            runIndex: 0, stepIndex: 0)
        try await waitUntil(timeout: 8) {
            self.mockDelegate.taskToMutate?.runs.last?.steps.first { $0.id == customRoleID }?.status == .failed
        }

        let failedStep = mockDelegate.taskToMutate?.runs.last?.steps.first { $0.id == customRoleID }
        XCTAssertEqual(failedStep?.status, .failed)
        XCTAssertTrue(
            failedStep?.messages.contains { $0.content.hasPrefix(StepExecution.llmErrorNotePrefix) } == true,
            "expected LLM error note from non-LocalizedError fallback")
    }

    func testAutovisorVisionProbeFlip_refreshesToolsAndSnapshot() async throws {
        var team = TeamTemplateFactory.autovisor()
        if let index = team.roles.firstIndex(where: { $0.id == "autovisor" }),
           !team.roles[index].toolIDs.contains(ToolNames.analyzeImage)
        {
            team.roles[index].toolIDs.append(ToolNames.analyzeImage)
        }
        let managerStep = StepExecution(
            id: "autovisor", role: .autovisor, title: "Manager",
            status: .running,
            llmConversation: [LLMMessage(role: .system, content: "Manager prompt")])
        var task = NTMSTask(
            id: taskID, title: "Autovisor", supervisorTask: "Monitor",
            runs: [Run(id: 0, steps: [managerStep])])
        task.preferredTeamID = team.id
        mockDelegate.visionLLMConfig = nil
        mockDelegate.taskToMutate = task
        mockDelegate.snapshot = WorkFolderContext(
            projection: WorkFolderProjection(
                state: WorkFolderState(name: "T", activeTeamID: team.id),
                settings: .defaults, teams: [team]),
            tasksIndex: TasksIndex(), toolDefinitions: [],
            activeTaskID: taskID, activeTask: task)

        // Main model reports vision support while `visionLLMConfig == nil` and cache is cold,
        // flipping `visionAvailable` from false → true and refreshing `autovisorToolsSnapshot`.
        let visionClient = VisionProbingScriptedClient(
            inner: ScriptedToolCallClient(script: [
                .error(LLMClientError.badHTTPStatus(400, "stop after probe")),
            ]),
            supportsVision: true)
        service = LLMExecutionService(repository: NTMSRepository(), clientFactory: { visionClient })
        service.retryDelaySeconds = 1
        service.attach(delegate: mockDelegate)

        service.startStepExecution(
            stepID: "autovisor", taskID: taskID, task: mockDelegate.taskToMutate!,
            runIndex: 0, stepIndex: 0)
        try await waitUntil {
            self.mockDelegate.taskToMutate?.runs.last?.steps.first { $0.id == "autovisor" }?.status == .failed
        }

        XCTAssertTrue(
            visionClient.receivedToolNames.contains(ToolNames.analyzeImage),
            "after main-model vision probe flips true, analyze_image must be resolved into step tools")
    }

    // MARK: - Fixtures

    private func step() -> StepExecution? {
        mockDelegate.taskToMutate?.runs.last?.steps.first { $0.id == stepID }
    }

    private func attach(_ client: ScriptedToolCallClient) {
        service = LLMExecutionService(repository: NTMSRepository(), clientFactory: { client })
        service.retryDelaySeconds = 1
        service.attach(delegate: mockDelegate)
    }

    private func seed(producesArtifacts: [String], extraTools: [String] = []) {
        let role = TeamRoleDefinition(
            id: stepID, name: "Software Engineer", prompt: "p",
            toolIDs: [ToolNames.readFile] + extraTools, usePlanningPhase: false,
            dependencies: RoleDependencies(producesArtifacts: producesArtifacts),
            systemRoleID: "softwareEngineer")
        let team = Team(
            name: "Pipeline", roles: [role], artifacts: [],
            settings: TeamSettings(supervisorMode: .manual), graphLayout: TeamGraphLayout())
        let step = StepExecution(
            id: stepID, role: .softwareEngineer, title: "SWE",
            expectedArtifacts: producesArtifacts, status: .running,
            llmConversation: [LLMMessage(role: .system, content: "System prompt")])
        var task = NTMSTask(
            id: taskID, title: "T", supervisorTask: "Build it",
            runs: [Run(id: 0, steps: [step])])
        task.preferredTeamID = team.id
        mockDelegate.taskToMutate = task
        mockDelegate.snapshot = WorkFolderContext(
            projection: WorkFolderProjection(
                state: WorkFolderState(name: "T", activeTeamID: team.id),
                settings: .defaults, teams: [team]),
            tasksIndex: TasksIndex(), toolDefinitions: [],
            activeTaskID: taskID, activeTask: task)
    }

    /// Same team/step as `seed`, but the task carries a SECOND, newer run that
    /// does not contain this step — so every `runs.last`-scoped write no-ops.
    private func seedStepBehindANewerRun(extraTools: [String]) {
        seed(producesArtifacts: [], extraTools: extraTools)
        var task = mockDelegate.taskToMutate!
        task.runs.append(Run(
            id: 1,
            steps: [StepExecution(id: "another_role", role: .productManager,
                                  title: "newer run", status: .pending)]))
        mockDelegate.taskToMutate = task
    }

    private func waitUntil(
        timeout: TimeInterval = 6.0,
        _ condition: @MainActor () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { throw WaitTimeout(timeout: timeout) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private struct WaitTimeout: Error, LocalizedError {
        let timeout: TimeInterval
        var errorDescription: String? { "condition not met within \(timeout)s" }
    }
}

/// Wraps a scripted client and records the `messages` of every request, in order — the wire each
/// iteration actually sent, which is the only place a repair of the tail is observable.
private final class RequestRecordingClient: LLMClient, @unchecked Sendable {
    private let inner: ScriptedToolCallClient
    private let lock = NSLock()
    private var _requests: [[ChatMessage]] = []

    init(_ inner: ScriptedToolCallClient) { self.inner = inner }

    var requests: [[ChatMessage]] { lock.withLock { _requests } }

    func streamChat(
        config: LLMConfig,
        messages: [ChatMessage],
        tools: [ToolSchema],
        logger: NetworkLogger?,
        stepID: String?,
        roleName: String?
    ) -> AsyncThrowingStream<StreamEvent, Error> {
        lock.withLock { _requests.append(messages) }
        return inner.streamChat(
            config: config, messages: messages, tools: tools,
            logger: logger, stepID: stepID, roleName: roleName)
    }

    func fetchModels(config _: LLMConfig, visionOnly _: Bool) async throws -> [LLMModelInfo] { [] }
}

private struct PlainNonLocalizedError: Error {}

private final class VisionProbingScriptedClient: LLMClient, @unchecked Sendable {
    private let inner: ScriptedToolCallClient
    private let supportsVision: Bool
    private let lock = NSLock()
    private var _receivedToolNames: Set<String> = []

    init(inner: ScriptedToolCallClient, supportsVision: Bool) {
        self.inner = inner
        self.supportsVision = supportsVision
    }

    var receivedToolNames: Set<String> { lock.withLock { _receivedToolNames } }

    func modelSupportsVision(config _: LLMConfig) async -> Bool? { supportsVision }

    func streamChat(
        config: LLMConfig,
        messages: [ChatMessage],
        tools: [ToolSchema],
        logger: NetworkLogger?,
        stepID: String?,
        roleName: String?
    ) -> AsyncThrowingStream<StreamEvent, Error> {
        lock.withLock { _receivedToolNames.formUnion(tools.map(\.name)) }
        return inner.streamChat(
            config: config, messages: messages, tools: tools,
            logger: logger, stepID: stepID, roleName: roleName)
    }

    func fetchModels(config _: LLMConfig, visionOnly _: Bool) async throws -> [LLMModelInfo] { [] }
}
