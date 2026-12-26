import Foundation
import XCTest

@testable import NanoTeams

/// RED: skip context-compaction guards, alter tool-resolution fallbacks, or misclassify connection errors in `Services/LLM/` → the corresponding return/error assertion fails.
@MainActor
final class LLMServicesTailCoverageTests: XCTestCase {

    private var service: LLMExecutionService!
    private var mockDelegate: MockLLMExecutionDelegate!

    override func setUp() async throws {
        try await super.setUp()
        service = LLMExecutionService(repository: NTMSRepository())
        mockDelegate = MockLLMExecutionDelegate()
        service.attach(delegate: mockDelegate)
    }

    override func tearDown() async throws {
        mockDelegate = nil
        service = nil
        try await super.tearDown()
    }

    // MARK: - Test Doubles

    private final class FailingNetworkSession: NetworkSession, @unchecked Sendable {
        let errorToThrow: Error

        init(errorToThrow: Error) {
            self.errorToThrow = errorToThrow
        }

        func sessionData(for request: URLRequest) async throws -> (Data, URLResponse) {
            throw errorToThrow
        }

        func sessionBytes(for request: URLRequest) async throws -> (URLSession.AsyncBytes, URLResponse) {
            throw errorToThrow
        }
    }

    // MARK: - LLMConnectionChecker

    func testCheckWithMessage_offlineAndOtherTransportErrors_reportActionableMessages() async {
        let offlineSession = FailingNetworkSession(errorToThrow: URLError(.notConnectedToInternet))
        let offlineResult = await LLMConnectionChecker.checkWithMessage(
            baseURL: "http://127.0.0.1:1234",
            provider: .lmStudio,
            session: offlineSession
        )
        XCTAssertFalse(offlineResult.isReachable)
        XCTAssertNil(offlineResult.statusCode)
        XCTAssertEqual(offlineResult.message, "Device is offline. Connect to a network and try again.")

        let otherSession = FailingNetworkSession(errorToThrow: URLError(.networkConnectionLost))
        let otherResult = await LLMConnectionChecker.checkWithMessage(
            baseURL: "http://127.0.0.1:1234",
            provider: .lmStudio,
            session: otherSession
        )
        XCTAssertFalse(otherResult.isReachable)
        XCTAssertNil(otherResult.statusCode)
        XCTAssertTrue(otherResult.message.contains("Could not reach LM Studio at http://127.0.0.1:1234:"))
    }

    // MARK: - ComputerUseGate (allowlist and pre-approval resolution)

    func testGateComputerUseCalls_nonEmptyAllowlistDeniesUntargetedActionAndHonorsMatchingSpec() async {
        mockDelegate.computerUsePolicy = ComputerUsePolicy(
            mode: .auto,
            judgeEnabled: false,
            targetAppAllowlist: ["com.example.allowed", "Safari"]
        )
        let task = NTMSTask(id: 9, title: "GUI Task", supervisorTask: "Inspect screen.")
        let deniedCall = StepToolCall(
            name: ToolNames.uiClick,
            argumentsJSON: #"{"x":10,"y":10}"#
        )

        let denied = await service.gateComputerUseCalls(
            resolvedToolCalls: [deniedCall],
            allowedToolNames: [ToolNames.uiClick],
            stepID: "engineer",
            taskID: task.id,
            supervisorMode: .manual,
            task: task,
            client: UnreachableChatClient(),
            config: LLMConfig(),
            networkLogger: nil
        )
        XCTAssertEqual(denied.count, 1)
        XCTAssertEqual(denied[0]?.isError, true)

        let allowedCall = StepToolCall(
            name: ToolNames.uiClick,
            argumentsJSON: #"{"x":10,"y":10,"app":"Safari"}"#
        )
        let allowed = await service.gateComputerUseCalls(
            resolvedToolCalls: [allowedCall],
            allowedToolNames: [ToolNames.uiClick],
            stepID: "engineer",
            taskID: task.id,
            supervisorMode: .manual,
            task: task,
            client: UnreachableChatClient(),
            config: LLMConfig(),
            networkLogger: nil
        )
        XCTAssertTrue(allowed.isEmpty)
    }

    func testGateComputerUseCalls_invalidJSONArguments_returnsNilRefusalWithoutCrashing() async {
        mockDelegate.computerUsePolicy = ComputerUsePolicy(mode: .auto, judgeEnabled: false)
        let task = NTMSTask(id: 10, title: "GUI Task", supervisorTask: "Inspect screen.")
        let malformedCall = StepToolCall(
            name: ToolNames.uiClick,
            argumentsJSON: "{not valid json"
        )

        let refusals = await service.gateComputerUseCalls(
            resolvedToolCalls: [malformedCall],
            allowedToolNames: [ToolNames.uiClick],
            stepID: "engineer",
            taskID: task.id,
            supervisorMode: .manual,
            task: task,
            client: UnreachableChatClient(),
            config: LLMConfig(),
            networkLogger: nil
        )
        XCTAssertTrue(refusals.isEmpty)
    }

    // MARK: - ContextCompaction (detached delegate safety)

