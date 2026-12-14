import XCTest
@testable import NanoTeams

/// User-path tests for `DelegatedSupervisorAnswerService` — the side exchange that
/// routes a delegated child team's `ask_supervisor` calls back to the parent role.
///
/// Covers:
/// - Every question seeds from `parentStep.llmConversation` + the new question turn
/// - A SECOND question in the same delegation re-seeds and sees the first Q&A, because
///   `persistExchange` appended it to the very conversation the seed is built from
/// - Plain-text answer routes through `delegate.answerSupervisorQuestion` (which engages engine resume)
/// - Tool-call escalation when `parentTask.parentTaskID != nil` recurses on the grandparent
/// - Top-of-chain escalation: persists `ancillaryQuestion`, surfaces info banner, returns `false`
@MainActor
final class DelegatedSupervisorAnswerServiceTests: XCTestCase {

    // MARK: - Test Fixtures

    /// Multi-task delegate stub used by these tests. Real `MockLLMExecutionDelegate`
    /// in `LLMExecutionServiceTests.swift` only mirrors one task; delegation flow
    /// requires parent + child + (sometimes) grandparent.
    final class MultiTaskDelegateStub: LLMExecutionDelegate, @unchecked Sendable {
        var tasks: [Int: NTMSTask] = [:]
        var workFolderProjection: WorkFolderProjection?
        // Captures
        var answerSupervisorCalls: [(taskID: Int, stepID: String, answer: String)] = []
        var lastInfoMessages: [String] = []
        var recordedPrefixConfigs: [LLMConfig] = []

        func recordPrefixChainForTasklessCall(
            owner _: LLMCallOwner,
            config: LLMConfig,
            messages _: [ChatMessage]
        ) async {
            recordedPrefixConfigs.append(config)
        }

        // Scripted return values — answerSupervisorQuestion success
        var answerSupervisorReturn: Bool = true

        // MARK: TaskMutationDelegate
        @discardableResult
        func mutateTask(taskID: Int, _ mutate: (inout NTMSTask) -> Void) async -> Bool {
            guard var task = tasks[taskID] else { return false }
            mutate(&task)
            tasks[taskID] = task
            return true
        }

        // MARK: LLMStateDelegate
        var workFolderURL: URL? { nil }
        var globalLLMConfig: LLMConfig {
            LLMConfig(provider: .lmStudio, baseURLString: "http://localhost:1234", modelName: "test")
        }
        var globalLLMContext: String { "" }
        var maxLLMRetries: Int { 0 }
        var visionLLMConfig: LLMConfig? { nil }
        var bashPolicy: BashPolicy { BashPolicy() }
        var seatbeltGuardedLoopbackPorts: [UInt16] { SeatbeltSandbox.effectiveGuardedPorts([]) }
        var mcpTools: MCPToolsSnapshot? { nil }
        func mcpApprovalDidBegin(_ request: MCPApprovalRequest) {}
        func mcpApprovalDidEnd(taskID: Int, stepID: String, callKey: String, createdAt: Date) {}
        func clearAllMCPApprovalRequests() {}
        var computerUsePolicy: ComputerUsePolicy { ComputerUsePolicy() }
        func bashApprovalDidBegin(_ request: BashApprovalRequest) {}
        func bashApprovalDidEnd(taskID: Int, stepID: String, commandKey: String, createdAt: Date) {}
        func clearAllBashApprovalRequests() {}
        func computerUseApprovalDidBegin(_ request: ComputerUseApprovalRequest) {}
        func computerUseApprovalDidEnd(taskID: Int, stepID: String, actionKey: String, createdAt: Date) {}
        func clearAllComputerUseApprovalRequests() {}
        var snapshot: WorkFolderContext? {
            guard let projection = workFolderProjection else { return nil }
            return WorkFolderContext(
                projection: projection,
                tasksIndex: TasksIndex(),
                toolDefinitions: [],
                activeTaskID: nil,
                activeTask: nil,
                loadedTasks: tasks
            )
        }
        var agentInstructions: AgentInstructionsSnapshot? { nil }
        var roleSkills: RoleSkillsSnapshot? { nil }
        var loggingEnabled: Bool { false }
        func loadedTask(_ taskID: Int) -> NTMSTask? { tasks[taskID] }
        func consumeQueuedSupervisorMessage(taskID _: Int, roleID _: String, stepID _: String) async -> String? { nil }

        var exploratorySearchEnabled: Bool { false }
        var searchExploratoryByDefault: Bool { false }
        var readFileMaxLines: Int { 500 }
        var searchMaxResults: Int { 50 }
        var searchContextBefore: Int { 2 }
        var searchContextAfter: Int { 2 }
        var hasRealWorkFolder: Bool { false }
        func awaitSearchIndex() async -> SearchIndex? { nil }
        func expandSearchQuery(query _: String, tokens _: [String]) async -> VocabVectorIndexService.ExpansionResult {
            .expanded(terms: [])
        }
        func setLastInfoMessageForUI(_ message: String) { lastInfoMessages.append(message) }
        var lastErrorMessages: [String] = []
        func setLastErrorMessageForUI(_ message: String) { lastErrorMessages.append(message) }
        func holdDownstreamForRevision(
            taskID _: Int, runningRoleIDs _: [String], requesterRoleID _: String, within _: WorkFolderLifecycle
        ) async {}
        func notifyQueuedMessageBackstop(taskID _: Int) {}

        // Delegation hooks
        func awaitTaskTerminalState(taskID _: Int) async -> TaskCompletionAwaiter.WaitOutcome { .terminal(.failed) }
        func createDelegatedTask(parentTaskID _: Int, parentRoleID _: String, title _: String, supervisorTask _: String, preferredTeamID _: NTMSID?, depth _: Int) async -> Int? { nil }
        func startRunForTask(taskID _: Int) async {}
        func closeTask(taskID _: Int) async -> Bool { true }
        func lastErrorMessageForTask(_ taskID: Int) -> String? { nil }
        func streamLastActivityAt(stepID _: String, taskID _: Int) -> Date? { nil }
        func streamLiveText(stepID _: String, taskID _: Int) -> String? { nil }
        func streamProcessingStatus(stepID _: String, taskID _: Int) -> PromptProcessingStatus? { nil }
        func stopEngineForTask(_ taskID: Int) {}
        func pauseRun(taskID _: Int) async -> Bool { true }
        func resumeRun(taskID _: Int) async {}
        func activeDelegationChildID(taskID _: Int, roleID _: String) -> Int? { nil }

        @discardableResult
        func answerSupervisorQuestion(
            taskID: Int, stepID: String, answer: String, within _: WorkFolderLifecycle
        ) async -> Bool {
            answerSupervisorCalls.append((taskID, stepID, answer))
            return answerSupervisorReturn
        }

        var currentFolderLifecycle: WorkFolderLifecycle { WorkFolderLifecycle(generation: 0) }
        func isCurrentFolderLifecycle(_ lifecycle: WorkFolderLifecycle) -> Bool { lifecycle.generation == 0 }
        func performAutovisorAction(
            _ action: AutovisorAction, within lifecycle: WorkFolderLifecycle
        ) async -> AutovisorActionResult { .success("ok") }
        func persistAutovisorMemory(_ text: String) async -> Bool { true }
        func autovisorLoadTask(_ taskID: Int) async -> NTMSTask? { loadedTask(taskID) }

        // MARK: LLMStreamingDelegate (no-op stubs)
        func beginStreaming(
            stepID _: String, taskID _: Int, messageID _: UUID, role _: Role, isCompacting _: Bool
        ) async {}
        func appendStreamingPreview(stepID _: String, taskID _: Int, messageID _: UUID, role _: Role, content _: String) {}
        func replaceStreamingPreview(stepID _: String, taskID _: Int, messageID _: UUID, role _: Role, content _: String) {}
        func appendStreamingThinking(stepID _: String, taskID _: Int, content _: String) {}
        func commitStreaming(stepID _: String, taskID _: Int, content _: String, thinking _: String?) async {}
        func discardStreaming(stepID _: String, messageID _: UUID, taskID _: Int) async {}
        func noteStreamLoop(taskID _: Int, stepID _: String, signal _: LoopSignal) -> Bool { true }
        func clearStreamingPreview(stepID _: String, taskID _: Int) {}
        func updateStreamingProcessingStatus(stepID _: String, taskID _: Int, status _: PromptProcessingStatus) {}
        func clearStreamingProcessingStatus(stepID _: String, taskID _: Int) {}
        func markStreamActivity(stepID _: String, taskID _: Int) {}
        func markStreamingToolCall(stepID _: String, taskID _: Int) {}
        var compactingStepIDs: Set<String> = []
        var compactionMarks: [(String, Bool)] = []
        func markStreamingCompaction(stepID: String, taskID _: Int, _ isCompacting: Bool) {
            compactionMarks.append((stepID, isCompacting))
            if isCompacting { compactingStepIDs.insert(stepID) }
            else { compactingStepIDs.remove(stepID) }
        }

        // MARK: LLMMeetingDelegate (no-op stubs)
        func setActiveMeetingParticipants(_ participantIDs: Set<String>, for taskID: Int) {}
        func clearActiveMeetingParticipants(for taskID: Int) {}
    }

