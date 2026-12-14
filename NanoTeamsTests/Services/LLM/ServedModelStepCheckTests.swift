import XCTest

@testable import NanoTeams

/// Automatic served-model selection, driven through the REAL `startStepExecution`.
///
/// On a server that chooses its model (Splash), a step resolves — after the reachability
/// pre-flight, before the tool-calling mode is resolved and PINNED — the model the server
/// currently serves. The order is the point: resolving first ensures `toolCallingSupport` checks
/// the model Splash actually serves instead of answering `nil` for a blank or stale name and
/// pinning `.promptTaught` for the life of the step. Another server answering on the address
/// still fails the step before any mode probe or chat request is sent.
@MainActor
final class ServedModelStepCheckTests: XCTestCase {

    private var service: LLMExecutionService!
    private var delegate: MockLLMExecutionDelegate!
    private var client: ServedModelStubClient!
    private var tempDir: URL!

    private let stepID = "served_check_swe"
    private let taskID = 9301
    /// Loopback ports nothing binds: the stub answers every LLM call, and the one real request a
    /// test makes — the pre-flight of an override on another server — is refused at once.
    private let globalURL = "http://127.0.0.1:9"
    private let refusedOverrideURL = "http://127.0.0.1:10"

    override func setUp() async throws {
        try await super.setUp()
        MonotonicClock.shared.reset()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .standardizedFileURL
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        client = ServedModelStubClient()
        let stub = client!
        service = LLMExecutionService(repository: NTMSRepository(), clientFactory: { stub })
        service.retryDelaySeconds = 1
        delegate = MockLLMExecutionDelegate()
        delegate.workFolderURL = tempDir
        delegate.toolCallingPreference = .auto
        service.attach(delegate: delegate)
    }

    override func tearDown() async throws {
        service?.cancelAllExecutions()
        if let tempDir { try? FileManager.default.removeItem(at: tempDir) }
        tempDir = nil
        client = nil
        delegate = nil
        service = nil
        try await super.tearDown()
    }

    // MARK: - Helpers

    private func splashGlobal(model: String) -> LLMConfig {
        LLMConfig(provider: .splash, baseURLString: globalURL, modelName: model)
    }

    private func start(
        roleOverride: LLMOverride? = nil,
        toolIDs: [String] = [],
        configure: (inout StepExecution) -> Void = { _ in }
    ) {
        let role = TeamRoleDefinition(
            id: stepID, name: "Software Engineer", prompt: "p",
            toolIDs: toolIDs, usePlanningPhase: false,
            dependencies: RoleDependencies(producesArtifacts: ["Engineering Notes"]),
            llmOverride: roleOverride,
            systemRoleID: "softwareEngineer")
        let team = Team(
            name: "ServedCheckTeam", roles: [role], artifacts: [],
            settings: TeamSettings(), graphLayout: TeamGraphLayout())
        var step = StepExecution(
            id: stepID, role: .softwareEngineer, title: "SWE Step",
            expectedArtifacts: ["Engineering Notes"], status: .running)
        configure(&step)
        var task = NTMSTask(
            id: taskID, title: "T", supervisorTask: "Implement M2.", runs: [Run(id: 0, steps: [step])])
        task.preferredTeamID = team.id
        delegate.taskToMutate = task
        delegate.snapshot = WorkFolderContext(
            projection: WorkFolderProjection(
                state: WorkFolderState(name: "T", activeTeamID: team.id), settings: .defaults, teams: [team]),
            tasksIndex: TasksIndex(), toolDefinitions: [], activeTaskID: task.id, activeTask: task)
        service.startStepExecution(stepID: stepID, taskID: taskID, task: task, runIndex: 0, stepIndex: 0)
    }

    /// The failed step, revived the way `resumeRun` revives one (`.failed` → `.running`, its
    /// record kept), entered again.
    private func reenter() {
        guard var task = delegate.taskToMutate else { return XCTFail("no task to re-enter") }
        task.runs[0].steps[0].status = .running
        delegate.taskToMutate = task
        service.startStepExecution(stepID: stepID, taskID: taskID, task: task, runIndex: 0, stepIndex: 0)
    }

    private var step: StepExecution? {
        delegate.taskToMutate?.runs.last?.steps.first { $0.id == stepID }
    }

    private var failureNote: String? {
        step?.messages.last { $0.content.hasPrefix("\(StepExecution.llmErrorNotePrefix): ") }?.content
    }

    private func waitForFailure() async {
        await waitUntil("the step fails") { self.step?.status == .failed }
    }

    // MARK: - Stale and blank names auto-select BEFORE the mode is pinned

    /// RED: resolve below `pinToolCallingMode` → `toolCallingSupport` is probed with `"org/old:Q4"`
    /// instead of `"org/new:Q4"`, and a step on a restarted Splash pins `.promptTaught`.
    func testStaleName_autoSelectsServedModel_beforeTheModeIsResolvedOrPinned() async {
        delegate.globalLLMConfig = splashGlobal(model: "org/old:Q4")
        client.served = ServedModel(names: ["org/new:Q4"], contextLength: 65_536)
        var observed: [(ServedModel, String, LLMProvider)] = []
        service.onServedModelObserved = { observed.append(($0, $1, $2)) }

        start()
        await waitUntil("the request goes") { self.client.streamCalls >= 1 }
        await service.cancelStepExecution(stepID: stepID, taskID: taskID)

        XCTAssertEqual(client.servedModelProbes, 1)
        XCTAssertEqual(client.toolCallingProbes, 0, "noteServedModel pre-populates tool calling support")
        XCTAssertEqual(service.probedToolCallingSupport["\(globalURL.normalizedBaseURL)|org/new:Q4"], true)
        XCTAssertEqual(step?.toolCallingMode, .native)
        XCTAssertEqual(client.sentConfigs.first?.modelName, "org/new:Q4")
        XCTAssertEqual(observed.count, 1)
        XCTAssertEqual(observed.first?.0.suggestedName, "org/new:Q4")
        XCTAssertEqual(observed.first?.1, globalURL)
        XCTAssertEqual(observed.first?.2, .splash)
        XCTAssertEqual(service.probedContextLengths["\(globalURL.normalizedBaseURL)|org/new:Q4"], 65_536)
        XCTAssertNil(failureNote)
    }

