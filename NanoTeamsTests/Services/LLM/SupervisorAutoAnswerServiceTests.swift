import XCTest

@testable import NanoTeams

final class SupervisorAutoAnswerServiceTests: XCTestCase {

    // MARK: - Fallback Answer Tests

    /// D2 (2026-11-30): the fallback reaches the role under the Supervisor's name when nobody
    /// decided anything. In pt4 the old text — "Proceed with the most reasonable assumption and
    /// document the decision." — was read as an order ("The Supervisor wants me to … document the
    /// decision"), and the role wrote `task_completion.md`. It now says nothing was decided and
    /// what the role does, in the words of the questionnaire's own direction for an unanswered
    /// question.
    ///
    /// What the verb scan below can and cannot say (review R7): it reads the verbs the field runs
    /// measured (`addedWorkActions`), and the fallback's own imperative, "record each such
    /// decision as an assumption in what you produce", is not among them — a scan cannot tell
    /// whether "record" reads like "document" did. That is MEASURED instead, by the continuation
    /// trainer's `chat_fallback_after_report` (the Personal Assistant, brief done, report sent,
    /// this text as the ask's result; Splash, N=3 per arm): prompt-taught, the old text made the
    /// role write a decision log in 2 of 3 runs and this one in 0 of 3; native 0 of 3 on both.
    ///
    /// RED on the old text: "document" is in it, "nothing in it was decided" is not.
    func testFallbackAnswer_saysNothingWasDecided_andOrdersNoNewDeliverable() {
        let fallback = SupervisorAutoAnswerService.fallbackAnswer

        XCTAssertTrue(fallback.hasPrefix("No Supervisor answer is available for this message"), fallback)
        XCTAssertTrue(fallback.contains("nothing in it was decided"), fallback)
        XCTAssertTrue(fallback.contains("Decide anything it leaves open yourself"), fallback)
        XCTAssertFalse(fallback.lowercased().contains("document"), fallback)
        XCTAssertEqual(
            OneShotPromptVerdicts.directedActions(in: fallback, actions: OneShotPromptFixtures.addedWorkActions), [],
            "the fallback directs none of the verbs the field runs measured")
        // One meaning with the questionnaire's direction: decide it yourself, and record the
        // decision as an assumption in what you produce.
        let shared = "as an assumption in what you produce."
        XCTAssertTrue(fallback.hasSuffix(shared), fallback)
        XCTAssertTrue(SupervisorInquiryRenderer.unansweredDirection.hasSuffix(shared))
    }

    // MARK: - Invalid Index Tests

    func testGenerateAnswer_returnsDefaultForInvalidRunIndex() async {
        let task = makeTask(withSteps: [makeStep()])
        let client = NativeLMStudioClient()
        let config = LLMConfig()

        let answer = try? await SupervisorAutoAnswerService.generateAnswer(
            question: "What should I do?",
            task: task,
            runIndex: 999, // Invalid
            stepIndex: 0,
            client: client,
            config: config,
            artifactReader: { _ in nil }
        )

        XCTAssertEqual(answer, .unavailable)
    }

    func testGenerateAnswer_returnsDefaultForInvalidStepIndex() async {
        let task = makeTask(withSteps: [makeStep()])
        let client = NativeLMStudioClient()
        let config = LLMConfig()

        let answer = try? await SupervisorAutoAnswerService.generateAnswer(
            question: "What should I do?",
            task: task,
            runIndex: 0,
            stepIndex: 999, // Invalid
            client: client,
            config: config,
            artifactReader: { _ in nil }
        )

        XCTAssertEqual(answer, .unavailable)
    }

    func testGenerateAnswer_returnsDefaultForNegativeIndices() async {
        let task = makeTask(withSteps: [makeStep()])
        let client = NativeLMStudioClient()
        let config = LLMConfig()

        // Negative runIndex - will fail bounds check
        let answer = try? await SupervisorAutoAnswerService.generateAnswer(
            question: "What should I do?",
            task: task,
            runIndex: -1, // Negative
            stepIndex: 0,
            client: client,
            config: config,
            artifactReader: { _ in nil }
        )

        XCTAssertEqual(answer, .unavailable)
    }

    func testGenerateAnswer_returnsDefaultForEmptyRuns() async {
        let task = NTMSTask(id: 0, title: "Empty", supervisorTask: "Goal", runs: [])
        let client = NativeLMStudioClient()
        let config = LLMConfig()

        let answer = try? await SupervisorAutoAnswerService.generateAnswer(
            question: "What should I do?",
            task: task,
            runIndex: 0,
            stepIndex: 0,
            client: client,
            config: config,
            artifactReader: { _ in nil }
        )

        XCTAssertEqual(answer, .unavailable)
    }