    /// Scripted LLM client. Captures every streamChat invocation; returns scripted
    /// content + (optional) tool call from the next entry of `script`.
    final class ScriptedLLMClient: LLMClient, @unchecked Sendable {
        struct ScriptedTurn {
            var content: String = ""
            /// Reasoning channel. A reasoning model puts the whole reply here — escalation
            /// envelope included — and leaves `content` empty.
            var reasoning: String = ""
            var toolCalls: [(name: String, argumentsJSON: String)] = []
        }
        var script: [ScriptedTurn] = []
        var captures: [(messages: [ChatMessage], tools: [ToolSchema], roleName: String?)] = []
        /// Thrown instead of streaming. Lets a test distinguish a user Pause from a
        /// transport failure, which the service must NOT conflate.
        var capturedConfigs: [LLMConfig] = []
        var shouldThrow: Error?
        var servedReading: ServedModelReading = .unknown

        func servedModel(config _: LLMConfig) async -> ServedModelReading {
            servedReading
        }

        func streamChat(
            config: LLMConfig,
            messages: [ChatMessage],
            tools: [ToolSchema],
            logger _: NetworkLogger?,
            stepID _: String?,
            roleName: String?
        ) -> AsyncThrowingStream<StreamEvent, Error> {
            captures.append((messages, tools, roleName))
            capturedConfigs.append(config)
            if let shouldThrow {
                return AsyncThrowingStream { $0.finish(throwing: shouldThrow) }
            }
            let turn = script.isEmpty ? ScriptedTurn() : script.removeFirst()
            return AsyncThrowingStream { continuation in
                if !turn.reasoning.isEmpty {
                    continuation.yield(StreamEvent(thinkingDelta: turn.reasoning))
                }
                if !turn.content.isEmpty {
                    continuation.yield(StreamEvent(contentDelta: turn.content))
                }
                for (i, call) in turn.toolCalls.enumerated() {
                    let delta = StreamEvent.ToolCallDelta(
                        index: i,
                        id: "call-\(i)",
                        name: call.name,
                        argumentsDelta: call.argumentsJSON
                    )
                    continuation.yield(StreamEvent(toolCallDeltas: [delta]))
                }
                continuation.finish()
            }
        }

        func fetchModels(config _: LLMConfig, visionOnly _: Bool) async throws -> [LLMModelInfo] { [] }
    }

    // MARK: - Helpers

    private func makeParentTeam() -> Team {
        let supervisor = TeamRoleDefinition(
            id: "sup", name: "Supervisor", prompt: "",
            toolIDs: [], usePlanningPhase: false,
            dependencies: RoleDependencies(),
            isSystemRole: true, systemRoleID: "supervisor"
        )
        let pm = TeamRoleDefinition(
            id: "pm", name: "PM", prompt: "Product Manager",
            toolIDs: [ToolNames.delegateToTeam],
            usePlanningPhase: false,
            dependencies: RoleDependencies()
        )
        var settings = TeamSettings()
        settings.hierarchy.reportsTo = ["pm": "sup"]
        return Team(
            id: "parent-team", name: "Parent Team",
            roles: [supervisor, pm],
            artifacts: [], settings: settings, graphLayout: TeamGraphLayout()
        )
    }

    private func makeProjection(teams: [Team] = []) -> WorkFolderProjection {
        WorkFolderProjection(
            state: WorkFolderState(name: "WF", activeTeamID: teams.first?.id),
            settings: ProjectSettings(),
            teams: teams
        )
    }

    /// Parent task with PM step containing seed conversation.
    private func makeParentTask(
        id: Int = 1,
        seedConversation: [LLMMessage] = [],
        parentTaskID: Int? = nil,
        parentRoleID: String? = nil
    ) -> NTMSTask {
        var step = StepExecution(id: "pm", role: .productManager, title: "PM Step")
        step.status = .running
        step.llmConversation = seedConversation
        var run = Run(id: 0, steps: [step])
        run.roleStatuses = ["pm": .working]
        let task = NTMSTask(
            id: id, title: "Parent Task", supervisorTask: "Build a calculator",
            runs: [run],
            preferredTeamID: "parent-team",
            parentTaskID: parentTaskID,
            parentRoleID: parentRoleID,
            delegationDepth: parentTaskID == nil ? 0 : 1
        )
        return task
    }

    /// Child task with a step in `.needsSupervisorInput` carrying a question.
    private func makeChildTask(question: String, askingStepID: String = "engineer", parentTaskID: Int = 1, parentRoleID: String = "pm") -> NTMSTask {
        var step = StepExecution(id: askingStepID, role: .softwareEngineer, title: "Engineer Step")
        step.status = .needsSupervisorInput
        step.needsSupervisorInput = true
        step.supervisorQuestion = question
        var run = Run(id: 0, steps: [step])
        run.roleStatuses = [askingStepID: .working]
        return NTMSTask(
            id: 2, title: "Child Task", supervisorTask: "Implement feature",
            runs: [run],
            parentTaskID: parentTaskID,
            parentRoleID: parentRoleID,
            delegationDepth: 1
        )
    }

    // MARK: - The answering role's name on the wire log

    /// The answer is logged under the parent role's TEAM name; a step whose role the team no
    /// longer defines (renamed, removed after the run began) falls back to the step role's
    /// display name rather than to no name — `--from-logs` lists a call only by its name.
    func testAnswer_isLoggedUnderTheTeamRoleName_orTheStepRoleWhenTheTeamLacksIt() async {
        for teamHasRole in [true, false] {
            let delegate = MultiTaskDelegateStub()
            var parentTeam = makeParentTeam()
            if !teamHasRole { parentTeam.roles.removeAll { $0.id == "pm" } }
            delegate.workFolderProjection = makeProjection(teams: [parentTeam])
            delegate.tasks[1] = makeParentTask(seedConversation: [LLMMessage(role: .system, content: "You are PM.")])
            delegate.tasks[2] = makeChildTask(question: "Which colour?")
            let client = ScriptedLLMClient()
            client.script = [.init(content: "Blue.", toolCalls: [])]

            let success = await DelegatedSupervisorAnswerService.handleChildQuestion(
                childTID: 2, parentTaskID: 1, parentRoleID: "pm", parentTeam: parentTeam,
                targetTeamName: "Engineering", client: client,
                globalConfig: delegate.globalLLMConfig, delegate: delegate)

            XCTAssertTrue(success, "teamHasRole=\(teamHasRole)")
            XCTAssertEqual(client.captures.count, 1, "teamHasRole=\(teamHasRole)")
            XCTAssertEqual(client.captures.first?.roleName,
                           teamHasRole ? "PM" : Role.productManager.displayName,
                           "teamHasRole=\(teamHasRole)")
        }
    }

    /// A child parked on a QUESTIONNAIRE hands the parent the rendered form, not the headline.
    ///
    /// The parent answers in prose and `answerSupervisorQuestion` reads that prose back against
    /// the child's questionnaire — so if only the headline travels, the parent answers a
    /// one-line summary, every choice defaults to its recommendation, and the child is told the
    /// Supervisor had no opinion while the parent believes it answered.
    ///
    /// RED: route `askingStep.supervisorQuestion` alone (drop the `.map(questionnaire(for:))`)
    /// → the prompt carries no options and the second assertion fails.
    func testChildParkedOnAForm_showsTheParentTheQuestionnaire() async {
        let delegate = MultiTaskDelegateStub()
        let parentTeam = makeParentTeam()
        delegate.workFolderProjection = makeProjection(teams: [parentTeam])
        delegate.tasks[1] = makeParentTask(seedConversation: [
            LLMMessage(role: .system, content: "You are PM."),
        ])
        var child = makeChildTask(question: "Build settings")
        child.runs[0].steps[0].supervisorInquiry = SupervisorInquiry(
            headline: "Build settings",
            questions: [SupervisorInquiryQuestion(
                id: "scheme", prompt: "Which scheme?", kind: .singleChoice,
                options: [SupervisorInquiryOption(id: "debug", label: "Debug"),
                          SupervisorInquiryOption(id: "release", label: "Release")])])
        delegate.tasks[2] = child

        let client = ScriptedLLMClient()
        client.script = [.init(content: "Q1: 1", toolCalls: [])]

        _ = await DelegatedSupervisorAnswerService.handleChildQuestion(
            childTID: 2, parentTaskID: 1, parentRoleID: "pm", parentTeam: parentTeam,
            targetTeamName: "Engineering", client: client,
            globalConfig: delegate.globalLLMConfig, delegate: delegate)

        let prompt = client.captures.first?.messages.last?.content ?? ""
        XCTAssertTrue(prompt.contains("Build settings"), prompt)
        XCTAssertTrue(prompt.contains("Release"),
                      "the options are the whole reason the parent can answer at all: \(prompt)")
    }

    // MARK: - First Question: Seeded Chain