    /// A blank name auto-selects the served model before probing tool calling.
    func testBlankName_autoSelectsServedModel_beforeTheModeIsResolvedOrPinned() async {
        delegate.globalLLMConfig = splashGlobal(model: "")
        client.served = ServedModel(names: ["org/new:Q4"], contextLength: nil)

        start()
        await waitUntil("the request goes") { self.client.streamCalls >= 1 }
        await service.cancelStepExecution(stepID: stepID, taskID: taskID)

        XCTAssertEqual(client.toolCallingProbes, 0, "noteServedModel pre-populates tool calling support")
        XCTAssertEqual(service.probedToolCallingSupport["\(globalURL.normalizedBaseURL)|org/new:Q4"], true)
        XCTAssertEqual(step?.toolCallingMode, .native)
        XCTAssertEqual(client.sentConfigs.first?.modelName, "org/new:Q4")
        XCTAssertNil(failureNote)
    }

    /// A whitespace-padded alias is rejected by Splash (`404`), so it is replaced with `suggestedName`.
    func testWhitespacePaddedAlias_isReplacedWithSuggestedName() async {
        delegate.globalLLMConfig = splashGlobal(model: " local ")
        client.served = ServedModel(names: ["org/new:Q4", "local"], contextLength: nil)

        start()
        await waitUntil("the request goes") { self.client.streamCalls >= 1 }
        await service.cancelStepExecution(stepID: stepID, taskID: taskID)

        XCTAssertEqual(client.sentConfigs.first?.modelName, "org/new:Q4")
        XCTAssertNil(failureNote)
    }

    // MARK: - A served name runs

    /// The served model's exact alias is preserved: the step proceeds, probes and pins as ever.
    func testAlias_runs_andPinsTheModeAsEver() async {
        delegate.globalLLMConfig = splashGlobal(model: "local")
        client.served = ServedModel(names: ["org/new:Q4", "local"], contextLength: nil)

        start()
        await waitUntil("the request goes") { self.client.streamCalls >= 1 }
        await service.cancelStepExecution(stepID: stepID, taskID: taskID)

        XCTAssertEqual(client.toolCallingProbes, 0, "noteServedModel pre-populates tool calling support")
        XCTAssertEqual(service.probedToolCallingSupport["\(globalURL.normalizedBaseURL)|local"], true)
        XCTAssertEqual(client.sentConfigs.first?.modelName, "local")
        XCTAssertEqual(step?.toolCallingMode, .native, "Splash's served model is answered as trained for tools")
        XCTAssertNil(failureNote)
    }

    /// A provider whose request names the model is never asked what it serves.
    /// RED: drop the `modelChosenByServer` guard → LM Studio is asked, and the stub's "other"
    /// model fails a step whose server would load what it is asked for.
    func testProviderThatNamesTheModel_isNeverAsked() async {
        delegate.globalLLMConfig = LLMConfig(provider: .lmStudio, baseURLString: globalURL, modelName: "qwen")
        client.served = ServedModel(names: ["other"], contextLength: nil)

        start()
        await waitUntil("the request goes") { self.client.streamCalls >= 1 }
        await service.cancelStepExecution(stepID: stepID, taskID: taskID)

        XCTAssertEqual(client.servedModelProbes, 0)
        XCTAssertNil(failureNote)
    }

    // MARK: - An unreadable listing lets the request go, and the server decides

    /// The decision: `nil` from the listing is NOT a mismatch. The request goes; the server's own
    /// 404 comes back as `.modelNotServed` — and that is not retried, through the step loop: one
    /// request, no retry note, the failure naming the remedy.
    /// RED: read `nil` as a mismatch → the step fails without a request (`streamCalls == 0`).
    /// RED: make `.modelNotServed` retryable → a second request and an "attempt" note.
    func testUnreadableListing_sendsTheRequest_andTheServersRefusalFailsTheStepOnce() async {
        delegate.globalLLMConfig = splashGlobal(model: "org/old:Q4")
        client.served = nil
        client.streamError = .modelNotServed(ModelNotServed(
            provider: .splash, baseURLString: globalURL, requested: "org/old:Q4", served: ["org/new:Q4"]))

        start()
        await waitForFailure()

        XCTAssertEqual(client.streamCalls, 1, "`.modelNotServed` must not be retried")
        let retried = step?.llmConversation.contains {
            $0.content.hasPrefix(LLMConstants.llmServerErrorRetryNotePrefix)
        } ?? false
        XCTAssertFalse(retried)
        XCTAssertEqual(
            failureNote,
            "LLM error: Splash at \(globalURL) does not serve 'org/old:Q4'. It serves 'org/new:Q4' now. "
                + "Select 'org/new:Q4' in Settings → LLM, or restart Splash with 'org/old:Q4'.")
    }

    // MARK: - Another server on the address is not a transient