    func testGenerateAnswer_returnsDefaultForEmptySteps() async {
        let run = Run(id: 0, steps: [])
        let task = NTMSTask(id: 0, title: "Test", supervisorTask: "Goal", runs: [run])
        let client = NativeLMStudioClient()
        let config = LLMConfig()

        let answer = try? await SupervisorAutoAnswerService.generateAnswer(
            question: "What should I do?",
            task: task,
            runIndex: 0,
            stepIndex: 0,
            client: client,
            config: config,
            artifactReader: { _ in nil }
        )

        XCTAssertEqual(answer, .unavailable)
    }

    // MARK: - Context Building Tests (via PromptBuilder)

    func testPipelineContextBuilding_emptyForFirstStep() {
        let step = makeStep()
        let run = Run(id: 0, steps: [step])

        let context = PromptBuilder.buildPipelineContext(
            run: run,
            upToStepIndex: 0,
            artifactReader: { _ in nil }
        )

        XCTAssertTrue(context.isEmpty, "First step should have no prior context")
    }

    func testPipelineContextBuilding_includesPreviousSteps() {
        var step1 = makeStep(role: .productManager, status: .done)
        step1.scratchpad = "Important note from PO"
        let step2 = makeStep(role: .tpm, status: .running)
        let run = Run(id: 0, steps: [step1, step2])

        let context = PromptBuilder.buildPipelineContext(
            run: run,
            upToStepIndex: 1,
            artifactReader: { _ in nil }
        )

        XCTAssertTrue(context.contains("Product Manager"))
        XCTAssertTrue(context.contains("Step 1"))
        // scratchpad stays private to the authoring role — not injected downstream.
        XCTAssertFalse(context.contains("Important note from PO"))
    }

    func testPipelineContextBuilding_includesSupervisorQA() {
        var step1 = makeStep(role: .productManager, status: .done)
        step1.supervisorQuestion = "What is the priority?"
        step1.supervisorAnswer = "Focus on performance"
        let step2 = makeStep(role: .tpm, status: .running)
        let run = Run(id: 0, steps: [step1, step2])

        let context = PromptBuilder.buildPipelineContext(
            run: run,
            upToStepIndex: 1,
            artifactReader: { _ in nil }
        )

        XCTAssertTrue(context.contains("Supervisor Q: What is the priority?"))
        XCTAssertTrue(context.contains("Supervisor A: Focus on performance"))
    }

    func testPipelineContextBuilding_readsArtifacts() {
        var step1 = makeStep(role: .supervisor, status: .done)
        let artifact = Artifact(name: "Product Requirements", relativePath: "test.md")
        step1.artifacts = [artifact]
        let step2 = makeStep(role: .tpm, status: .running)
        let run = Run(id: 0, steps: [step1, step2])

        let context = PromptBuilder.buildPipelineContext(
            run: run,
            upToStepIndex: 1,
            artifactReader: { art in
                if art.name == "Product Requirements" {
                    return "# Requirements\n\nBuild a login feature"
                }
                return nil
            }
        )

        XCTAssertTrue(context.contains("Build a login feature"))
    }

    // MARK: - Helper Methods

    private func makeTask(withSteps steps: [StepExecution]) -> NTMSTask {
        let run = Run(id: 0, steps: steps)
        return NTMSTask(id: 0, title: "Test Task", supervisorTask: "Build something great", runs: [run])
    }

    private func makeStep(
        role: Role = .productManager,
        status: StepStatus = .running
    ) -> StepExecution {
        StepExecution(
            id: role.baseID,
            role: role,
            title: "\(role.displayName) Step",
            status: status
        )
    }
}

// MARK: - Integration Tests (require running LLM server)

extension SupervisorAutoAnswerServiceTests {

    /// This test documents the expected behavior but requires an LLM server.
    /// It is skipped by default to avoid test failures in CI.
    func testGenerateAnswer_integration_MANUAL() async throws {
        // Skip this test in automated runs
        try XCTSkipIf(true, "Integration test requires running LLM server")

        let step = makeStep(role: .productManager, status: .running)
        let task = makeTask(withSteps: [step])

        let client = NativeLMStudioClient()
        let config = LLMConfig(
            baseURLString: "http://localhost:1234",
            modelName: "test-model"
        )

        let answer = try? await SupervisorAutoAnswerService.generateAnswer(
            question: "Should we prioritize performance or features?",
            task: task,
            runIndex: 0,
            stepIndex: 0,
            client: client,
            config: config,
            artifactReader: { _ in nil }
        )

        // The answer should either be from LLM or fallback — never nil, which now means
        // "cancelled" and must not be produced by a plain connection failure.
        XCTAssertNotNil(answer)
    }
}