    func testFirstQuestion_seedsChainWithFullParentConversation() async {
        let delegate = MultiTaskDelegateStub()
        let parentTeam = makeParentTeam()
        delegate.workFolderProjection = makeProjection(teams: [parentTeam])
        let seed: [LLMMessage] = [
            LLMMessage(role: .system, content: "You are PM."),
            LLMMessage(role: .user, content: "Build a calculator"),
            LLMMessage(role: .assistant, content: "Plan: ..."),
        ]
        delegate.tasks[1] = makeParentTask(seedConversation: seed)
        delegate.tasks[2] = makeChildTask(question: "Should the calculator support negative numbers?")

        let client = ScriptedLLMClient()
        client.script = [
            .init(content: "Yes, negative numbers are required.", toolCalls: []),
        ]

        let success = await DelegatedSupervisorAnswerService.handleChildQuestion(
            childTID: 2,
            parentTaskID: 1,
            parentRoleID: "pm",
            parentTeam: parentTeam,
            targetTeamName: "Engineering",
            client: client,
            globalConfig: delegate.globalLLMConfig,
            delegate: delegate
        )

        XCTAssertTrue(success, "Plain-text answer path should succeed")
        XCTAssertEqual(client.captures.count, 1, "One streamChat call expected for first question")
        let capture = client.captures[0]
        // Seed = system + user + assistant + new user(question prefix). 4 messages total.
        XCTAssertEqual(capture.messages.count, seed.count + 1)
        XCTAssertEqual(capture.messages.first?.role, .system)
        XCTAssertTrue(capture.messages.last?.content?.contains("Should the calculator support negative numbers?") ?? false,
                      "Last message must contain the child's question")

        let parentTaskAfter = delegate.tasks[1]!
        let parentStep = parentTaskAfter.runs[0].steps[0]

        // Q&A persisted to parent step's conversation
        XCTAssertEqual(parentStep.llmConversation.count, seed.count + 2)
        XCTAssertEqual(parentStep.llmConversation[seed.count].sourceContext, .delegatedQuestion)
        XCTAssertEqual(parentStep.llmConversation[seed.count].role, .user)
        XCTAssertEqual(parentStep.llmConversation[seed.count + 1].role, .assistant)

        // Child step received the answer via answerSupervisorQuestion (which resumes engine)
        XCTAssertEqual(delegate.answerSupervisorCalls.count, 1)
        XCTAssertEqual(delegate.answerSupervisorCalls[0].taskID, 2)
        XCTAssertEqual(delegate.answerSupervisorCalls[0].stepID, "engineer")
        XCTAssertEqual(delegate.answerSupervisorCalls[0].answer, "Yes, negative numbers are required.")
    }

    // MARK: - Subsequent Question: Re-seeds And Carries The Prior Q&A

    /// The second question in a delegation must SEE the first one. There is no
    /// server-side chain any more, so the guarantee comes from `persistExchange`
    /// appending each (question, answer) pair to the very `llmConversation` the
    /// seed is rebuilt from.
    // MARK: - The reasoning channel

    /// RED: drop the `ModelReplyChannels` promotion after the stream loop → the child is
    /// answered with the literal string "(no answer provided)".
    ///
    /// This is the worst blast radius in the one-shot cluster: the value is delivered to a
    /// whole CHILD TEAM as the Supervisor's decision, and its blocked role acts on it. The
    /// parent's model had answered — in the channel nobody read.
    func testReasoningOnlyAnswer_reachesTheChild() async {
        let delegate = MultiTaskDelegateStub()
        let parentTeam = makeParentTeam()
        delegate.workFolderProjection = makeProjection(teams: [parentTeam])
        delegate.tasks[1] = makeParentTask(seedConversation: [
            LLMMessage(role: .system, content: "You are PM."),
        ])
        delegate.tasks[2] = makeChildTask(question: "Negative numbers?")

        let client = ScriptedLLMClient()
        client.script = [.init(content: "", reasoning: "Yes, negative numbers are required.")]

        let success = await DelegatedSupervisorAnswerService.handleChildQuestion(
            childTID: 2, parentTaskID: 1, parentRoleID: "pm", parentTeam: parentTeam,
            targetTeamName: "Engineering", client: client,
            globalConfig: delegate.globalLLMConfig, delegate: delegate)

        XCTAssertTrue(success)
        XCTAssertEqual(delegate.answerSupervisorCalls.count, 1)
        XCTAssertEqual(
            delegate.answerSupervisorCalls.first?.answer, "Yes, negative numbers are required.")
    }

    /// RED: same mutation → the Harmony salvage's `content.contains("<|")` gate never fires,
    /// so the escalation is invisible and the raw envelope is delivered to the child as the
    /// Supervisor's answer.
    ///
    /// The salvage exists precisely because gpt-oss-class local models emit tool calls as
    /// text envelopes — and those are exactly the models that put the text on the reasoning
    /// channel, so the fallback was blind in the case it was written for.
    func testEscalationEnvelopeInTheReasoningChannel_isSalvaged() async {
        let delegate = MultiTaskDelegateStub()
        let parentTeam = makeParentTeam()
        delegate.workFolderProjection = makeProjection(teams: [parentTeam])
        delegate.tasks[1] = makeParentTask(seedConversation: [
            LLMMessage(role: .system, content: "PM"),
        ])
        delegate.tasks[2] = makeChildTask(question: "Cannot answer this from PM context")

        let client = ScriptedLLMClient()
        client.script = [
            .init(
                content: "",
                reasoning: "<|channel|>commentary to=functions.ask_supervisor<|message|>"
                    + "{\"question\": \"Need exec input\"}<|call|>")
        ]

        let success = await DelegatedSupervisorAnswerService.handleChildQuestion(
            childTID: 2, parentTaskID: 1, parentRoleID: "pm", parentTeam: parentTeam,
            targetTeamName: "Engineering", client: client,
            globalConfig: delegate.globalLLMConfig, delegate: delegate)

        XCTAssertFalse(success, "an escalation aborts the delegation, it is not an answer")
        XCTAssertEqual(
            delegate.answerSupervisorCalls.count, 0,
            "the raw envelope must never reach the child as the Supervisor's answer")
        XCTAssertEqual(
            delegate.tasks[1]?.runs[0].steps[0].ancillaryQuestion, "Need exec input")
    }

    /// Content still wins when both channels speak.
    func testContentWins_whenBothChannelsSpeak() async {
        let delegate = MultiTaskDelegateStub()
        let parentTeam = makeParentTeam()
        delegate.workFolderProjection = makeProjection(teams: [parentTeam])
        delegate.tasks[1] = makeParentTask(seedConversation: [
            LLMMessage(role: .system, content: "You are PM."),
        ])
        delegate.tasks[2] = makeChildTask(question: "Negative numbers?")

        let client = ScriptedLLMClient()
        client.script = [.init(content: "Yes.", reasoning: "hmm, maybe no")]

        _ = await DelegatedSupervisorAnswerService.handleChildQuestion(
            childTID: 2, parentTaskID: 1, parentRoleID: "pm", parentTeam: parentTeam,
            targetTeamName: "Engineering", client: client,
            globalConfig: delegate.globalLLMConfig, delegate: delegate)

        XCTAssertEqual(delegate.answerSupervisorCalls.first?.answer, "Yes.")
    }

    // MARK: - Cancellation is not an answering failure

    /// RED: drop the `CancellationClassifier` arm from the catch → a red banner blaming the
    /// role appears on a user-initiated Pause.
    ///
    /// `handleDelegateToTeam` reads a `false` return as an internal failure and tears the
    /// child team down, so classifying the user's own Pause as one destroys the delegation
    /// they paused to inspect. The parent step is being cancelled anyway; the child must
    /// survive for the resume.
    func testCancellation_raisesNoBannerBlamingTheRole() async {
        let delegate = MultiTaskDelegateStub()
        let parentTeam = makeParentTeam()
        delegate.tasks[1] = makeParentTask(seedConversation: [
            LLMMessage(role: .system, content: "You are the PM."),
        ])
        delegate.tasks[2] = makeChildTask(question: "Negative numbers?")

        let client = ScriptedLLMClient()
        client.shouldThrow = CancellationError()

        let success = await DelegatedSupervisorAnswerService.handleChildQuestion(
            childTID: 2, parentTaskID: 1, parentRoleID: "pm", parentTeam: parentTeam,
            targetTeamName: "Engineering", client: client,
            globalConfig: delegate.globalLLMConfig, delegate: delegate)

        XCTAssertFalse(success, "a cancelled exchange still produced no answer")
        XCTAssertTrue(
            delegate.lastErrorMessages.isEmpty,
            "a Pause must not post an error banner; got \(delegate.lastErrorMessages)")
    }

    /// The other half, so the fix cannot become "never report anything": a genuine
    /// transport failure still names the role and the reason.
    func testTransportFailure_stillReportsTheReason() async {
        let delegate = MultiTaskDelegateStub()
        let parentTeam = makeParentTeam()
        delegate.tasks[1] = makeParentTask(seedConversation: [
            LLMMessage(role: .system, content: "You are the PM."),
        ])
        delegate.tasks[2] = makeChildTask(question: "Negative numbers?")

        let client = ScriptedLLMClient()
        client.shouldThrow = NSError(
            domain: NSURLErrorDomain, code: NSURLErrorCannotConnectToHost,
            userInfo: [NSLocalizedDescriptionKey: "could not connect"])

        let success = await DelegatedSupervisorAnswerService.handleChildQuestion(
            childTID: 2, parentTaskID: 1, parentRoleID: "pm", parentTeam: parentTeam,
            targetTeamName: "Engineering", client: client,
            globalConfig: delegate.globalLLMConfig, delegate: delegate)

        XCTAssertFalse(success)
        XCTAssertTrue(
            delegate.lastErrorMessages.contains { $0.contains("pm") },
            "a real failure must still surface; got \(delegate.lastErrorMessages)")
    }