    /// LM Studio or Ollama answering on a Splash slot's address is a definitive answer about that
    /// address, not a hiccup: both serve the same listing route and the same chat route, so the
    /// request would run on them under Splash's name. The step fails naming the address, and
    /// sends nothing.
    ///
    /// RED: read another server's listing as "nothing learned" → the chat is sent
    /// (`streamCalls == 1`) to the wrong server.
    func testAnotherServerOnTheAddress_failsTheStep_namingIt_andSendsNothing() async {
        delegate.globalLLMConfig = splashGlobal(model: "org/m:Q4")
        client.answersAsAnotherServer = true

        start()
        await waitForFailure()

        XCTAssertEqual(client.streamCalls, 0)
        XCTAssertEqual(client.toolCallingProbes, 0)
        XCTAssertNil(step?.toolCallingMode)
        XCTAssertEqual(
            failureNote,
            "LLM error: A server answered at \(globalURL), but not as Splash. Check the address and the provider.")
    }

    // MARK: - Role overrides & pre-flight fallback

    /// A stale model-only override on the global Splash server auto-selects the served model.
    func testModelOnlyOverride_autoSelectsServedModel() async {
        delegate.globalLLMConfig = splashGlobal(model: "org/new:Q4")
        client.served = ServedModel(names: ["org/new:Q4"], contextLength: nil)

        start(roleOverride: LLMOverride(modelName: "org/old:Q4"))
        await waitUntil("the request goes") { self.client.streamCalls >= 1 }
        await service.cancelStepExecution(stepID: stepID, taskID: taskID)

        XCTAssertEqual(client.sentConfigs.first?.modelName, "org/new:Q4")
        XCTAssertNil(failureNote)
    }

    /// A mid-step / unreadable-listing refusal arriving from the SERVER (its own 404) still names
    /// the slot the config came from.
    func testServersRefusal_underAnOverride_namesTheRolesLLMTab() async {
        delegate.globalLLMConfig = splashGlobal(model: "org/new:Q4")
        client.served = nil
        client.streamError = .modelNotServed(ModelNotServed(
            provider: .splash, baseURLString: globalURL, requested: "org/old:Q4", served: nil))

        start(roleOverride: LLMOverride(modelName: "org/old:Q4"))
        await waitForFailure()

        XCTAssertEqual(
            failureNote,
            "LLM error: Splash at \(globalURL) does not serve 'org/old:Q4', and its model list could not be read. "
                + "Check the server, then select a model in the role's LLM tab.")
    }

    /// An override whose server is down falls back to the GLOBAL config in the pre-flight — and
    /// a stale global Splash model then auto-selects what the global server serves.
    func testOverrideThatFellBackToGlobal_autoSelectsGlobalServedModel() async {
        delegate.globalLLMConfig = splashGlobal(model: "org/old:Q4")
        client.served = ServedModel(names: ["org/new:Q4"], contextLength: nil)

        start(roleOverride: LLMOverride(baseURLString: refusedOverrideURL, modelName: "role-m"))
        await waitUntil("the request goes") { self.client.streamCalls >= 1 }
        await service.cancelStepExecution(stepID: stepID, taskID: taskID)

        XCTAssertEqual(client.sentConfigs.first?.modelName, "org/new:Q4")
        let notes = step?.llmConversation.filter { $0.role == .system }.map(\.content) ?? []
        XCTAssertTrue(notes.contains { $0.contains("unavailable, using default") }, "\(notes)")
    }

    // MARK: - What a failed step re-enters as

    /// A foreign-server failure AFTER the pre-flight wrote its note and BEFORE anything was sent
    /// leaves only that note on the record. Once the real Splash answers and the step resumes, it
    /// must start as the fresh step it is: the whole prompt, and a mode resolved for the served
    /// model.
    ///
    /// RED: replay a display record that holds only the pre-flight's `.system` notes → the
    /// re-entry sends that note alone, with no role prompt and no brief, under `.promptTaught`
    /// (`toolCallingProbes == 0`).
    func testAFailureAfterAPreflightFallback_reEntersAsAFreshStep() async {
        delegate.globalLLMConfig = splashGlobal(model: "org/old:Q4")
        client.answersAsAnotherServer = true
        start(roleOverride: LLMOverride(baseURLString: refusedOverrideURL, modelName: "role-m"))
        await waitForFailure()
        XCTAssertEqual(step?.wireTranscript, [], "the premise: nothing was sent")
        XCTAssertFalse(step?.llmConversation.isEmpty ?? true, "the premise: the pre-flight's note is on the record")

        client.answersAsAnotherServer = false
        client.served = ServedModel(names: ["org/new:Q4"], contextLength: nil)
        reenter()
        await waitUntil("the request goes") { self.client.streamCalls >= 1 }
        await service.cancelStepExecution(stepID: stepID, taskID: taskID)

        let sent = client.sentMessages.first ?? []
        XCTAssertTrue(sent.contains { ($0.content ?? "").contains("Implement M2.") }, "the brief is sent: \(sent)")
        XCTAssertFalse(
            sent.contains { ($0.content ?? "").contains("unavailable, using default") },
            "an app note to the person is not a turn of the conversation: \(sent)")
        XCTAssertEqual(client.toolCallingProbes, 0, "noteServedModel pre-populates tool calling support")
        XCTAssertEqual(client.sentConfigs.first?.modelName, "org/new:Q4")
        XCTAssertEqual(step?.toolCallingMode, .native)
    }

    /// A RE-ENTRY resolves the served model too, keeping its pinned transcript mode and wire
    /// transcript when Splash was restarted with another model.
    func testAReEntry_autoSelectsServedModel_andKeepsItsPinAndTranscript() async {
        delegate.globalLLMConfig = splashGlobal(model: "org/old:Q4")
        client.served = ServedModel(names: ["org/new:Q4"], contextLength: nil)
        let wire = [ChatMessage(role: .system, content: "sys"), ChatMessage(role: .user, content: "brief")]
        start { step in
            step.toolCallingMode = .native
            step.wireTranscript = wire
        }
        await waitUntil("the request goes") { self.client.streamCalls >= 1 }
        await service.cancelStepExecution(stepID: stepID, taskID: taskID)

        XCTAssertEqual(client.streamCalls, 1)
        XCTAssertEqual(client.toolCallingProbes, 0, "re-entry keeps its pinned mode")
        XCTAssertEqual(client.sentConfigs.first?.modelName, "org/new:Q4")
        XCTAssertEqual(step?.toolCallingMode, .native)
        XCTAssertEqual(step?.wireTranscript, wire)
        XCTAssertNil(failureNote)
    }

