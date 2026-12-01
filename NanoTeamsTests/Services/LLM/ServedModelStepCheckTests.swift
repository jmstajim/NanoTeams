import XCTest

@testable import NanoTeams

/// The strict served-model rule, driven through the REAL `startStepExecution`.
///
/// On a server that chooses its model (Splash), a step checks — after the reachability
/// pre-flight, before the tool-calling mode is resolved and PINNED — that the server serves the
/// configured name. The order is the point: a name the server does not list makes
/// `toolCallingSupport` answer `nil`, the resolver fall closed to prompt-taught, and the pin keeps
/// that for the life of the step. So a routine model switch on the server must fail the step with
/// the one error that names the fix (`ModelNotServed` + the remedy for the slot the config came
/// from), and never silently pin the wrong mode.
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
        roleOverride: LLMOverride? = nil, configure: (inout StepExecution) -> Void = { _ in }
    ) {
        let role = TeamRoleDefinition(
            id: stepID, name: "Software Engineer", prompt: "p",
            toolIDs: [], usePlanningPhase: false,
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

    // MARK: - A stale name fails BEFORE the mode is pinned

    /// RED: move the check below `pinToolCallingMode` → the step pins `.promptTaught` for a model
    /// the server does not serve (`toolCallingMode` non-nil) and the probe is spent first.
    func testStaleName_failsTheStep_beforeTheModeIsResolvedOrPinned() async {
        delegate.globalLLMConfig = splashGlobal(model: "org/old:Q4")
        client.served = ServedModel(names: ["org/new:Q4"], contextLength: 65_536)

        start()
        await waitForFailure()

        XCTAssertEqual(client.toolCallingProbes, 0, "the mode was resolved for a model the server does not serve")
        XCTAssertNil(step?.toolCallingMode, "a mode was pinned on a step that never sent a request")
        XCTAssertEqual(client.streamCalls, 0, "nothing is sent for a name the server said it does not serve")
        XCTAssertEqual(client.servedModelProbes, 1)
        XCTAssertEqual(
            failureNote,
            "LLM error: Splash at \(globalURL) does not serve 'org/old:Q4'. It serves 'org/new:Q4' now. "
                + "Select 'org/new:Q4' in Settings → LLM, or restart Splash with 'org/old:Q4'.")
    }

    /// A blank name is refused the same way, naming what to select.
    func testBlankName_failsTheStep_namingTheServedModel() async {
        delegate.globalLLMConfig = splashGlobal(model: "")
        client.served = ServedModel(names: ["org/new:Q4"], contextLength: nil)

        start()
        await waitForFailure()

        XCTAssertEqual(client.streamCalls, 0)
        XCTAssertNil(step?.toolCallingMode)
        XCTAssertEqual(
            failureNote,
            "LLM error: No model is selected for Splash at \(globalURL). It serves 'org/new:Q4' now. "
                + "Select 'org/new:Q4' in Settings → LLM.")
    }

    // MARK: - A served name runs

    /// The served model's alias is the model: the step proceeds, probes and pins as ever.
    func testAlias_runs_andPinsTheModeAsEver() async {
        delegate.globalLLMConfig = splashGlobal(model: "local")
        client.served = ServedModel(names: ["org/new:Q4", "local"], contextLength: nil)

        start()
        await waitUntil("the request goes") { self.client.streamCalls >= 1 }
        await service.cancelStepExecution(stepID: stepID, taskID: taskID)

        XCTAssertEqual(client.toolCallingProbes, 1)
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

    // MARK: - The slot travels with the config that won

    /// A model-only override on the global's server runs without a pre-flight, and its config
    /// came from the role's override — so the remedy names the role's LLM tab.
    /// RED: always pass `.global` → the person is sent to Settings → LLM, whose model is fine.
    func testModelOnlyOverride_namesTheRolesLLMTab() async {
        delegate.globalLLMConfig = splashGlobal(model: "org/new:Q4")
        client.served = ServedModel(names: ["org/new:Q4"], contextLength: nil)

        start(roleOverride: LLMOverride(modelName: "org/old:Q4"))
        await waitForFailure()

        XCTAssertEqual(
            failureNote,
            "LLM error: Splash at \(globalURL) does not serve 'org/old:Q4'. It serves 'org/new:Q4' now. "
                + "Select 'org/new:Q4' in the role's LLM tab, or restart Splash with 'org/old:Q4'.")
    }

    /// The same failure arriving from the SERVER mid-step (its own 404) names the same slot.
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
    /// with it to the global slot: a stale global name names Settings → LLM, not the role.
    /// RED: keep `stepRuntime.effectiveSlot` after the pre-flight → "the role's LLM tab" for a
    /// name configured in Settings.
    func testOverrideThatFellBackToGlobal_namesSettings() async {
        delegate.globalLLMConfig = splashGlobal(model: "org/old:Q4")
        client.served = ServedModel(names: ["org/new:Q4"], contextLength: nil)

        start(roleOverride: LLMOverride(baseURLString: refusedOverrideURL, modelName: "role-m"))
        await waitForFailure()

        XCTAssertEqual(
            failureNote,
            "LLM error: Splash at \(globalURL) does not serve 'org/old:Q4'. It serves 'org/new:Q4' now. "
                + "Select 'org/new:Q4' in Settings → LLM, or restart Splash with 'org/old:Q4'.")
        let notes = step?.llmConversation.filter { $0.role == .system }.map(\.content) ?? []
        XCTAssertTrue(notes.contains { $0.contains("unavailable, using default") }, "\(notes)")
    }

    // MARK: - What a failed step re-enters as

    /// The check fails a step AFTER the pre-flight wrote its note and BEFORE anything was sent, so
    /// the step's record holds that note and nothing the model wrote or was told. Fixed and
    /// resumed, it must start as the fresh step it is: the whole prompt, and a mode resolved for
    /// the model the server now serves.
    ///
    /// RED: replay a display record that holds only the pre-flight's `.system` notes → the
    /// re-entry sends that note alone, with no role prompt and no brief, under `.promptTaught`
    /// (`toolCallingProbes == 0`).
    func testAFailureAfterAPreflightFallback_reEntersAsAFreshStep() async {
        delegate.globalLLMConfig = splashGlobal(model: "org/old:Q4")
        client.served = ServedModel(names: ["org/new:Q4"], contextLength: nil)
        start(roleOverride: LLMOverride(baseURLString: refusedOverrideURL, modelName: "role-m"))
        await waitForFailure()
        XCTAssertEqual(step?.wireTranscript, [], "the premise: nothing was sent")
        XCTAssertFalse(step?.llmConversation.isEmpty ?? true, "the premise: the pre-flight's note is on the record")

        // "Use org/new:Q4", then resume.
        delegate.globalLLMConfig = splashGlobal(model: "org/new:Q4")
        reenter()
        await waitUntil("the request goes") { self.client.streamCalls >= 1 }
        await service.cancelStepExecution(stepID: stepID, taskID: taskID)

        let sent = client.sentMessages.first ?? []
        XCTAssertTrue(sent.contains { ($0.content ?? "").contains("Implement M2.") }, "the brief is sent: \(sent)")
        XCTAssertFalse(
            sent.contains { ($0.content ?? "").contains("unavailable, using default") },
            "an app note to the person is not a turn of the conversation: \(sent)")
        XCTAssertEqual(client.toolCallingProbes, 1, "a fresh step asks the provider")
        XCTAssertEqual(step?.toolCallingMode, .native)
    }

    /// A RE-ENTRY is checked too, before its pinned mode replays a transcript: a step resumed after
    /// the server was restarted with another model fails with the remedy and sends nothing — and
    /// keeps the pin and the transcript it holds, so fixing the name continues the same
    /// conversation.
    ///
    /// RED: run the check only where no mode is pinned → the re-entry replays its transcript to a
    /// server that serves another model (`streamCalls == 1`).
    func testAReEntry_isCheckedToo_andKeepsItsPinAndTranscript() async {
        delegate.globalLLMConfig = splashGlobal(model: "org/old:Q4")
        client.served = ServedModel(names: ["org/new:Q4"], contextLength: nil)
        let wire = [ChatMessage(role: .system, content: "sys"), ChatMessage(role: .user, content: "brief")]
        start { step in
            step.toolCallingMode = .native
            step.wireTranscript = wire
        }
        await waitForFailure()

        XCTAssertEqual(client.streamCalls, 0)
        XCTAssertEqual(client.toolCallingProbes, 0)
        XCTAssertEqual(step?.toolCallingMode, .native)
        XCTAssertEqual(step?.wireTranscript, wire)
        XCTAssertEqual(
            failureNote,
            "LLM error: Splash at \(globalURL) does not serve 'org/old:Q4'. It serves 'org/new:Q4' now. "
                + "Select 'org/new:Q4' in Settings → LLM, or restart Splash with 'org/old:Q4'.")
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
        XCTAssertEqual(service.probedToolCallingSupport, ["\(other)|qwen": true])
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
        XCTAssertEqual(service.probedToolCallingSupport, [:], "another window is another reading")
        XCTAssertEqual(service.probedContextLengths, ["\(base)|org/new:Q4": 8_192])
    }

    /// A listing that states no window records none — a guess would be worse than a probe.
    func testNoteServedModel_withoutAWindow_onlyForgets() {
        let base = "http://127.0.0.1:8000"
        service.probedContextLengths = ["\(base)|org/old:Q4": 131_072]
        service.noteServedModel(ServedModel(names: ["org/new:Q4"], contextLength: nil)!, baseURLString: base)
        XCTAssertTrue(service.probedContextLengths.isEmpty)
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
    private var _streamCalls = 0
    private var _sentMessages: [[ChatMessage]] = []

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
    var servedModelProbes: Int { lock.withLock { _servedModelProbes } }
    var toolCallingProbes: Int { lock.withLock { _toolCallingProbes } }
    var streamCalls: Int { lock.withLock { _streamCalls } }
    /// The messages of every request, in order.
    var sentMessages: [[ChatMessage]] { lock.withLock { _sentMessages } }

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

    func streamChat(
        config _: LLMConfig, messages: [ChatMessage], tools _: [ToolSchema],
        logger _: NetworkLogger?, stepID _: String?, roleName _: String?
    ) -> AsyncThrowingStream<StreamEvent, Error> {
        let error: LLMClientError? = lock.withLock {
            _streamCalls += 1
            _sentMessages.append(messages)
            return _streamError
        }
        return AsyncThrowingStream { continuation in
            if let error {
                continuation.finish(throwing: error)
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