    func testSubsequentQuestion_reSeeds_andCarriesThePriorExchange() async {
        let delegate = MultiTaskDelegateStub()
        let parentTeam = makeParentTeam()
        delegate.workFolderProjection = makeProjection(teams: [parentTeam])
        var parentTask = makeParentTask(seedConversation: [LLMMessage(role: .system, content: "PM")])
        // A prior question in the same delegation, already recorded by persistExchange.
        parentTask.runs[0].steps[0].llmConversation.append(
            LLMMessage(role: .user, content: "Earlier question",
                       sourceRole: nil, sourceContext: .delegatedQuestion))
        parentTask.runs[0].steps[0].llmConversation.append(
            LLMMessage(role: .assistant, content: "Earlier answer"))
        delegate.tasks[1] = parentTask
        delegate.tasks[2] = makeChildTask(question: "What about division by zero?")

        let client = ScriptedLLMClient()
        client.script = [
            .init(content: "Throw a DivisionByZeroError.", toolCalls: []),
        ]

        _ = await DelegatedSupervisorAnswerService.handleChildQuestion(
            childTID: 2,
            parentTaskID: 1,
            parentRoleID: "pm",
            parentTeam: parentTeam,
            targetTeamName: "Engineering",
            client: client,
            globalConfig: delegate.globalLLMConfig,
            delegate: delegate
        )

        XCTAssertEqual(client.captures.count, 1)
        let capture = client.captures[0]
        // system + earlier Q + earlier A + the new question turn
        XCTAssertEqual(capture.messages.count, 4,
                       "The seed is rebuilt from the parent's conversation every time")
        let wire = capture.messages.compactMap(\.content).joined(separator: "\n")
        XCTAssertTrue(wire.contains("Earlier question"),
                      "The prior exchange must ride the seed — nothing holds it server-side")
        XCTAssertTrue(wire.contains("Earlier answer"))
        XCTAssertTrue(capture.messages.last?.content?.contains("What about division by zero?") ?? false)
    }

    // MARK: - Mid-chain Escalation: Recursion to Grandparent

    func testEscalation_midChain_recursesOnGrandparent() async {
        let delegate = MultiTaskDelegateStub()
        let parentTeam = makeParentTeam()
        delegate.workFolderProjection = makeProjection(teams: [parentTeam])
        // Three-level chain: grandparent task 0, parent task 1 (child of 0), child task 2 (child of 1).
        delegate.tasks[0] = makeParentTask(
            id: 0,
            seedConversation: [LLMMessage(role: .system, content: "Top PM")]
        )
        delegate.tasks[1] = makeParentTask(id: 1, parentTaskID: 0, parentRoleID: "pm")
        delegate.tasks[2] = makeChildTask(question: "Need clarification", parentTaskID: 1, parentRoleID: "pm")

        let client = ScriptedLLMClient()
        client.script = [
            // Parent escalates via ask_supervisor tool call
            .init(
                content: "",
                toolCalls: [(name: ToolNames.askSupervisor, argumentsJSON: "{\"question\": \"Need clarification (escalated)\"}")]
            ),
            // Grandparent answers in plain text
            .init(content: "Use the standard approach.", toolCalls: []),
        ]

        let success = await DelegatedSupervisorAnswerService.handleChildQuestion(
            childTID: 2,
            parentTaskID: 1,
            parentRoleID: "pm",
            parentTeam: parentTeam,
            targetTeamName: "Engineering",
            client: client,
            globalConfig: delegate.globalLLMConfig,
            delegate: delegate
        )

        XCTAssertTrue(success, "Recursion should bubble to grandparent and resolve there")
        XCTAssertEqual(client.captures.count, 2, "Two streamChat calls: parent escalation + grandparent answer")

        // Final answer routes to child via answerSupervisorQuestion
        XCTAssertEqual(delegate.answerSupervisorCalls.count, 1)
        XCTAssertEqual(delegate.answerSupervisorCalls[0].taskID, 2)
        XCTAssertEqual(delegate.answerSupervisorCalls[0].answer, "Use the standard approach.")

        // Parent step: question tagged `.delegationEscalation` because parent's response
        // was an ask_supervisor tool call (escalating up).
        let parentConv = delegate.tasks[1]!.runs[0].steps[0].llmConversation
        XCTAssertTrue(parentConv.contains { $0.sourceContext == .delegationEscalation },
                      "Parent step should record the question as an escalation since the parent escalated.")

        // Grandparent step: question tagged `.delegatedQuestion` because grandparent's
        // response was plain text (the chain bottoms here).
        let gpConv = delegate.tasks[0]!.runs[0].steps[0].llmConversation
        XCTAssertTrue(gpConv.contains { $0.sourceContext == .delegatedQuestion },
                      "Grandparent step should record the question as a delegated question since GP answered plainly.")

    }

    // MARK: - Top-of-chain Escalation: Aborts with Banner

    func testEscalation_topOfChain_abortsWithInfoBanner() async {
        let delegate = MultiTaskDelegateStub()
        let parentTeam = makeParentTeam()
        delegate.workFolderProjection = makeProjection(teams: [parentTeam])
        // Top-level parent task — parentTaskID == nil
        delegate.tasks[1] = makeParentTask(seedConversation: [LLMMessage(role: .system, content: "PM")])
        delegate.tasks[2] = makeChildTask(question: "Cannot answer this from PM context")

        let client = ScriptedLLMClient()
        client.script = [
            .init(
                content: "",
                toolCalls: [(name: ToolNames.askSupervisor, argumentsJSON: "{\"question\": \"Need exec input\"}")]
            ),
        ]

        let success = await DelegatedSupervisorAnswerService.handleChildQuestion(
            childTID: 2,
            parentTaskID: 1,
            parentRoleID: "pm",
            parentTeam: parentTeam,
            targetTeamName: "Engineering",
            client: client,
            globalConfig: delegate.globalLLMConfig,
            delegate: delegate
        )

        XCTAssertFalse(success, "Top-of-chain escalation aborts the delegation in V1")
        XCTAssertEqual(delegate.answerSupervisorCalls.count, 0, "No answer routed to child")
        XCTAssertFalse(delegate.lastInfoMessages.isEmpty, "User should see a banner explaining the abort")

        // Ancillary question persisted on parent step for diagnostics
        let parentStep = delegate.tasks[1]!.runs[0].steps[0]
        XCTAssertNotNil(parentStep.ancillaryQuestion)
        XCTAssertEqual(parentStep.ancillaryQuestion, "Need exec input")
    }

    // MARK: - Defensive Edge Cases

    func testNoChildQuestion_returnsFalse() async {
        let delegate = MultiTaskDelegateStub()
        let parentTeam = makeParentTeam()
        delegate.workFolderProjection = makeProjection(teams: [parentTeam])
        delegate.tasks[1] = makeParentTask()
        // Child without a pending supervisor question — defensive guard
        var child = makeChildTask(question: "")
        child.runs[0].steps[0].needsSupervisorInput = false
        child.runs[0].steps[0].supervisorQuestion = nil
        delegate.tasks[2] = child

        let client = ScriptedLLMClient()
        let success = await DelegatedSupervisorAnswerService.handleChildQuestion(
            childTID: 2,
            parentTaskID: 1,
            parentRoleID: "pm",
            parentTeam: parentTeam,
            targetTeamName: "Engineering",
            client: client,
            globalConfig: delegate.globalLLMConfig,
            delegate: delegate
        )
        XCTAssertFalse(success)
        XCTAssertEqual(client.captures.count, 0, "No streamChat invocation when child has no pending question")
    }

    func testParentNotFound_returnsFalse() async {
        let delegate = MultiTaskDelegateStub()
        let parentTeam = makeParentTeam()
        delegate.workFolderProjection = makeProjection(teams: [parentTeam])
        // Only child registered — parent is missing (e.g., race after parent removal)
        delegate.tasks[2] = makeChildTask(question: "Q?")

        let client = ScriptedLLMClient()
        let success = await DelegatedSupervisorAnswerService.handleChildQuestion(
            childTID: 2,
            parentTaskID: 1,
            parentRoleID: "pm",
            parentTeam: parentTeam,
            targetTeamName: "Engineering",
            client: client,
            globalConfig: delegate.globalLLMConfig,
            delegate: delegate
        )
        XCTAssertFalse(success)
        XCTAssertEqual(client.captures.count, 0)
    }

    // MARK: - Prompt contract: escalation is a tool call, not prose