    func testResolvingServedModel_andWithResolvedToolCallingMode() async throws {
        client.served = ServedModel(names: ["org/new:Q4"], contextLength: 32_768)
        let stale = splashGlobal(model: "org/old:Q4")

        let resolved = try await service.resolvingServedModel(stale)
        XCTAssertEqual(resolved.modelName, "org/new:Q4")

        let withMode = await service.withResolvedToolCallingMode(stale)
        XCTAssertEqual(withMode.modelName, "org/new:Q4")
        XCTAssertEqual(withMode.toolCallingMode, .native)
        XCTAssertEqual(client.toolCallingProbes, 0, "noteServedModel already populated tool-calling support")

        client.answersAsAnotherServer = true
        let probesBefore = client.toolCallingProbes
        let untouched = await service.withResolvedToolCallingMode(stale)
        XCTAssertEqual(untouched.modelName, "org/old:Q4")
        XCTAssertEqual(client.toolCallingProbes, probesBefore, "foreign server skips tool-calling probe")

        do {
            _ = try await service.resolvingServedModel(stale)
            XCTFail("expected foreign server error")
        } catch {
            XCTAssertEqual(
                error as? LLMClientError,
                .providerError(LLMProvider.splash.notThisServerMessage(baseURL: globalURL)))
        }
    }

    /// A fresh entry whose listing could not be read pins the fail-closed mode, and its first
    /// request is refused by the server. Nothing answered: the step stays fresh — no transcript,
    /// no pin — so once the person fixes the name the next entry resolves the served model's own
    /// mode instead of replaying the fallback's for the life of the step.
    ///
    /// RED: persist the transcript and keep the pin after a fresh entry's first request failed →
    /// `toolCallingMode == .promptTaught` after the failure, and after the fix.
    func testAFreshEntrysFirstRequestRefused_leavesTheStepFresh() async {
        delegate.globalLLMConfig = splashGlobal(model: "org/old:Q4")
        client.served = nil
        client.toolCallingAnswer = nil
        client.streamError = .modelNotServed(ModelNotServed(
            provider: .splash, baseURLString: globalURL, requested: "org/old:Q4", served: ["org/new:Q4"]))
        start()
        await waitForFailure()

        XCTAssertNil(step?.toolCallingMode, "no response vouched for the fail-closed mode")
        XCTAssertEqual(step?.wireTranscript, [], "nothing the model answered is on the wire")

        delegate.globalLLMConfig = splashGlobal(model: "org/new:Q4")
        client.served = ServedModel(names: ["org/new:Q4"], contextLength: nil)
        client.toolCallingAnswer = true
        client.streamError = nil
        reenter()
        await waitUntil("the request goes") { self.client.streamCalls >= 2 }
        await service.cancelStepExecution(stepID: stepID, taskID: taskID)

        XCTAssertEqual(step?.toolCallingMode, .native)
    }

    /// A step re-entered with a transcript that a refused request ended keeps it: only a FRESH
    /// entry with no answer is left fresh.
    /// RED: clear the pin on every failure → a replayed conversation loses the mode it was
    /// written in.
    func testAReEntrysRefusedRequest_keepsItsPinAndTranscript() async {
        delegate.globalLLMConfig = splashGlobal(model: "org/old:Q4")
        client.served = nil
        client.streamError = .modelNotServed(ModelNotServed(
            provider: .splash, baseURLString: globalURL, requested: "org/old:Q4", served: nil))
        let wire = [ChatMessage(role: .system, content: "sys"), ChatMessage(role: .user, content: "brief")]
        start { step in
            step.toolCallingMode = .native
            step.wireTranscript = wire
        }
        await waitForFailure()

        XCTAssertEqual(client.streamCalls, 1)
        XCTAssertEqual(step?.toolCallingMode, .native)
        XCTAssertEqual(step?.wireTranscript, wire)
    }

    // MARK: - The step's own reading reaches the memos

    /// The check reads the listing of whatever Splash server the step talks to — one the status
    /// monitor does not poll included — and that reading replaces what was memoized about a model
    /// on that server: a restart with a smaller window is read here, at the step's entry.
    ///
    /// RED: discard the step's reading after the name check → the window memoized before the
    /// restart (131 072) is what the budget surfaces keep reading.
    func testTheStepsOwnReading_replacesTheServersMemos() async {
        delegate.globalLLMConfig = splashGlobal(model: "org/m:Q4")
        service.probedContextLengths["\(globalURL.normalizedBaseURL)|org/m:Q4"] = 131_072
        client.served = ServedModel(names: ["org/m:Q4"], contextLength: 8_192)

        start()
        await waitUntil("the request goes") { self.client.streamCalls >= 1 }
        await service.cancelStepExecution(stepID: stepID, taskID: taskID)

        XCTAssertEqual(service.probedContextLengths["\(globalURL.normalizedBaseURL)|org/m:Q4"], 8_192)
    }

    // MARK: - A change of served model reaches the memos