    func testContextCompaction_whenDelegateIsDetached_returnsSafeDisabledDefaults() async {
        let detachedService = LLMExecutionService(repository: NTMSRepository())
        let stepID = "engineer"
        let taskID = 42
        detachedService._testRegisterStepTask(stepID: stepID, taskID: taskID)

        let failureOutcome = detachedService.compactionOutcomeForFailure(stepID: stepID, taskID: taskID)
        XCTAssertEqual(failureOutcome, .disabled)

        mockDelegate.autoCompactEnabled = true
        let unregisteredOutcome = service.compactionOutcomeForFailure(stepID: "unregistered", taskID: 999)
        XCTAssertEqual(unregisteredOutcome, .nothingToSeed)

        var step = StepExecution(id: stepID, role: .softwareEngineer, title: "Engineer", status: .running)
        step.contextFill = ContextFill(promptTokens: 9_000, window: 10_000, budget: 8_000, isEstimate: false, compactions: 0)
        detachedService.seedCompactionStateOnEntry(stepID: stepID, taskID: taskID, step: step)

        await detachedService.evaluateCompactionTrigger(
            stepID: stepID,
            taskID: taskID,
            client: UnreachableChatClient(),
            config: LLMConfig(),
            serverPromptTokens: 9_000
        )

        detachedService.noteServerTruncationForCompaction(stepID: stepID, taskID: taskID)

        var messages = [ChatMessage(role: .user, content: "Hello")]
        let compacted = await detachedService.compactAfterServerRefusal(
            stepID: stepID,
            taskID: taskID,
            step: step,
            conversationMessages: &messages
        )
        XCTAssertFalse(compacted)
        XCTAssertFalse(detachedService.isCompacting(stepID: stepID, taskID: taskID))
    }

    // MARK: - ApprovalPresence on Autovisor task with detached delegate

    func testApprovalHumanPresent_forAutovisorTaskWithDetachedDelegate_evaluatesRunningStepSafely() {
        let detachedService = LLMExecutionService(repository: NTMSRepository())
        let pausedStep = StepExecution(
            id: AutovisorConstants.managerRoleSystemID,
            role: .custom(id: AutovisorConstants.managerRoleSystemID),
            title: "Autovisor",
            status: .paused
        )
        var managerTask = NTMSTask(
            id: 50,
            title: "Autovisor",
            supervisorTask: "Watch tasks.",
            runs: [Run(id: 0, steps: [pausedStep])]
        )
        managerTask.adoptGeneratedTeam(TeamTemplateFactory.autovisor())
        let presentWithStep = detachedService.approvalHumanPresent(
            task: managerTask,
            step: pausedStep,
            supervisorMode: .manual
        )
        let presentWithoutStep = detachedService.approvalHumanPresent(
            task: managerTask,
            step: nil,
            supervisorMode: .manual
        )
        XCTAssertEqual(presentWithStep, presentWithoutStep)
    }

    // MARK: - RoleConcurrencyMode

    func testRoleConcurrencyModeIdentifiers() {
        XCTAssertEqual(RoleConcurrencyMode.single.id, "single")
        XCTAssertEqual(RoleConcurrencyMode.providerLimited.id, "providerLimited")
    }

    // MARK: - Domain backwards-compatibility & empty defaults

    func testDomainEdgeDefaults_decodeMinimalContextFillAndEmptyCollections() throws {
        let decodedFill = try JSONDecoder().decode(ContextFill.self, from: Data("{}".utf8))
        XCTAssertEqual(decodedFill.promptTokens, 0)
        XCTAssertFalse(decodedFill.isEstimate)
        XCTAssertEqual(decodedFill.compactions, 0)

        let trustRecord = try JSONDecoder().decode(MCPServerTrustRecord.self, from: Data("{}".utf8))
        XCTAssertTrue(trustRecord.toolPins.isEmpty)
        XCTAssertTrue(trustRecord.rejectedHashes.isEmpty)

        let emptyTask = NTMSTask(id: 100, title: "No Runs", supervisorTask: "Wait.")
        XCTAssertTrue(emptyTask.activeSupervisorQuestionIDs.isEmpty)

        let emptyAnswer = SupervisorInquiryAnswer()
        XCTAssertTrue(emptyAnswer.selection(for: "missing_question").isEmpty)

        let nonObjectCall = MCPWire.callResult(from: .string("unexpected"))
        XCTAssertTrue(nonObjectCall.contentBlocks.isEmpty)
        XCTAssertFalse(nonObjectCall.isError)

        let clip = SkillClip(name: "clip", agentLabel: nil, origin: .project, body: "body")
        XCTAssertTrue(clip.encoded().contains("clip"))

        let benchmarkJSON = #"{"startedAt":"2026-12-01T00:00:00Z","provider":"lmStudio"}"#
        let benchmarkRun = try JSONCoderFactory.makeDateDecoder().decode(
            GenerationBenchmarkRun.self,
            from: Data(benchmarkJSON.utf8)
        )
        XCTAssertEqual(benchmarkRun.provider, .lmStudio)
        XCTAssertEqual(benchmarkRun.baseURLString, "")

        XCTAssertEqual(GeneratedTeamConfig.synthesizedRoleName(fromPrompt: "   "), "Role")
    }
}