    /// The wire `tools` array offers ONLY `ask_supervisor`; escalation is detected
    /// exclusively via that tool call. The question turn must therefore instruct
    /// escalation AS a tool call — the prior wording "If outside your scope, say so
    /// and the system will escalate" made a compliant model refuse in prose, which
    /// was then delivered to the child as the Supervisor's final answer.
    /// RED: restore "Only the ask_supervisor tool is available in this exchange." → the
    /// second assertion fails, because the wire offers the pair and the sentence says it does
    /// not. That sentence stood from the exchange's first day and went false on 1.9.20, when
    /// the advisory step ending began naming `ask_supervisor_form` beside the plain ask.
    func testQuestionTurn_namesTheParkingPairAsOneEscalationChannel() async {
        let delegate = MultiTaskDelegateStub()
        let parentTeam = makeParentTeam()
        delegate.workFolderProjection = makeProjection(teams: [parentTeam])
        delegate.tasks[1] = makeParentTask(seedConversation: [LLMMessage(role: .system, content: "PM")])
        delegate.tasks[2] = makeChildTask(question: "Q?")

        let client = ScriptedLLMClient()
        client.script = [.init(content: "A.", toolCalls: [])]

        _ = await DelegatedSupervisorAnswerService.handleChildQuestion(
            childTID: 2, parentTaskID: 1, parentRoleID: "pm",
            parentTeam: parentTeam, targetTeamName: "Engineering",
            client: client, globalConfig: delegate.globalLLMConfig, delegate: delegate
        )

        let turn = client.captures[0].messages.last?.content ?? ""
        XCTAssertTrue(turn.contains("ask_supervisor"),
                      "escalation must be instructed as an ask_supervisor tool call — got:\n\(turn)")
        XCTAssertFalse(turn.contains("say so"),
                       "prose escalation instruction contradicts the tool-call-only detection")
        XCTAssertTrue(turn.contains(ToolNames.askSupervisorForm),
                      "the wire carries the PAIR, so the turn must name the pair — a turn that "
                          + "claims one tool while two are offered is false on its face:\n\(turn)")
        XCTAssertFalse(turn.localizedCaseInsensitiveContains("only the ask_supervisor"),
                       "the retired single-tool claim:\n\(turn)")
        XCTAssertFalse(turn.contains("«"), "guillemets are a one-off delimiter — use plain quotes")
    }

    // MARK: - Harmony-envelope escalation fallback

    /// gpt-oss-class local models emit tool calls as Harmony text envelopes
    /// (`<|channel|>commentary to=functions.X<|message|>{…}<|call|>`) instead of
    /// OpenAI deltas. Without the parser fallback the escalation was invisible AND
    /// the raw envelope leaked to the child as the Supervisor's answer.
    func testEscalation_viaHarmonyEnvelope_isDetected_notLeakedAsAnswer() async {
        let delegate = MultiTaskDelegateStub()
        let parentTeam = makeParentTeam()
        delegate.workFolderProjection = makeProjection(teams: [parentTeam])
        delegate.tasks[1] = makeParentTask(seedConversation: [LLMMessage(role: .system, content: "PM")])
        delegate.tasks[2] = makeChildTask(question: "Cannot answer from PM context")

        let client = ScriptedLLMClient()
        client.script = [
            .init(
                content: "<|channel|>commentary to=functions.ask_supervisor<|message|>"
                    + "{\"question\": \"Need exec input\"}<|call|>",
                toolCalls: []
            ),
        ]

        let success = await DelegatedSupervisorAnswerService.handleChildQuestion(
            childTID: 2, parentTaskID: 1, parentRoleID: "pm",
            parentTeam: parentTeam, targetTeamName: "Engineering",
            client: client, globalConfig: delegate.globalLLMConfig, delegate: delegate
        )

        XCTAssertFalse(success, "Harmony-envelope escalation at top of chain must abort, not answer")
        XCTAssertEqual(delegate.answerSupervisorCalls.count, 0,
                       "raw Harmony envelope must never be delivered to the child as an answer")
        XCTAssertEqual(delegate.tasks[1]!.runs[0].steps[0].ancillaryQuestion, "Need exec input")
    }

    /// Stray `<|…|>` model tokens in a plain-text answer (no tool call anywhere)
    /// are stripped before delivery to the child.
    func testPlainAnswer_withStrayModelTokens_isCleaned() async {
        let delegate = MultiTaskDelegateStub()
        let parentTeam = makeParentTeam()
        delegate.workFolderProjection = makeProjection(teams: [parentTeam])
        delegate.tasks[1] = makeParentTask(seedConversation: [LLMMessage(role: .system, content: "PM")])
        delegate.tasks[2] = makeChildTask(question: "Q?")

        let client = ScriptedLLMClient()
        client.script = [
            .init(content: "<|channel|>final<|message|>Use approach B.", toolCalls: []),
        ]

        _ = await DelegatedSupervisorAnswerService.handleChildQuestion(
            childTID: 2, parentTaskID: 1, parentRoleID: "pm",
            parentTeam: parentTeam, targetTeamName: "Engineering",
            client: client, globalConfig: delegate.globalLLMConfig, delegate: delegate
        )

        XCTAssertEqual(delegate.answerSupervisorCalls.count, 1)
        XCTAssertEqual(delegate.answerSupervisorCalls[0].answer, "Use approach B.",
                       "model tokens must be stripped from the delivered answer")
    }


    // MARK: - Grandparent team unresolvable (resolveTeam's non-.resolved arms)

    /// A grandparent whose run is PINNED to a team that no longer exists must
    /// abort the escalation LOUDLY. `TeamResolution` refuses to swap rosters
    /// mid-run, and `resolveTeam` puts that reason on the error banner rather
    /// than letting the chain answer the child from some other team's context.
    ///
    /// RED: delete `delegate.setLastErrorMessageForUI(reason)` from the
    /// `.failed` arm of `DelegatedSupervisorAnswerService.resolveTeam` →
    /// `XCTAssertTrue(delegate.lastErrorMessages.contains { $0.contains("deleted-team") })`
    /// fails (the delegation still aborts, but silently — the user is left
    /// with an abort and no diagnostic).
    func testEscalation_grandparentTeamDeletedMidRun_abortsLoudly() async {
        let delegate = MultiTaskDelegateStub()
        let parentTeam = makeParentTeam()
        delegate.workFolderProjection = makeProjection(teams: [parentTeam])

        // Grandparent's run is pinned to a team absent from the work folder —
        // the deleted-mid-run shape TeamResolution reports as `.failed`.
        var grandparent = makeParentTask(
            id: 0,
            seedConversation: [LLMMessage(role: .system, content: "Top PM")]
        )
        grandparent.runs[0].teamID = "deleted-team"
        delegate.tasks[0] = grandparent
        delegate.tasks[1] = makeParentTask(id: 1, parentTaskID: 0, parentRoleID: "pm")
        delegate.tasks[2] = makeChildTask(question: "Need clarification", parentTaskID: 1, parentRoleID: "pm")

        let client = ScriptedLLMClient()
        client.script = [
            .init(
                content: "",
                toolCalls: [(name: ToolNames.askSupervisor,
                             argumentsJSON: "{\"question\": \"Escalate me\"}")]
            ),
        ]

        let success = await DelegatedSupervisorAnswerService.handleChildQuestion(
            childTID: 2, parentTaskID: 1, parentRoleID: "pm",
            parentTeam: parentTeam, targetTeamName: "Engineering",
            client: client, globalConfig: delegate.globalLLMConfig, delegate: delegate
        )

        XCTAssertFalse(success, "an unresolvable grandparent must abort the delegation")
        XCTAssertEqual(client.captures.count, 1,
                       "recursion must NOT proceed — exactly one streamChat (the parent's escalation)")
        XCTAssertTrue(delegate.answerSupervisorCalls.isEmpty,
                      "the child must never receive an answer produced from another team's roster")
        XCTAssertTrue(
            delegate.lastErrorMessages.contains { $0.contains("deleted-team") },
            "the pinned-team-deleted reason must reach the error banner — got \(delegate.lastErrorMessages)"
        )
        // Falls through to the same top-of-chain abort as a missing grandparent.
        XCTAssertEqual(delegate.tasks[1]?.runs[0].steps[0].ancillaryQuestion, "Escalate me")
        XCTAssertFalse(delegate.lastInfoMessages.isEmpty)
    }