    /// What the monitor reads replaces what was memoized about any model on that server, and the
    /// window it states is what the budget surfaces then read.
    /// RED: drop the forgetting → the old model's window survives a restart with another model.
    func testNoteServedModel_forgetsTheServersMemos_andRecordsTheStatedWindow() {
        let base = "http://127.0.0.1:8000"
        let other = "http://127.0.0.1:1234"
        service.probedContextLengths = ["\(base)|org/old:Q4": 131_072, "\(other)|qwen": 32_768]
        service.probedToolCallingSupport = ["\(base)|org/old:Q4": true, "\(other)|qwen": true]
        service.mainModelVisionCache = ["\(base)|org/old:Q4": true, "\(other)|qwen": false]

        service.noteServedModel(
            ServedModel(names: ["org/new:Q4", "local"], contextLength: 65_536)!, baseURLString: base + "/")

        XCTAssertEqual(service.probedContextLengths, [
            "\(base)|org/new:Q4": 65_536, "\(base)|local": 65_536, "\(other)|qwen": 32_768,
        ])
        XCTAssertEqual(service.probedToolCallingSupport, [
            "\(base)|org/new:Q4": true, "\(base)|local": true, "\(other)|qwen": true,
        ])
        XCTAssertEqual(service.mainModelVisionCache, ["\(other)|qwen": false])
    }

    /// The same reading twice is one reading: the step's check and the monitor both report what
    /// a server serves, and the second must not throw away what was probed since the first.
    /// RED: forget on every call → each step entry re-probes the tool-calling answer it memoized.
    func testNoteServedModel_theSameModelAgain_forgetsNothing() throws {
        let base = "http://127.0.0.1:8000"
        let served = try XCTUnwrap(ServedModel(names: ["org/new:Q4"], contextLength: 65_536))
        service.noteServedModel(served, baseURLString: base)
        service.probedToolCallingSupport["\(base)|org/new:Q4"] = true
        service.mainModelVisionCache["\(base)|org/new:Q4"] = false

        service.noteServedModel(served, baseURLString: base + "/")

        XCTAssertEqual(service.probedToolCallingSupport, ["\(base)|org/new:Q4": true])
        XCTAssertEqual(service.mainModelVisionCache, ["\(base)|org/new:Q4": false])
        XCTAssertEqual(service.probedContextLengths, ["\(base)|org/new:Q4": 65_536])

        let restarted = try XCTUnwrap(ServedModel(names: ["org/new:Q4"], contextLength: 8_192))
        service.noteServedModel(restarted, baseURLString: base)
        XCTAssertEqual(service.mainModelVisionCache, [:], "another window is another reading")
        XCTAssertEqual(service.probedToolCallingSupport, ["\(base)|org/new:Q4": true])
        XCTAssertEqual(service.probedContextLengths, ["\(base)|org/new:Q4": 8_192])
    }

    /// A listing that states no window records none — a guess would be worse than a probe.
    func testNoteServedModel_withoutAWindow_onlyForgets() {
        let base = "http://127.0.0.1:8000"
        service.probedContextLengths = ["\(base)|org/old:Q4": 131_072]
        service.noteServedModel(ServedModel(names: ["org/new:Q4"], contextLength: nil)!, baseURLString: base)
        XCTAssertTrue(service.probedContextLengths.isEmpty)
        XCTAssertEqual(service.probedToolCallingSupport, ["\(base)|org/new:Q4": true])
    }

    /// A mid-step `splash serve` restart whose `404 model_not_found` is recovered transparently
    /// emits `StreamEvent(resolvedModelName:)`. `runOneLLMToolIteration` updates `config.modelName`,
    /// calls `onResolvedModel`, re-anchors the prompt-prefix ledger under the replacement model
    /// without firing a false KV-cache miss, and updates `noteServedModel` / `onServedModelObserved`.
    func testMidStepResolvedModelEvent_updatesConfig_reanchorsPrefixLedger_andNotifiesObserver() async throws {
        delegate.globalLLMConfig = splashGlobal(model: "org/a:Q4")
        var observed: [ServedModel] = []
        service.onServedModelObserved = { model, _, _ in observed.append(model) }

        let restarted = try XCTUnwrap(ServedModel(names: ["org/b:Q4"], contextLength: 65_536, vision: true))
        client.served = ServedModel(names: ["org/a:Q4"], contextLength: 131_072)
        client.scriptedTurns = [
            [
                StreamEvent(contentDelta: "Still checking."),
                StreamEvent(
                    tokenUsage: TokenUsage(inputTokens: 1200, outputTokens: 20),
                    serverPrefill: ServerPrefillReport(
                        promptTokens: 1200, cachedPromptTokens: 0, cacheAccountingIsComplete: true),
                    serverDoneReason: "stop"),
            ],
            [
                StreamEvent(resolvedModelName: "org/b:Q4"),
                StreamEvent(contentDelta: "Switched."),
                StreamEvent(
                    tokenUsage: TokenUsage(inputTokens: 1300, outputTokens: 20),
                    serverPrefill: ServerPrefillReport(
                        promptTokens: 1300, cachedPromptTokens: 0, cacheAccountingIsComplete: true),
                    serverDoneReason: "stop"),
            ],
        ]
        client.onBeforeTurn = { [weak client] turn in
            if turn == 2 {
                client?.served = restarted
            }
        }

        start()
        await waitUntil("third turn uses replacement model") { self.client.streamCalls >= 3 }
        await service.cancelStepExecution(stepID: stepID, taskID: taskID)

        XCTAssertEqual(client.sentConfigs.prefix(3).map(\.modelName), ["org/a:Q4", "org/a:Q4", "org/b:Q4"])
        XCTAssertTrue(delegate.prefixCacheMisses.isEmpty, "cold turn after mid-step model switch must not report a cache miss")
        XCTAssertEqual(service.probedContextLengths["\(globalURL.normalizedBaseURL)|org/b:Q4"], 65_536)
        XCTAssertEqual(observed.last, restarted)
    }

