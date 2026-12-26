import XCTest
@testable import NanoTeams

@MainActor
final class QuickCaptureAutovisorTests: XCTestCase {

    private var tempDir: URL!
    private var storage: InMemoryConfigurationStorage!
    private var store: NTMSOrchestrator!
    private var controller: QuickCaptureController!

    override func setUp() async throws {
        try await super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("nt-qc-av-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        storage = InMemoryConfigurationStorage()
        let config = StoreConfiguration(storage: storage)
        store = TestOrchestrator.make(configuration: config)
        controller = QuickCaptureController(storage: storage)
        controller.store = store
        store.quickCaptureFormState = controller.formState
        store.onQuickCaptureStateChanged = { [weak controller] in
            controller?.refreshPanelIfVisible()
        }
    }

    override func tearDown() async throws {
        controller?._testReset()
        controller = nil
        store?.llmExecutionService.cancelAllExecutions()
        store = nil
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        try await super.tearDown()
    }

    func testSelectedTarget_persistsAcrossControllerInstances() {
        XCTAssertEqual(controller.selectedTarget, .tasks)
        controller.selectTarget(.autovisor)
        XCTAssertEqual(controller.selectedTarget, .autovisor)

        let second = QuickCaptureController(storage: storage)
        XCTAssertEqual(second.selectedTarget, .autovisor)
    }

    func testResolveMode_autovisorUnavailableReasons() async {
        controller.selectTarget(.autovisor)

        // 1. No real work folder
        if case .autovisorUnavailable(let reason) = controller.resolveMode() {
            XCTAssertEqual(reason, .noWorkFolder)
        } else {
            XCTFail("Expected .noWorkFolder")
        }

        // 2. Folder open, Autovisor disabled
        await store.openWorkFolder(tempDir)
        if case .autovisorUnavailable(let reason) = controller.resolveMode() {
            XCTAssertEqual(reason, .disabled)
        } else {
            XCTFail("Expected .disabled")
        }

        // 3. Enabled, External Agent driver
        _ = await store.setAutovisorEnabled(true, by: .person)
        await store.setAutovisorDriver(.externalAgent)
        if case .autovisorUnavailable(let reason) = controller.resolveMode() {
            XCTAssertEqual(reason, .externalAgent)
        } else {
            XCTFail("Expected .externalAgent")
        }

        // 4. Built-in driver → explicit manager taskID independent of activeTaskID
        await store.setAutovisorDriver(.builtInModel)
        XCTAssertNil(store.activeTaskID)
        if let id = store.autovisorTaskID {
            store.stopEngineForTask(id)
        }
        let mode = controller.resolveMode()
        if case .autovisorReady(let taskID, _) = mode {
            XCTAssertEqual(taskID, store.autovisorTaskID)
            XCTAssertEqual(controller.resolvedTargetTaskID(for: mode), store.autovisorTaskID)
        } else {
            XCTFail("Expected .autovisorReady, got \(mode)")
        }
    }

    func testPresentationPolicy_focusExpectationAgreesForNewModes() {
        let ready = QuickCaptureMode.autovisorReady(taskID: 7, lastMessage: "Hi")
        XCTAssertTrue(QuickCapturePresentationPolicy.agreesWithFocusExpectation(ready))
        XCTAssertEqual(QuickCapturePresentationPolicy.submitAction(for: ready), .sendAutovisorMessage)
        XCTAssertTrue(ready.composerBindsAnswerBuckets)

        let unavail = QuickCaptureMode.autovisorUnavailable(reason: .disabled)
        XCTAssertTrue(QuickCapturePresentationPolicy.agreesWithFocusExpectation(unavail))
        XCTAssertEqual(QuickCapturePresentationPolicy.submitAction(for: unavail), .disabled)
        XCTAssertFalse(unavail.composerBindsAnswerBuckets)
        XCTAssertFalse(controller.formState.canSubmit(mode: unavail))
    }

    func testSubmitAutovisorMessage_queuesAndRespectsKeepOpenInChat() async throws {
        await store.openWorkFolder(tempDir)
        _ = await store.setAutovisorEnabled(true, by: .person)
        let managerID = try XCTUnwrap(store.autovisorTaskID)
        controller.selectTarget(.autovisor)

        // Simulate panel visible & keepOpenInChat = true
        controller.keepOpenInChat = true
        controller._testIsPanelVisible = true
        controller.formState.answerText = "Summarize my week"
        XCTAssertTrue(controller.formState.canSubmit(mode: controller.resolveMode()))

        XCTAssertTrue(controller.submitAutovisorMessage())
        XCTAssertEqual(controller.formState.answerText, "")
        XCTAssertTrue(controller.isPanelVisible, "keepOpenInChat == true keeps overlay open")
        XCTAssertEqual(controller.formState.queuedMessages(for: managerID).first?.text, "Summarize my week")

        // keepOpenInChat = false dismisses overlay
        controller.keepOpenInChat = false
        controller.formState.answerText = "Second note"
        XCTAssertTrue(controller.submitAutovisorMessage())
        XCTAssertFalse(controller.isPanelVisible, "keepOpenInChat == false dismisses overlay")
    }

    func testHeadlessRefreshCallback_firesWithoutMainLayoutView() async {
        var fires = 0
        store.onQuickCaptureStateChanged = { fires += 1 }
        await store.openWorkFolder(tempDir)
        XCTAssertGreaterThan(fires, 0, "orchestrator state mutations must invoke onQuickCaptureStateChanged")
    }

    func testSupervisorQuestionInbox_idleParkAfterAnsweredForm_ignoresOldFormCall() {
        let earlierTime = Date(timeIntervalSince1970: 1_777_674_000)
        let askTime = Date(timeIntervalSince1970: 1_777_674_300)
        let laterTime = Date(timeIntervalSince1970: 1_777_674_600)
        let form = SupervisorInquiry(
            headline: "Pick slot",
            questions: [
                SupervisorInquiryQuestion(
                    id: "q1",
                    prompt: "Time?",
                    kind: .singleChoice,
                    options: [
                        SupervisorInquiryOption(id: "a", label: "10pm"),
                        SupervisorInquiryOption(id: "b", label: "11pm"),
                    ]
                ),
            ]
        )
        let formArgs = #"{"headline":"Pick slot","questions":[{"id":"q1","prompt":"Time?","kind":"single_choice","options":[{"id":"a","label":"10pm"},{"id":"b","label":"11pm"}]}]}"#
        let oldAsk = StepToolCall(createdAt: askTime, name: ToolNames.askSupervisorForm, argumentsJSON: formArgs)
        var step = StepExecution(
            id: "manager",
            role: .autovisor,
            title: "Manager",
            expectedArtifacts: [],
            status: .running,
            toolCalls: [oldAsk],
            needsSupervisorInput: true,
            supervisorQuestion: AutovisorConstants.idleParkQuestion,
            supervisorAnswer: nil
        )
        step.supervisorInquiry = form
        step.llmConversation = [
            LLMMessage(createdAt: earlierTime, role: .assistant, content: "Which slot do you prefer?"),
            LLMMessage(createdAt: laterTime, role: .assistant, content: "All booked for 10pm!"),
        ]
        let pending = SupervisorQuestionInbox.pending(taskID: 1, steps: [step]).first
        XCTAssertEqual(pending?.headline, AutovisorConstants.idleParkQuestion)
        XCTAssertNil(pending?.inquiry, "idle park after an answered form must not resurface the old questionnaire")
        XCTAssertEqual(pending?.paired?.content, "All booked for 10pm!",
                       "idle park must pair with latest assistant turn (atOrBefore: nil), not pre-form turn")

        // Not a pending human inquiry once idle-parked
        let task = NTMSTask(
            id: 1, title: "Autovisor", supervisorTask: "Assist",
            runs: [Run(id: 0, steps: [step], roleStatuses: [step.id: .working])]
        )
        XCTAssertFalse(NTMSOrchestrator.taskHasPendingHumanInquiry(task))

        // Active ask_supervisor_form IS a pending human inquiry
        var inquiryStep = step
        inquiryStep.supervisorQuestion = "Pick slot"
        inquiryStep.supervisorInquiry = form
        let inquiryTask = NTMSTask(
            id: 1, title: "Autovisor", supervisorTask: "Assist",
            runs: [Run(id: 0, steps: [inquiryStep], roleStatuses: [inquiryStep.id: .working])]
        )
        XCTAssertTrue(NTMSOrchestrator.taskHasPendingHumanInquiry(inquiryTask))
    }

    func testStoreConfiguration_macOSPolicyAndQ20OverrideIsolationAndResidencyFingerprint() throws {
        let localStorage = InMemoryConfigurationStorage()
        let config = StoreConfiguration(storage: localStorage)
        var policy = MacOSIntegrationPolicy.default
        policy.masterEnabled = true
        policy.calendar.enabled = true
        policy.judgeOverride = LLMOverride(baseURLString: "http://127.0.0.1:8000", modelName: "", provider: .splash)
        config.macOSIntegrationsPolicy = policy
        config.macOSJudgeLLMOverride = LLMOverride(baseURLString: "http://127.0.0.1:8000", modelName: "", provider: .splash)

        // Main policy blob strips judgeOverride (Q-20 isolation).
        let rawBlob = try XCTUnwrap(localStorage.object(forKey: UserDefaultsKeys.macOSIntegrationsPolicy) as? Data)
        let decodedBlob = try JSONCoderFactory.makeDateDecoder().decode(MacOSIntegrationPolicy.self, from: rawBlob)
        XCTAssertNil(decodedBlob.judgeOverride)

        // adoptServedModel updates macOSJudgeLLMOverride
        let served = try XCTUnwrap(ServedModel(names: ["org/served:Q4"], contextLength: nil))
        config.adoptServedModel(served, baseURL: "http://127.0.0.1:8000", provider: .splash)
        XCTAssertEqual(config.macOSJudgeLLMOverride?.modelName, "org/served:Q4")
        XCTAssertEqual(config.effectiveMacOSIntegrationsPolicy.judgeOverride?.modelName, "org/served:Q4")

        // Reload from same storage
        let reloaded = StoreConfiguration(storage: localStorage)
        XCTAssertTrue(reloaded.macOSIntegrationsPolicy.masterEnabled)
        XCTAssertEqual(reloaded.macOSJudgeLLMOverride?.modelName, "org/served:Q4")

        // resetToDefaults clears both
        reloaded.resetToDefaults()
        XCTAssertEqual(reloaded.macOSIntegrationsPolicy, .default)
        XCTAssertNil(reloaded.macOSJudgeLLMOverride)
    }

    func testHeadlessConfig_macOSFieldsTypedDecodeAndRoundTrip() throws {
        let json = """
        {
          "projectPath": "/tmp/demo",
          "taskTitle": "Demo",
          "supervisorTask": "Check calendar",
          "macOSIntegrationsEnabled": true,
          "macOSJudgeEnabled": false,
          "macOSJudgeRestrictionLevel": "strict"
        }
        """
        let decoded = try JSONDecoder().decode(HeadlessConfig.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.macOSIntegrationsEnabled, true)
        XCTAssertEqual(decoded.macOSJudgeEnabled, false)
        XCTAssertEqual(decoded.macOSJudgeRestrictionLevel, .strict)

        let reencoded = try JSONDecoder().decode(HeadlessConfig.self, from: try JSONEncoder().encode(decoded))
        XCTAssertEqual(reencoded.macOSJudgeRestrictionLevel, .strict)

        // Invalid restriction level rejected at decode time
        let invalid = """
        {
          "projectPath": "/tmp/demo",
          "taskTitle": "Demo",
          "supervisorTask": "Check calendar",
          "macOSJudgeRestrictionLevel": "off"
        }
        """
        XCTAssertThrowsError(try JSONDecoder().decode(HeadlessConfig.self, from: Data(invalid.utf8)))
    }

    func testSubmitAutovisorMessage_doesNotDoubleEmbedAttachments_andSupportsClipsOnly() async throws {
        await store.openWorkFolder(tempDir)
        _ = await store.setAutovisorEnabled(true, by: .person)
        let managerID = try XCTUnwrap(store.autovisorTaskID)
        store.stopEngineForTask(managerID)
        store.configuration.embedFilesInPrompt = true
        controller.selectTarget(.autovisor)
        controller.keepOpenInChat = true
        controller._testIsPanelVisible = true

        // Stage a small text file; submitAutovisorMessage must queue RAW text + attachment
        // so SupervisorMessageQueueService embeds it exactly ONCE on drain (never twice).
        let noteURL = tempDir.appendingPathComponent("agenda.txt")
        try "UNIQUE_AGENDA_TOKEN_42".write(to: noteURL, atomically: true, encoding: .utf8)
        let staged = try XCTUnwrap(store.stageAttachment(url: noteURL, draftID: controller.formState.draftID))

        controller.formState.answerText = "Review this"
        controller.formState.answerAttachments = [staged]
        XCTAssertTrue(controller.submitAutovisorMessage())

        let queued = try XCTUnwrap(controller.formState.queuedMessages(for: managerID).first)
        XCTAssertEqual(queued.text, "Review this", "raw text must not pre-embed attachment before queue drain")
        XCTAssertEqual(queued.attachments.count, 1)
        XCTAssertFalse(queued.text.contains("UNIQUE_AGENDA_TOKEN_42"))

        // Clips-only send preserves clippedTexts for drain.
        controller.formState.clearQueuedMessages(for: managerID)
        controller.formState.answerClippedTexts = [Clip(text: "Clipped snippet")]
        XCTAssertTrue(controller.submitAutovisorMessage())
        let clipMessage = try XCTUnwrap(controller.formState.queuedMessages(for: managerID).first)
        XCTAssertEqual(clipMessage.clippedTexts, ["Clipped snippet"])
    }

    func testSelectTarget_clearsIsSubmittingAnswerAndIsolatesDrafts() async throws {
        await store.openWorkFolder(tempDir)
        _ = await store.setAutovisorEnabled(true, by: .person)
        controller.isSubmittingAnswer = true
        controller.selectTarget(.autovisor)
        XCTAssertFalse(controller.isSubmittingAnswer)

        controller.isSubmittingAnswer = true
        controller.selectTarget(.tasks)
        XCTAssertFalse(controller.isSubmittingAnswer, "switching back to .tasks must also clear isSubmittingAnswer")

        // Headless refresh fires on run-start claim/release and engine stop.
        let managerID = try XCTUnwrap(store.autovisorTaskID)
        var fires = 0
        store.onQuickCaptureStateChanged = { fires += 1 }
        if let claim = store.claimRunStart(taskID: managerID) {
            XCTAssertGreaterThan(fires, 0)
            let afterClaim = fires
            store.releaseRunStart(taskID: managerID, claim: claim)
            XCTAssertGreaterThan(fires, afterClaim)
        }
        let beforeStop = fires
        store.stopEngine(for: managerID, captureSnapshot: false)
        XCTAssertGreaterThan(fires, beforeStop)
    }

    func testResolveAutovisorMode_formIdleParkRunningInitializingCancelAndQueueRouting() async throws {
        await store.openWorkFolder(tempDir)
        _ = await store.setAutovisorEnabled(true, by: .person)
        let managerID = try XCTUnwrap(store.autovisorTaskID)
        store.stopEngineForTask(managerID)
        let roleID = store.autovisorRole?.id ?? AutovisorConstants.managerRoleSystemID
        var task = try XCTUnwrap(store.loadedTask(managerID))
        let team = store.resolvedTeam(for: task)

        controller.selectTarget(.autovisor)

        // 1. Open `ask_supervisor_form` -> .supervisorAnswer
        let form = SupervisorInquiry(
            headline: "Pick slot",
            questions: [
                SupervisorInquiryQuestion(
                    id: "q1", prompt: "Slot?", kind: .singleChoice,
                    options: [.init(id: "a", label: "22:00"), .init(id: "b", label: "23:00")]
                ),
            ]
        )
        var formStep = StepExecution(
            id: roleID, role: .autovisor, title: "Manager", expectedArtifacts: [],
            status: .needsSupervisorInput, needsSupervisorInput: true, supervisorQuestion: "Pick slot")
        formStep.supervisorInquiry = form
        formStep.llmConversation = [LLMMessage(role: .assistant, content: "Choose a slot")]
        task.runs = [Run(id: 0, steps: [formStep], roleStatuses: [roleID: .working], teamID: team.id)]
        store.refreshBackgroundTaskInMemory(task)

        let formMode = controller.resolveMode()
        if case .supervisorAnswer(let session) = formMode {
            XCTAssertEqual(session.selected.taskID, managerID)
            XCTAssertEqual(session.selected.inquiry?.headline, "Pick slot")
        } else {
            XCTFail("Expected .supervisorAnswer for active form, got \(formMode)")
        }

        // 2. Idle park (`wait_for_events`) with no open form -> .autovisorReady with latest assistant content
        var idleStep = StepExecution(
            id: roleID, role: .autovisor, title: "Manager", expectedArtifacts: [],
            status: .needsSupervisorInput, needsSupervisorInput: true,
            supervisorQuestion: AutovisorConstants.idleParkQuestion)
        idleStep.llmConversation = [
            LLMMessage(role: .assistant, content: "All done for tonight."),
            LLMMessage(role: .assistant, content: "   "),
        ]
        task.runs = [Run(id: 0, steps: [idleStep], roleStatuses: [roleID: .working], teamID: team.id)]
        store.refreshBackgroundTaskInMemory(task)

        let idleMode = controller.resolveMode()
        if case .autovisorReady(let tid, let lastMessage) = idleMode {
            XCTAssertEqual(tid, managerID)
            XCTAssertEqual(lastMessage, "All done for tonight.")
        } else {
            XCTFail("Expected .autovisorReady on idle park, got \(idleMode)")
        }

        // 3. Running engine state -> .taskWorking with resolved role name
        var runStep = StepExecution(id: roleID, role: .autovisor, title: "Manager", expectedArtifacts: [], status: .running)
        runStep.llmConversation = [LLMMessage(role: .assistant, content: "   ")]
        task.runs = [Run(id: 0, steps: [runStep], roleStatuses: [roleID: .working], teamID: team.id)]
        store.refreshBackgroundTaskInMemory(task)
        store.engineState[managerID] = .running
        let workingMode = controller.resolveMode()
        if case .taskWorking(let name, let isChat) = workingMode {
            XCTAssertFalse(name.isEmpty)
            XCTAssertTrue(isChat)
            XCTAssertEqual(controller.resolvedTargetTaskID(for: workingMode), managerID)
        } else {
            XCTFail("Expected .taskWorking, got \(workingMode)")
        }
        store.engineState[managerID] = .paused

        // 4. Initializing run -> .taskInitializing
        let claim = try XCTUnwrap(store.claimRunStart(taskID: managerID))
        let initMode = controller.resolveMode()
        if case .taskInitializing(let isChat) = initMode {
            XCTAssertTrue(isChat)
        } else {
            XCTFail("Expected .taskInitializing, got \(initMode)")
        }
        store.releaseRunStart(taskID: managerID, claim: claim)

        // 5. No assistant text -> lastMessage nil; renderIdentity & canSubmit with attachment / clip
        let readyNil = controller.resolveMode()
        XCTAssertTrue(QuickCapturePresentationPolicy.renderIdentity(of: readyNil).hasPrefix("autovisorReady"))
        XCTAssertTrue(QuickCapturePresentationPolicy.renderIdentity(of: .autovisorReady(taskID: managerID, lastMessage: "Hi")).contains("Hi"))
        XCTAssertTrue(QuickCapturePresentationPolicy.renderIdentity(of: .autovisorUnavailable(reason: .noWorkFolder)).contains("noWorkFolder"))
        XCTAssertEqual(QuickCaptureVisualMode(.autovisorReady(taskID: managerID, lastMessage: nil)), .autovisorReady)
        XCTAssertEqual(QuickCaptureVisualMode(.autovisorUnavailable(reason: .disabled)), .autovisorUnavailable)

        let noteURL = tempDir.appendingPathComponent("draft.txt")
        try "note".write(to: noteURL, atomically: true, encoding: .utf8)
        let staged = try XCTUnwrap(store.stageAttachment(url: noteURL, draftID: controller.formState.draftID))
        controller.formState.answerText = "   "
        XCTAssertFalse(controller.formState.canSubmit(mode: readyNil))
        controller.formState.answerAttachments = [staged]
        XCTAssertTrue(controller.formState.canSubmit(mode: readyNil))
        controller.formState.answerAttachments = []
        controller.formState.answerClippedTexts = [Clip(text: "clip")]
        XCTAssertTrue(controller.formState.canSubmit(mode: readyNil))

        // 6. cancelDraft on .autovisor removes staged attachment & clears answer draft
        controller.formState.answerAttachments = [staged]
        controller.formState.answerText = "unsent"
        controller.cancelDraft()
        XCTAssertEqual(controller.formState.answerText, "")
        XCTAssertTrue(controller.formState.answerAttachments.isEmpty)

        // 7. Empty submitAutovisorMessage returns false; submitQueuedMessageFromForm routes to Autovisor
        XCTAssertFalse(controller.submitAutovisorMessage())
        controller.keepOpenInChat = true
        controller.formState.answerText = "via queue form"
        controller.submitQueuedMessageFromForm()
        XCTAssertEqual(controller.formState.queuedMessages(for: managerID).last?.text, "via queue form")
        XCTAssertTrue(store.hasQueuedHumanMessage(forTaskID: managerID))
        controller.formState.clearQueuedMessages(for: managerID)
        XCTAssertFalse(store.hasQueuedHumanMessage(forTaskID: managerID))

        // 8. selectTarget while panel visible switches modes cleanly & submitAction closure dispatches
        controller.selectTarget(.tasks)
        controller._testIsPanelVisible = true
        controller.selectTarget(.autovisor)
        XCTAssertEqual(controller.selectedTarget, .autovisor)
        controller.formState.answerText = "via submitAction"
        controller.submitAction(for: .autovisorReady(taskID: managerID, lastMessage: nil))()
        XCTAssertEqual(controller.formState.queuedMessages(for: managerID).last?.text, "via submitAction")

        // 9. Evicted (unloaded) manager task triggers async ensureTaskLoaded on selectTarget
        XCTAssertNil(controller.resolvedTargetTaskID(for: .overlay))
        XCTAssertNil(controller.resolvedTargetTaskID(for: .autovisorUnavailable(reason: .disabled)))
        XCTAssertNil(controller.resumeRunForTesting)
        controller.selectTarget(.tasks)
        store.evictLoadedTask(managerID)
        controller.selectTarget(.autovisor)
        await Task.yield()

        // 10. Running Autovisor step whose role ID does not match any role in team exercises fallbacks.
        await store.ensureTaskLoaded(managerID)
        if var managerTask = store.loadedTask(managerID) {
            let unknownRoleStep = StepExecution(
                id: "unknown_role_id", role: .autovisor, title: "Fallback",
                expectedArtifacts: [], status: .running)
            managerTask.runs = [Run(id: 0, steps: [unknownRoleStep], roleStatuses: ["unknown_role_id": .working], teamID: team.id)]
            store.refreshBackgroundTaskInMemory(managerTask)
            store.engineState[managerID] = .running
            let fbWorking = controller.resolveMode()
            if case .taskWorking(let name, _) = fbWorking {
                XCTAssertFalse(name.isEmpty)
            } else {
                XCTFail("Expected .taskWorking fallback, got \(fbWorking)")
            }
            // Pending question with unknown stepID falls back to store.autovisorRole.
            let unknownQStep = StepExecution(
                id: "unknown_q_id", role: .autovisor, title: "Fallback",
                expectedArtifacts: [], status: .needsSupervisorInput,
                needsSupervisorInput: true, supervisorQuestion: "Need input?")
            managerTask.runs = [Run(id: 0, steps: [unknownQStep], roleStatuses: ["unknown_q_id": .working], teamID: team.id)]
            store.refreshBackgroundTaskInMemory(managerTask)
            store.engineState[managerID] = .paused
            let unknownQMode = controller.resolveMode()
            if case .supervisorAnswer(let session) = unknownQMode {
                XCTAssertEqual(session.selected.question, "Need input?")
            } else {
                XCTFail("Expected .supervisorAnswer fallback, got \(unknownQMode)")
            }
        }

        // 11. Autovisor enabled with nil autovisorTaskID reports .taskInitializing.
        await store.mutateWorkFolder { $0.state.autovisorTaskID = nil }
        if case .taskInitializing(let isChat) = controller.resolveMode() {
            XCTAssertTrue(isChat)
        } else {
            XCTFail("Expected .taskInitializing when autovisorTaskID is nil")
        }

        // 12. Autovisor team stripped -> fallbackRoleName defaults to "Autovisor".
        await store.mutateWorkFolder {
            $0.state.autovisorTaskID = managerID
            $0.teams.removeAll { $0.templateID == AutovisorConstants.teamTemplateID }
        }
        let strippedMode = controller.resolveMode()
        if case .supervisorAnswer(let session) = strippedMode {
            XCTAssertNil(session.selected.roleDefinition)
            XCTAssertEqual(session.selected.role, .autovisor)
        } else {
            XCTFail("Expected .supervisorAnswer with nil roleDefinition fallback, got \(strippedMode)")
        }

        // 13. togglePanel warm/cold route & QuickCapturePanel deinit (store = nil avoids touching default storage).
        controller._testIsPanelVisible = false
        controller.togglePanel()
        XCTAssertTrue(controller.isPanelVisible)
        controller.dismissPanel()
        XCTAssertFalse(controller.isPanelVisible)
        let coldController = QuickCaptureController(storage: InMemoryConfigurationStorage())
        coldController.store = nil
        coldController._testIsPanelVisible = false
        coldController.togglePanel()
        let showDeadline = Date().addingTimeInterval(2.0)
        while !coldController.isPanelVisible, Date() < showDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(coldController.isPanelVisible)
        coldController.dismissPanel()
        XCTAssertFalse(coldController.isPanelVisible)
        coldController._testReset()
        do {
            let ephemeralPanel = QuickCapturePanel()
            XCTAssertFalse(ephemeralPanel.isVisible)
            XCTAssertFalse(ephemeralPanel.isReleasedWhenClosed)
        }
    }
}