    /// A grandparent that resolves to NO team (the work folder has none) aborts
    /// the escalation SILENTLY: `.noTeam` means "nothing selected yet", not a
    /// failure, so it must not write the error banner. It must still refuse to
    /// recurse — answering from the delegating role's own team would seat that
    /// role as its own Supervisor.
    ///
    /// RED: change the call site in `askSupervisorRole` from
    /// `let grandparentTeamRef = resolveTeam(task: grandparentTask, delegate: delegate)`
    /// to `... = resolveTeam(task: grandparentTask, delegate: delegate) ?? roleTeam`
    /// → `XCTAssertEqual(client.captures.count, 1)` and `XCTAssertFalse(success)`
    /// both fail: the recursion proceeds on a borrowed roster and the child is
    /// handed an answer.
    func testEscalation_grandparentHasNoTeam_abortsSilently() async {
        let delegate = MultiTaskDelegateStub()
        let parentTeam = makeParentTeam()
        // No teams at all ⇒ preferredTeamID does not resolve and activeTeam is nil.
        delegate.workFolderProjection = makeProjection(teams: [])

        delegate.tasks[0] = makeParentTask(
            id: 0,
            seedConversation: [LLMMessage(role: .system, content: "Top PM")]
        )
        delegate.tasks[1] = makeParentTask(id: 1, parentTaskID: 0, parentRoleID: "pm")
        delegate.tasks[2] = makeChildTask(question: "Need clarification", parentTaskID: 1, parentRoleID: "pm")

        let client = ScriptedLLMClient()
        client.script = [
            .init(
                content: "",
                toolCalls: [(name: ToolNames.askSupervisor,
                             argumentsJSON: "{\"question\": \"Escalate me\"}")]
            ),
        ]

        let success = await DelegatedSupervisorAnswerService.handleChildQuestion(
            childTID: 2, parentTaskID: 1, parentRoleID: "pm",
            parentTeam: parentTeam, targetTeamName: "Engineering",
            client: client, globalConfig: delegate.globalLLMConfig, delegate: delegate
        )

        XCTAssertFalse(success, "no resolvable grandparent ⇒ abort, never a borrowed roster")
        XCTAssertEqual(client.captures.count, 1,
                       "recursion must NOT proceed on a team the grandparent does not own")
        XCTAssertTrue(delegate.answerSupervisorCalls.isEmpty)
        XCTAssertTrue(delegate.lastErrorMessages.isEmpty,
                      "'no team selected' is not an error — it must not clobber the error banner")
        XCTAssertEqual(delegate.tasks[1]?.runs[0].steps[0].ancillaryQuestion, "Escalate me")
        XCTAssertFalse(delegate.lastInfoMessages.isEmpty,
                       "the user still gets the informational abort banner")
    }
}

// MARK: - The parking PAIR is what the exchange offers (DEBTS D-B14)

/// The delegated exchange hands the parent role a toolset and reads one turn back. Until
/// 2026-09-13 that toolset was the literal `[AskSupervisorTool.schema]` and the escalation
/// branch matched `== ToolNames.askSupervisor`, while the parent's own step prompt has named
/// `ask_supervisor_form` beside it since 1.9.20. A form call therefore matched no branch, fell
/// through to the answer branch with empty content, and the child team received the literal
/// `"(no answer provided)"` as the Supervisor's decision — silently, with no handler in the
/// exchange to raise `tool_not_authorized` or `QUESTIONNAIRE_REQUIRED`.
extension DelegatedSupervisorAnswerServiceTests {

    /// A two-question form, as a model writes it under the tool's own worked example.
    fileprivate static let formArgumentsJSON = """
    {"headline": "Deployment target", "form": {"questions": [\
    {"prompt": "Which minimum target?", "kind": "single_choice", "options": \
    [{"label": "iOS 17"}, {"label": "iOS 18"}]}, \
    {"prompt": "Anything else I should know?", "kind": "free_text"}]}}
    """

    /// RED: put `tools: [AskSupervisorTool.schema]` back at `DelegatedSupervisorAnswerService`
    /// line 177 → (a) fails. Put `first(where: { $0.name == ToolNames.askSupervisor })` back at
    /// line 242 → (d) fails on the literal `"(no answer provided)"`, the string a whole child
    /// team then acts on as the Supervisor's decision. Route the headline instead of the
    /// questionnaire → (c) fails. Drop the `isSupervisorAsk` swap at line 300 → (e) fails.
    func testParentCallingTheForm_escalatesWithTheWholeQuestionnaire() async {
        let delegate = MultiTaskDelegateStub()
        let parentTeam = makeParentTeam()
        delegate.workFolderProjection = makeProjection(teams: [parentTeam])
        delegate.tasks[0] = makeParentTask(
            id: 0, seedConversation: [LLMMessage(role: .system, content: "Top PM")])
        delegate.tasks[1] = makeParentTask(id: 1, parentTaskID: 0, parentRoleID: "pm")
        delegate.tasks[2] = makeChildTask(
            question: "Need clarification", parentTaskID: 1, parentRoleID: "pm")

        let client = ScriptedLLMClient()
        client.script = [
            .init(content: "", toolCalls: [(
                name: ToolNames.askSupervisorForm,
                argumentsJSON: Self.formArgumentsJSON)]),
            .init(content: "Target iOS 18.", toolCalls: []),
        ]

        let success = await DelegatedSupervisorAnswerService.handleChildQuestion(
            childTID: 2, parentTaskID: 1, parentRoleID: "pm", parentTeam: parentTeam,
            targetTeamName: "Engineering", client: client,
            globalConfig: delegate.globalLLMConfig, delegate: delegate)

        // (a) Compared against the SET, never against two literals: a third parking tool then
        // reaches this seam by construction rather than by somebody remembering.
        XCTAssertEqual(
            Set(client.captures.first?.tools.map(\.name) ?? []),
            ToolNames.supervisorAskTools,
            "the exchange must offer the parking PAIR — the role's own prompt names both")

        // (b) The recursion happened at all.
        XCTAssertTrue(success)
        XCTAssertEqual(client.captures.count, 2,
                       "parent escalates with the form, grandparent answers")

        // (c) The grandparent is shown the whole questionnaire, not the headline: the option
        // labels are the entire reason it can decide.
        let escalated = client.captures.last?.messages.last?.content ?? ""
        XCTAssertTrue(escalated.contains("Which minimum target?"), escalated)
        XCTAssertTrue(escalated.contains("iOS 18"), escalated)

        // (d) The defect, named out loud.
        XCTAssertEqual(delegate.answerSupervisorCalls.count, 1)
        let answer = delegate.answerSupervisorCalls.first?.answer ?? ""
        XCTAssertEqual(answer, "Target iOS 18.")
        XCTAssertNotEqual(
            answer, "(no answer provided)",
            "a form call read as an empty ANSWER delivers this string to the child team as the "
                + "Supervisor's decision")

        // (e) The parent's step records it as an escalation, like any other parking call.
        let parentConv = delegate.tasks[1]!.runs[0].steps[0].llmConversation
        XCTAssertTrue(parentConv.contains { $0.sourceContext == .delegationEscalation })
    }

    /// RED: restore `extractQuestion`, which reads only `question` → it returns nil for a form,
    /// `?? question` records the CHILD's words on the PARENT's step, and the last assertion
    /// fails on a diagnostics record that misattributes who asked what.
    func testParentCallingTheForm_atTopOfChain_recordsTheQuestionnaireAsTheAncillaryQuestion() async {
        let delegate = MultiTaskDelegateStub()
        let parentTeam = makeParentTeam()
        delegate.workFolderProjection = makeProjection(teams: [parentTeam])
        delegate.tasks[1] = makeParentTask(
            seedConversation: [LLMMessage(role: .system, content: "PM")])
        delegate.tasks[2] = makeChildTask(question: "Cannot answer this from PM context")

        let client = ScriptedLLMClient()
        client.script = [.init(content: "", toolCalls: [(
            name: ToolNames.askSupervisorForm, argumentsJSON: Self.formArgumentsJSON)])]

        let success = await DelegatedSupervisorAnswerService.handleChildQuestion(
            childTID: 2, parentTaskID: 1, parentRoleID: "pm", parentTeam: parentTeam,
            targetTeamName: "Engineering", client: client,
            globalConfig: delegate.globalLLMConfig, delegate: delegate)

        XCTAssertFalse(success)
        XCTAssertTrue(delegate.answerSupervisorCalls.isEmpty)
        XCTAssertFalse(delegate.lastInfoMessages.isEmpty)
        let recorded = delegate.tasks[1]?.runs[0].steps[0].ancillaryQuestion ?? ""
        XCTAssertTrue(recorded.contains("iOS 18"),
                      "the parent's own question is the questionnaire it wrote: \(recorded)")
        XCTAssertFalse(recorded.contains("Cannot answer this from PM context"),
                       "the CHILD's question is not what the parent asked: \(recorded)")
    }

    /// RED: drop the ladder and read `headline` with a plain `JSONSerialization` → the `«»`
    /// spelling the tool seam READS is refused here, the escalated turn carries no question
    /// text, and the assertion fails — the two seams disagree about what the model asked.
    func testAFormTheToolSeamWouldRepair_isReadHereToo() async {
        let delegate = MultiTaskDelegateStub()
        let parentTeam = makeParentTeam()
        delegate.workFolderProjection = makeProjection(teams: [parentTeam])
        delegate.tasks[0] = makeParentTask(
            id: 0, seedConversation: [LLMMessage(role: .system, content: "Top PM")])
        delegate.tasks[1] = makeParentTask(id: 1, parentTaskID: 0, parentRoleID: "pm")
        delegate.tasks[2] = makeChildTask(
            question: "Need clarification", parentTaskID: 1, parentRoleID: "pm")

        // `form` as a STRING, with the model's own « » around two values and the document's
        // final brace missing — rungs 2 and 4 of the tool seam's ladder.
        let repairable = """
        {"headline": "Deployment target", "form": "{\\"questions\\": \
        [{\\"prompt\\": «Which minimum target?», \\"kind\\": \\"single_choice\\", \
        \\"options\\": [{\\"label\\": «iOS 17»}, {\\"label\\": \\"iOS 18\\"}]}]"}
        """
        let client = ScriptedLLMClient()
        client.script = [
            .init(content: "", toolCalls: [(
                name: ToolNames.askSupervisorForm, argumentsJSON: repairable)]),
            .init(content: "Target iOS 18.", toolCalls: []),
        ]

        _ = await DelegatedSupervisorAnswerService.handleChildQuestion(
            childTID: 2, parentTaskID: 1, parentRoleID: "pm", parentTeam: parentTeam,
            targetTeamName: "Engineering", client: client,
            globalConfig: delegate.globalLLMConfig, delegate: delegate)

        let escalated = client.captures.last?.messages.last?.content ?? ""
        XCTAssertTrue(escalated.contains("Which minimum target?"), escalated)
    }