    /// When the follow-up `servedModel` read after `resolvedModelName` returns `.unknown`, the
    /// iteration still invalidates the old model's memos using `[resolvedModel]`.
    func testMidStepResolvedModelEvent_whenServedReadIsUnknown_stillUpdatesMemos() async throws {
        delegate.globalLLMConfig = splashGlobal(model: "org/a:Q4")
        client.served = ServedModel(names: ["org/a:Q4"], contextLength: 131_072)
        var observedNames: [String] = []
        service.onServedModelObserved = { model, _, _ in observedNames.append(model.suggestedName) }
        client.scriptedTurns = [
            [
                StreamEvent(resolvedModelName: "org/c:Q4"),
                StreamEvent(contentDelta: "Switched without listing."),
                StreamEvent(
                    tokenUsage: TokenUsage(inputTokens: 400, outputTokens: 10),
                    serverDoneReason: "stop"),
            ],
        ]
        client.onBeforeTurn = { [weak client] _ in
            client?.served = nil
        }

        start()
        await waitUntil("second turn uses replacement model") { self.client.streamCalls >= 2 }
        await service.cancelStepExecution(stepID: stepID, taskID: taskID)

        XCTAssertEqual(client.sentConfigs.prefix(2).map(\.modelName), ["org/a:Q4", "org/c:Q4"])
        XCTAssertFalse(service.probedContextLengths.keys.contains("\(globalURL.normalizedBaseURL)|org/a:Q4"))
        XCTAssertEqual(service.probedToolCallingSupport["\(globalURL.normalizedBaseURL)|org/c:Q4"], true)
        XCTAssertEqual(observedNames.last, "org/c:Q4")
    }

    /// When a resolved/retried stream yields `resolvedModelName` and then throws a context overflow
    /// error (e.g. Splash restarted onto a smaller-window model), the failure message names the
    /// replacement model, stale per-server memos are invalidated, and `onServedModelObserved` fires.
    func testMidStepResolvedModelEvent_followedByOverflowError_namesReplacementModel() async {
        delegate.globalLLMConfig = splashGlobal(model: "org/large-131k:Q4")
        client.served = ServedModel(names: ["org/large-131k:Q4"], contextLength: 131_072)
        client.scriptedTurns = [[StreamEvent(resolvedModelName: "org/small-8k:Q4")]]
        client.scriptedErrorAfterTurn = LLMClientError.serverRefused(LLMServerRefusal(
            status: 400,
            message: "prompt exceeds the context window",
            type: "invalid_request_error",
            code: "context_length_exceeded",
            disposition: .permanent,
            overflow: .contextWindow))
        var observedNames: [String] = []
        service.onServedModelObserved = { served, _, _ in
            observedNames.append(served.suggestedName)
        }

        start()
        await waitForFailure()

        XCTAssertTrue(failureNote?.contains("org/small-8k:Q4") == true, "got: \(String(describing: failureNote))")
        XCTAssertFalse(failureNote?.contains("org/large-131k:Q4") == true, "got: \(String(describing: failureNote))")
        XCTAssertEqual(observedNames, ["org/large-131k:Q4", "org/small-8k:Q4"])
        XCTAssertNil(service.probedContextLengths["\(globalURL.normalizedBaseURL)|org/large-131k:Q4"])
        XCTAssertEqual(service.notedServedModels[globalURL.normalizedBaseURL]?.suggestedName, "org/small-8k:Q4")
    }

    /// When a mid-step `404` retry yields `resolvedModelName` and then throws a transient `503`,
    /// the subsequent retry iteration sends the replacement model without re-emitting
    /// `resolvedModelName`. Syncing on the throwing path ensures memos and `onServedModelObserved`
    /// still update to the replacement model (and its new context window).
    func testMidStepResolvedModelEvent_followedByRetryableError_syncsMemosAndObserverBeforeRecovery() async {
        delegate.globalLLMConfig = splashGlobal(model: "org/large-131k:Q4")
        delegate.maxLLMRetries = 2
        service.retryDelaySeconds = 0
        client.served = ServedModel(names: ["org/large-131k:Q4"], contextLength: 131_072)
        client.onBeforeTurn = { [weak client] turn in
            if turn == 1 {
                client?.served = ServedModel(names: ["org/small-8k:Q4"], contextLength: 8_192)
            }
        }
        client.scriptedTurns = [[StreamEvent(resolvedModelName: "org/small-8k:Q4")]]
        client.scriptedErrorAfterTurn = LLMClientError.serverRefused(LLMServerRefusal(
            status: 503,
            message: "restoring weights",
            type: "server_error",
            code: "server_busy",
            disposition: .retry(afterSeconds: 0)))
        var observed: [ServedModel] = []
        service.onServedModelObserved = { served, _, _ in
            observed.append(served)
        }

        start()
        await waitUntil("retry iteration sends replacement model") { self.client.streamCalls >= 2 }
        await service.cancelStepExecution(stepID: stepID, taskID: taskID)

        XCTAssertEqual(client.sentConfigs.map(\.modelName), ["org/large-131k:Q4", "org/small-8k:Q4"])
        XCTAssertEqual(observed.map(\.suggestedName), ["org/large-131k:Q4", "org/small-8k:Q4"])
        XCTAssertEqual(service.probedContextLengths["\(globalURL.normalizedBaseURL)|org/small-8k:Q4"], 8_192)
        XCTAssertNil(service.probedContextLengths["\(globalURL.normalizedBaseURL)|org/large-131k:Q4"])
    }

    // MARK: - Served vision caching and step-entry `analyze_image` retention

    /// `noteServedModel` caches `served.vision` (both `true` and `false`) for every name and alias,
    /// leaves other servers untouched, and invalidates/replaces when Splash restarts with a
    /// different `vision` flag even under the same model name and context length.
    func testNoteServedModel_cachesVisionForOwnNameAndAliases_andReplacesOnRestart() throws {
        let base = "http://127.0.0.1:8000"
        let other = "http://127.0.0.1:1234"
        service.mainModelVisionCache = ["\(other)|qwen": false]

        let visionServed = try XCTUnwrap(
            ServedModel(names: ["org/vlm:Q4", "local"], contextLength: 65_536, vision: true))
        service.noteServedModel(visionServed, baseURLString: base + "/")
        XCTAssertEqual(service.mainModelVisionCache, [
            "\(base)|org/vlm:Q4": true,
            "\(base)|local": true,
            "\(other)|qwen": false,
        ])

        let textRestart = try XCTUnwrap(
            ServedModel(names: ["org/vlm:Q4", "local"], contextLength: 65_536, vision: false))
        service.noteServedModel(textRestart, baseURLString: base)
        XCTAssertEqual(service.mainModelVisionCache, [
            "\(base)|org/vlm:Q4": false,
            "\(base)|local": false,
            "\(other)|qwen": false,
        ])

        let unknownVisionRestart = try XCTUnwrap(
            ServedModel(names: ["org/vlm:Q4"], contextLength: 65_536, vision: nil))
        service.noteServedModel(unknownVisionRestart, baseURLString: base)
        XCTAssertEqual(service.mainModelVisionCache, ["\(other)|qwen": false])
    }

    /// With `Settings → Vision` off (`visionLLMConfig == nil`) and a cold cache, starting a step
    /// on a vision-capable Splash model resolves `ServedModel(vision: true)`, caches it in
    /// `noteServedModel` (zero extra `modelSupportsVision` probes), and keeps `analyze_image` in
    /// the advertised toolset. A text-only Splash model (`vision: false`) strips `analyze_image`.
    func testStepEntry_keepsAnalyzeImageWhenSplashModelSupportsVision_evenWithVisionOverrideOff() async {
        delegate.visionLLMConfig = nil
        delegate.globalLLMConfig = splashGlobal(model: "")
        client.served = ServedModel(names: ["org/vlm:Q4"], contextLength: 65_536, vision: true)

        start(toolIDs: [ToolNames.readFile, ToolNames.analyzeImage])
        await waitUntil("the request goes") { self.client.streamCalls >= 1 }
        await service.cancelStepExecution(stepID: stepID, taskID: taskID)

        let shippedNames = (client.sentTools.first ?? []).map(\.name)
        XCTAssertTrue(shippedNames.contains(ToolNames.analyzeImage),
                      "analyze_image must be advertised for a vision-capable Splash model: \(shippedNames)")
        XCTAssertEqual(client.visionProbes, 0, "noteServedModel must avoid redundant vision probe")
        XCTAssertEqual(service.mainModelVisionCache["\(globalURL.normalizedBaseURL)|org/vlm:Q4"], true)
    }

    func testStepEntry_stripsAnalyzeImageWhenSplashModelIsTextOnly_andVisionOverrideOff() async {
        delegate.visionLLMConfig = nil
        delegate.globalLLMConfig = splashGlobal(model: "")
        client.served = ServedModel(names: ["org/text:Q4"], contextLength: 65_536, vision: false)

        start(toolIDs: [ToolNames.readFile, ToolNames.analyzeImage])
        await waitUntil("the request goes") { self.client.streamCalls >= 1 }
        await service.cancelStepExecution(stepID: stepID, taskID: taskID)

        let shippedNames = (client.sentTools.first ?? []).map(\.name)
        XCTAssertFalse(shippedNames.contains(ToolNames.analyzeImage),
                       "text-only Splash model with Vision off must not advertise analyze_image: \(shippedNames)")
        XCTAssertEqual(client.visionProbes, 0)
    }

    /// When a role overrides to an unreachable server whose cached verdict was `vision: true` and
    /// pre-flight falls back to a text-only global server, `analyze_image` is stripped after
    /// fallback instead of leaking from the synchronous pre-flight tool resolution.
    func testStepEntry_preflightFallbackFromVisionOverrideToTextGlobal_stripsAnalyzeImage() async {
        delegate.visionLLMConfig = nil
        delegate.globalLLMConfig = splashGlobal(model: "org/text:Q4")
        service.mainModelVisionCache["\(refusedOverrideURL.normalizedBaseURL)|role-vlm"] = true
        client.served = ServedModel(names: ["org/text:Q4"], contextLength: 65_536, vision: false)

        start(
            roleOverride: LLMOverride(baseURLString: refusedOverrideURL, modelName: "role-vlm"),
            toolIDs: [ToolNames.readFile, ToolNames.analyzeImage])
        await waitUntil("the request goes") { self.client.streamCalls >= 1 }
        await service.cancelStepExecution(stepID: stepID, taskID: taskID)

        let shippedNames = (client.sentTools.first ?? []).map(\.name)
        XCTAssertFalse(shippedNames.contains(ToolNames.analyzeImage),
                       "fallback to text-only global must drop analyze_image: \(shippedNames)")
    }

    /// Non-server-chosen providers (LM Studio / Ollama) probe `modelSupportsVision` once at step
    /// entry when `visionLLMConfig == nil` and the role holds `analyze_image`, firing
    /// `onModelVisionObserved` and keeping `analyze_image` when `true`.
    func testStepEntry_lmStudioVisionModel_keepsAnalyzeImage_andNotifiesObserver() async {
        delegate.visionLLMConfig = nil
        delegate.globalLLMConfig = LLMConfig(
            provider: .lmStudio, baseURLString: globalURL, modelName: "qwen-vl")
        client.visionAnswer = true
        var observed: [(LLMConfig, Bool)] = []
        service.onModelVisionObserved = { observed.append(($0, $1)) }

        start(toolIDs: [ToolNames.readFile, ToolNames.analyzeImage])
        await waitUntil("the request goes") { self.client.streamCalls >= 1 }
        await service.cancelStepExecution(stepID: stepID, taskID: taskID)

        let shippedNames = (client.sentTools.first ?? []).map(\.name)
        XCTAssertTrue(shippedNames.contains(ToolNames.analyzeImage), "\(shippedNames)")
        XCTAssertEqual(client.visionProbes, 1)
        XCTAssertEqual(observed.count, 1)
        XCTAssertEqual(observed.first?.0.modelName, "qwen-vl")
        XCTAssertEqual(observed.first?.1, true)
    }
}