    /// RED: fall back to the raw `argumentsJSON` when the ladder fails → the grandparent is
    /// shown a tool-call blob instead of a question.
    func testAFormNothingCouldRead_fallsBackWithoutLeakingTheBlob() async {
        let delegate = MultiTaskDelegateStub()
        let parentTeam = makeParentTeam()
        delegate.workFolderProjection = makeProjection(teams: [parentTeam])
        delegate.tasks[1] = makeParentTask(
            seedConversation: [LLMMessage(role: .system, content: "PM")])
        delegate.tasks[2] = makeChildTask(question: "Cannot answer this from PM context")

        // Not JSON at any rung, and no headline to fall back to either.
        let unreadable = "{\"form\": \"not a questionnaire at all ((( \"}"
        let client = ScriptedLLMClient()
        client.script = [.init(content: "", toolCalls: [(
            name: ToolNames.askSupervisorForm, argumentsJSON: unreadable)])]

        _ = await DelegatedSupervisorAnswerService.handleChildQuestion(
            childTID: 2, parentTaskID: 1, parentRoleID: "pm", parentTeam: parentTeam,
            targetTeamName: "Engineering", client: client,
            globalConfig: delegate.globalLLMConfig, delegate: delegate)

        let recorded = delegate.tasks[1]?.runs[0].steps[0].ancillaryQuestion ?? ""
        XCTAssertFalse(recorded.contains("not a questionnaire"),
                       "the arguments blob is not a question: \(recorded)")
        XCTAssertEqual(recorded, "Cannot answer this from PM context",
                       "rung 3 keeps whatever the caller was already asking")
    }

    /// RED: take the LAST parking call instead of the first → the two seams disagree about
    /// which call parked, and `AskCallIndex.parkedPositions` reads ascending position.
    func testFormAndPlainAskInOneBatch_escalatesOnceOnTheFirst() async {
        let delegate = MultiTaskDelegateStub()
        let parentTeam = makeParentTeam()
        delegate.workFolderProjection = makeProjection(teams: [parentTeam])
        delegate.tasks[0] = makeParentTask(
            id: 0, seedConversation: [LLMMessage(role: .system, content: "Top PM")])
        delegate.tasks[1] = makeParentTask(id: 1, parentTaskID: 0, parentRoleID: "pm")
        delegate.tasks[2] = makeChildTask(
            question: "Need clarification", parentTaskID: 1, parentRoleID: "pm")

        let client = ScriptedLLMClient()
        client.script = [
            .init(content: "", toolCalls: [
                (name: ToolNames.askSupervisorForm, argumentsJSON: Self.formArgumentsJSON),
                (name: ToolNames.askSupervisor,
                 argumentsJSON: "{\"question\": \"and also, which CI lane?\"}"),
            ]),
            .init(content: "Target iOS 18.", toolCalls: []),
        ]

        _ = await DelegatedSupervisorAnswerService.handleChildQuestion(
            childTID: 2, parentTaskID: 1, parentRoleID: "pm", parentTeam: parentTeam,
            targetTeamName: "Engineering", client: client,
            globalConfig: delegate.globalLLMConfig, delegate: delegate)

        XCTAssertEqual(client.captures.count, 2, "exactly one escalation, not two")
        let escalated = client.captures.last?.messages.last?.content ?? ""
        XCTAssertTrue(escalated.contains("Which minimum target?"),
                      "the FIRST parking call in emission order is the ask: \(escalated)")
    }


    // MARK: - The exchange runs under the parent step's PINNED mode

    /// The seed is the parent's own system prompt, whose `{toolCalling}` chip was rendered
    /// for the mode pinned on the step; the request must run under that pin, not under the
    /// delegate's memo of the moment (the stub's default answers `.promptTaught`) — both
    /// builders skip the auto-append when the chip is present, so a mismatch would leave the
    /// answering role with no ask tools at all.
    func testExchange_runsUnderTheParentStepsPinnedMode_notTheMemo() async {
        let delegate = MultiTaskDelegateStub()
        let parentTeam = makeParentTeam()
        delegate.workFolderProjection = makeProjection(teams: [parentTeam])
        var parent = makeParentTask(seedConversation: [LLMMessage(role: .system, content: "You are PM.")])
        parent.runs[0].steps[0].toolCallingMode = .native
        delegate.tasks[1] = parent
        delegate.tasks[2] = makeChildTask(question: "Which one?")
        let client = ScriptedLLMClient()
        client.script = [.init(content: "The first.", toolCalls: [])]

        _ = await DelegatedSupervisorAnswerService.handleChildQuestion(
            childTID: 2, parentTaskID: 1, parentRoleID: "pm", parentTeam: parentTeam,
            targetTeamName: "Engineering", client: client,
            globalConfig: delegate.globalLLMConfig, delegate: delegate)

        XCTAssertEqual(client.capturedConfigs.map(\.toolCallingMode), [.native])
    }

    /// A parent persisted before the pin existed carries a transcript and no mode: the rule
    /// is `replayToolCallingMode`'s — prompt-taught, since that transcript is a Harmony one.
    func testExchange_withoutAPin_isPromptTaught() async {
        let delegate = MultiTaskDelegateStub()
        let parentTeam = makeParentTeam()
        delegate.workFolderProjection = makeProjection(teams: [parentTeam])
        delegate.tasks[1] = makeParentTask(seedConversation: [LLMMessage(role: .system, content: "You are PM.")])
        delegate.tasks[2] = makeChildTask(question: "Which one?")
        let client = ScriptedLLMClient()
        client.script = [.init(content: "The first.", toolCalls: [])]

        _ = await DelegatedSupervisorAnswerService.handleChildQuestion(
            childTID: 2, parentTaskID: 1, parentRoleID: "pm", parentTeam: parentTeam,
            targetTeamName: "Engineering", client: client,
            globalConfig: delegate.globalLLMConfig, delegate: delegate)

        XCTAssertEqual(client.capturedConfigs.map(\.toolCallingMode), [.promptTaught])
    }

    func testExchange_onSplash_recordsPrefixChainWithResolvedModel_andSkipsOnForeignServer() async throws {
        let delegate = MultiTaskDelegateStub()
        let parentTeam = makeParentTeam()
        delegate.workFolderProjection = makeProjection(teams: [parentTeam])
        delegate.tasks[1] = makeParentTask(seedConversation: [LLMMessage(role: .system, content: "You are PM.")])
        delegate.tasks[2] = makeChildTask(question: "Which one?")
        let splashStale = LLMConfig(provider: .splash, baseURLString: "http://127.0.0.1:8000", modelName: "org/old:Q4")

        let client = ScriptedLLMClient()
        client.servedReading = .served(try XCTUnwrap(ServedModel(names: ["org/new:Q4"], contextLength: nil)))
        client.script = [.init(content: "The first.", toolCalls: [])]

        _ = await DelegatedSupervisorAnswerService.handleChildQuestion(
            childTID: 2, parentTaskID: 1, parentRoleID: "pm", parentTeam: parentTeam,
            targetTeamName: "Engineering", client: client,
            globalConfig: splashStale, delegate: delegate)

        XCTAssertEqual(client.capturedConfigs.map(\.modelName), ["org/new:Q4"])
        XCTAssertEqual(delegate.recordedPrefixConfigs.map(\.modelName), ["org/new:Q4"])

        // Foreign server rejects before recording into the prefix ledger or streaming.
        delegate.recordedPrefixConfigs.removeAll()
        client.capturedConfigs.removeAll()
        client.servedReading = .foreignServer
        delegate.tasks[2] = makeChildTask(question: "Second?")

        _ = await DelegatedSupervisorAnswerService.handleChildQuestion(
            childTID: 2, parentTaskID: 1, parentRoleID: "pm", parentTeam: parentTeam,
            targetTeamName: "Engineering", client: client,
            globalConfig: splashStale, delegate: delegate)

        XCTAssertTrue(client.capturedConfigs.isEmpty)
        XCTAssertTrue(delegate.recordedPrefixConfigs.isEmpty)
    }

    // MARK: - P1.3: Wire seed, Q2+ prefix stability, FinishedReplyToolCallResolver