/// Answers the served-model question and the tool-calling probe from fields, counts every call,
/// and either throws `streamError` from the stream or streams one turn and holds until cancelled.
final class ServedModelStubClient: LLMClient, @unchecked Sendable {
    private let lock = NSLock()
    private var _served: ServedModel?
    private var _answersAsAnotherServer = false
    private var _streamError: LLMClientError?
    private var _servedModelProbes = 0
    private var _toolCallingProbes = 0
    private var _toolCallingAnswer: Bool? = true
    private var _visionProbes = 0
    private var _visionAnswer: Bool?
    private var _streamCalls = 0
    private var _sentConfigs: [LLMConfig] = []
    private var _sentMessages: [[ChatMessage]] = []
    private var _sentTools: [[ToolSchema]] = []
    private var _scriptedTurns: [[StreamEvent]] = []
    private var _scriptedErrorAfterTurn: LLMClientError?
    private var _onBeforeTurn: (@Sendable (Int) -> Void)?

    var served: ServedModel? {
        get { lock.withLock { _served } }
        set { lock.withLock { _served = newValue } }
    }
    var streamError: LLMClientError? {
        get { lock.withLock { _streamError } }
        set { lock.withLock { _streamError = newValue } }
    }
    /// The address answers with another server's listing (`.foreignServer`).
    var answersAsAnotherServer: Bool {
        get { lock.withLock { _answersAsAnotherServer } }
        set { lock.withLock { _answersAsAnotherServer = newValue } }
    }
    /// What `toolCallingSupport` answers — `nil` is the probe of a listing that could not be read.
    var toolCallingAnswer: Bool? {
        get { lock.withLock { _toolCallingAnswer } }
        set { lock.withLock { _toolCallingAnswer = newValue } }
    }
    var visionAnswer: Bool? {
        get { lock.withLock { _visionAnswer } }
        set { lock.withLock { _visionAnswer = newValue } }
    }
    var servedModelProbes: Int { lock.withLock { _servedModelProbes } }
    var toolCallingProbes: Int { lock.withLock { _toolCallingProbes } }
    var visionProbes: Int { lock.withLock { _visionProbes } }
    var streamCalls: Int { lock.withLock { _streamCalls } }
    var sentConfigs: [LLMConfig] { lock.withLock { _sentConfigs } }
    /// The messages of every request, in order.
    var sentMessages: [[ChatMessage]] { lock.withLock { _sentMessages } }
    /// The advertised tool schemas of every request, in order.
    var sentTools: [[ToolSchema]] { lock.withLock { _sentTools } }
    var scriptedTurns: [[StreamEvent]] {
        get { lock.withLock { _scriptedTurns } }
        set { lock.withLock { _scriptedTurns = newValue } }
    }
    var scriptedErrorAfterTurn: LLMClientError? {
        get { lock.withLock { _scriptedErrorAfterTurn } }
        set { lock.withLock { _scriptedErrorAfterTurn = newValue } }
    }
    var onBeforeTurn: (@Sendable (Int) -> Void)? {
        get { lock.withLock { _onBeforeTurn } }
        set { lock.withLock { _onBeforeTurn = newValue } }
    }

    func servedModel(config _: LLMConfig) async -> ServedModelReading {
        lock.withLock {
            _servedModelProbes += 1
            if _answersAsAnotherServer { return .foreignServer }
            return _served.map(ServedModelReading.served) ?? .unknown
        }
    }

    func toolCallingSupport(config _: LLMConfig) async -> Bool? {
        lock.withLock {
            _toolCallingProbes += 1
            return _toolCallingAnswer
        }
    }

    func modelSupportsVision(config _: LLMConfig) async -> Bool? {
        lock.withLock {
            _visionProbes += 1
            return _visionAnswer
        }
    }

    func streamChat(
        config: LLMConfig, messages: [ChatMessage], tools: [ToolSchema],
        logger _: NetworkLogger?, stepID _: String?, roleName _: String?
    ) -> AsyncThrowingStream<StreamEvent, Error> {
        let (error, turnIndex, scripted, afterError, hook): (
            LLMClientError?, Int, [StreamEvent]?, LLMClientError?, (@Sendable (Int) -> Void)?
        ) = lock.withLock {
            _streamCalls += 1
            _sentConfigs.append(config)
            _sentMessages.append(messages)
            _sentTools.append(tools)
            let next = _scriptedTurns.isEmpty ? nil : _scriptedTurns.removeFirst()
            let tail = next != nil ? _scriptedErrorAfterTurn : nil
            return (_streamError, _streamCalls, next, tail, _onBeforeTurn)
        }
        hook?(turnIndex)
        return AsyncThrowingStream { continuation in
            if let error {
                continuation.finish(throwing: error)
                return
            }
            if let scripted {
                for event in scripted {
                    continuation.yield(event)
                }
                if let afterError {
                    continuation.finish(throwing: afterError)
                } else {
                    continuation.finish()
                }
                return
            }
            let producer = Task.detached {
                continuation.yield(StreamEvent(contentDelta: "working"))
                while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(50)) }
                continuation.finish()
            }
            continuation.onTermination = { _ in producer.cancel() }
        }
    }

    func fetchModels(config _: LLMConfig, visionOnly _: Bool) async throws -> [LLMModelInfo] { [] }
}