    func testBareJSONEscalation_isSalvagedViaFinishedReplyResolver() async {
        let delegate = MultiTaskDelegateStub()
        let parentTeam = makeParentTeam()
        delegate.workFolderProjection = makeProjection(teams: [parentTeam])
        delegate.tasks[1] = makeParentTask(seedConversation: [LLMMessage(role: .system, content: "PM")])
        delegate.tasks[2] = makeChildTask(question: "Cannot answer from PM context")

        let client = ScriptedLLMClient()
        client.script = [
            .init(
                content: #"{"name":"ask_supervisor","arguments":{"question":"Need exec approval"}}"#,
                toolCalls: []
            ),
        ]

        let success = await DelegatedSupervisorAnswerService.handleChildQuestion(
            childTID: 2, parentTaskID: 1, parentRoleID: "pm",
            parentTeam: parentTeam, targetTeamName: "Engineering",
            client: client, globalConfig: delegate.globalLLMConfig, delegate: delegate
        )

        XCTAssertFalse(success, "bare JSON escalation at top of chain must abort, not leak as answer")
        XCTAssertTrue(delegate.answerSupervisorCalls.isEmpty)
        XCTAssertEqual(delegate.tasks[1]?.runs[0].steps[0].ancillaryQuestion, "Need exec approval")
    }

    func testSecondQuestion_isByteExactSupersetOfFirstQuestion_onWireTranscriptSeed() async {
        let delegate = MultiTaskDelegateStub()
        let parentTeam = makeParentTeam()
        delegate.workFolderProjection = makeProjection(teams: [parentTeam])
        let wireTranscript: [ChatMessage] = [
            ChatMessage(role: .system, content: "You are PM."),
            ChatMessage(role: .user, content: "Build a calculator."),
            ChatMessage(
                role: .assistant,
                content: "Delegating to Engineering.",
                toolCalls: [ChatToolCall(id: "call_del_1", name: ToolNames.delegateToTeam, argumentsJSON: #"{"team":"Engineering"}"#)]
            ),
        ]
        var parentTask = makeParentTask(seedConversation: [LLMMessage(role: .system, content: "You are PM.")])
        parentTask.runs[0].steps[0].wireTranscript = wireTranscript
        delegate.tasks[1] = parentTask

        let client = ScriptedLLMClient()
        client.script = [
            .init(content: "Support negative numbers.", toolCalls: []),
            .init(content: "Throw DivisionByZeroError.", toolCalls: []),
        ]

        delegate.tasks[2] = makeChildTask(question: "Support negative numbers?")
        let firstOK = await DelegatedSupervisorAnswerService.handleChildQuestion(
            childTID: 2, parentTaskID: 1, parentRoleID: "pm",
            parentTeam: parentTeam, targetTeamName: "Engineering",
            client: client, globalConfig: delegate.globalLLMConfig, delegate: delegate
        )
        XCTAssertTrue(firstOK)

        delegate.tasks[2] = makeChildTask(question: "What about division by zero?")
        let secondOK = await DelegatedSupervisorAnswerService.handleChildQuestion(
            childTID: 2, parentTaskID: 1, parentRoleID: "pm",
            parentTeam: parentTeam, targetTeamName: "Engineering",
            client: client, globalConfig: delegate.globalLLMConfig, delegate: delegate
        )
        XCTAssertTrue(secondOK)

        XCTAssertEqual(client.captures.count, 2)
        let q1Messages = client.captures[0].messages
        let q2Messages = client.captures[1].messages
        // Q1: wireTranscript (3) + synthetic tool (1) + Q1 turn (1) = 5
        XCTAssertEqual(q1Messages.count, 5)
        XCTAssertEqual(q1Messages[3].role, .tool)
        XCTAssertEqual(q1Messages[3].toolCallID, "call_del_1")
        XCTAssertEqual(q1Messages[3].content, #"{"status":"delegation_in_progress"}"#)

        // Q2 must be a byte-exact superset of Q1: prefix == Q1, followed by A1 and Q2.
        XCTAssertEqual(q2Messages.count, 7)
        XCTAssertEqual(Array(q2Messages.prefix(q1Messages.count)), q1Messages,
                       "Q2 must preserve Q1's exact message prefix for cache reuse")
        XCTAssertEqual(q2Messages[5], ChatMessage(role: .assistant, content: "Support negative numbers."))
        XCTAssertEqual(
            q2Messages[6].content,
            DelegatedSupervisorAnswerService.questionTurn(
                targetTeamName: "Engineering", question: "What about division by zero?"))
        // Parent step's wireTranscript itself stays unpolluted by the side exchange.
        XCTAssertEqual(delegate.tasks[1]?.runs[0].steps[0].wireTranscript, wireTranscript)
    }

    func testBuildSeed_wireTranscriptWithPartiallyAnsweredBatch_pairsOnlyUnansweredCalls() {
        var step = StepExecution(id: "pm", role: .productManager, title: "PM")
        step.wireTranscript = [
            ChatMessage(role: .system, content: "PM"),
            ChatMessage(
                role: .assistant,
                content: nil,
                toolCalls: [
                    ChatToolCall(id: "c_read", name: ToolNames.readFile, argumentsJSON: #"{"path":"a"}"#),
                    ChatToolCall(id: "c_del", name: ToolNames.delegateToTeam, argumentsJSON: "{}"),
                ]
            ),
            ChatMessage(role: .tool, content: #"{"ok":true}"#, toolCallID: "c_read"),
        ]
        let q = ChatMessage(role: .user, content: "Q?")
        let seed = DelegatedSupervisorAnswerService.buildSeed(step: step, questionTurn: q)

        XCTAssertEqual(seed.count, 5)
        XCTAssertEqual(seed[3].role, .tool)
        XCTAssertEqual(seed[3].toolCallID, "c_del")
        XCTAssertEqual(seed[3].content, #"{"status":"delegation_in_progress"}"#)
        XCTAssertEqual(seed[4], q)
    }

    func testBuildSeed_wireTranscriptWithAllCallsAnswered_addsNoSyntheticTool() {
        var step = StepExecution(id: "pm", role: .productManager, title: "PM")
        step.wireTranscript = [
            ChatMessage(role: .system, content: "PM"),
            ChatMessage(
                role: .assistant,
                content: nil,
                toolCalls: [ChatToolCall(id: "c1", name: ToolNames.readFile, argumentsJSON: "{}")]
            ),
            ChatMessage(role: .tool, content: #"{"ok":true}"#, toolCallID: "c1"),
        ]
        let q = ChatMessage(role: .user, content: "Q?")
        let seed = DelegatedSupervisorAnswerService.buildSeed(step: step, questionTurn: q)

        XCTAssertEqual(seed.count, 4)
        XCTAssertEqual(seed[3], q)
    }

    func testBuildSeed_wireTranscriptEndingWithoutToolCalls_addsNoSyntheticTool() {
        var step = StepExecution(id: "pm", role: .productManager, title: "PM")
        step.wireTranscript = [
            ChatMessage(role: .system, content: "PM"),
            ChatMessage(role: .assistant, content: "Checking status."),
        ]
        let q = ChatMessage(role: .user, content: "Q?")
        let seed = DelegatedSupervisorAnswerService.buildSeed(step: step, questionTurn: q)

        XCTAssertEqual(seed.count, 3)
        XCTAssertEqual(seed[2], q)
    }

    func testBuildSeed_wireTranscriptPairsPositionalNilToolCallID_andReplaysEscalationHistory() {
        var step = StepExecution(id: "pm", role: .productManager, title: "PM")
        step.wireTranscript = [
            ChatMessage(role: .system, content: "PM"),
            ChatMessage(
                role: .assistant,
                content: nil,
                toolCalls: [
                    ChatToolCall(id: "c1", name: ToolNames.readFile, argumentsJSON: #"{"path":"a"}"#),
                    ChatToolCall(id: "c2", name: ToolNames.readFile, argumentsJSON: #"{"path":"b"}"#),
                    ChatToolCall(id: "c3", name: ToolNames.delegateToTeam, argumentsJSON: "{}"),
                ]
            ),
            // First tool matches c1 by ID; second carries nil toolCallID (legacy positional reply)
            // and must advance past index 0 to pair with c2, leaving only c3 unanswered.
            ChatMessage(role: .tool, content: #"{"ok":true,"a":1}"#, toolCallID: "c1"),
            ChatMessage(role: .tool, content: #"{"ok":true,"b":2}"#, toolCallID: nil),
        ]
        step.llmConversation = [
            LLMMessage(
                role: .user,
                content: "Prior escalated question",
                sourceRole: nil,
                sourceContext: .delegationEscalation
            ),
            LLMMessage(
                role: .assistant,
                content: "(escalated to supervisor)",
                sourceRole: nil,
                sourceContext: nil
            ),
        ]
        let q = ChatMessage(role: .user, content: "Next question?")
        let seed = DelegatedSupervisorAnswerService.buildSeed(step: step, questionTurn: q)

        // 4 wire messages + 1 synthetic tool for c3 + 2 replayed escalation turns + 1 new question = 8
        XCTAssertEqual(seed.count, 8)
        XCTAssertEqual(seed[4].role, .tool)
        XCTAssertEqual(seed[4].toolCallID, "c3")
        XCTAssertEqual(seed[4].content, #"{"status":"delegation_in_progress"}"#)
        XCTAssertEqual(seed[5], ChatMessage(role: .user, content: "Prior escalated question"))
        XCTAssertEqual(seed[6], ChatMessage(role: .assistant, content: "(escalated to supervisor)"))
        XCTAssertEqual(seed[7], q)
    }
}
