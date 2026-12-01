import XCTest

@testable import NanoTeams

/// Drives the REAL `startStepExecution` retry loop
/// (`LLMExecutionService+StepLifecycle`) with a stub `LLMClient` scripted to throw
/// HTTP errors, and pins the retry-classification wiring end-to-end:
///
/// 1. A permanent error (HTTP 404 `model_not_found`) fails the step after exactly
///    ONE attempt — no infinite retry, no "LLM server error (attempt N)" spam —
///    and the failure reason is recorded so the activity feed can surface it.
/// 2. A transient error (HTTP 503) still takes the retry path (the "attempt N"
///    note is appended and the step does NOT fail) — proving the guard
///    discriminates rather than failing everything.
@MainActor
final class LLMServerErrorRetryClassificationTests: XCTestCase {

    var service: LLMExecutionService!
    var mockDelegate: MockLLMExecutionDelegate!
    var stubClient: ScriptedThrowingStubLLMClient!
    var tempDir: URL!

    override func setUp() async throws {
        try await super.setUp()
        MonotonicClock.shared.reset()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .standardizedFileURL
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        tempDir = nil
        stubClient = nil
        mockDelegate = nil
        service = nil
        try await super.tearDown()
    }

    private func makeService(script: [Error?]) {
        let stub = ScriptedThrowingStubLLMClient(script: script)
        stubClient = stub
        service = LLMExecutionService(
            repository: NTMSRepository(),
            clientFactory: { stub }
        )
        // Keep retry-loop tests fast and decoupled from the 10s product backoff.
        service.retryDelaySeconds = 1
        mockDelegate = MockLLMExecutionDelegate()
        mockDelegate.workFolderURL = tempDir
        // Faithfully reproduce production: beginStreaming plants an empty .assistant
        // placeholder before each attempt. Without this the retry-collapse test gives
        // a false pass (the real placeholder defeats the prefix match).
        mockDelegate.plantsEmptyAssistantMessage = true
        service.attach(delegate: mockDelegate)
    }

    private func makeRunningTask(taskID: Int, stepID: String) -> NTMSTask {
        let step = StepExecution(
            id: stepID,
            role: .softwareEngineer,
            title: "SWE Step",
            status: .running,
            llmConversation: [
                LLMMessage(role: .system, content: "System prompt"),
            ]
        )
        let run = Run(id: 0, steps: [step])
        return NTMSTask(id: taskID, title: "Test", supervisorTask: "Goal", runs: [run])
    }

    /// Scoped by `taskID` on purpose: the mock holds a single task, so an
    /// unscoped lookup would happily return a step from a DIFFERENT task and
    /// let an assertion pass against the wrong subject.
    private func step(in taskID: Int, stepID: String) -> StepExecution? {
        guard let task = mockDelegate.taskToMutate, task.id == taskID else { return nil }
        return task.runs.last?.steps.first(where: { $0.id == stepID })
    }

    // MARK: - Permanent error → fail fast, no retry

    func testHTTP404_failsStepAfterOneAttempt_noRetryNote() async throws {
        makeService(script: [LLMClientError.badHTTPStatus(
            404, "{\"error\":{\"code\":\"model_not_found\"}}")])
        let stepID = "swe_404"
        let task = makeRunningTask(taskID: 1, stepID: stepID)
        mockDelegate.taskToMutate = task

        service.startStepExecution(
            stepID: stepID, taskID: 1, task: task, runIndex: 0, stepIndex: 0)

        try await waitUntil { self.step(in: 1, stepID: stepID)?.status == .failed }

        XCTAssertEqual(stubClient.callCount, 1,
                       "A 404 must NOT be retried — exactly one streamChat call")

        let failed = step(in: 1, stepID: stepID)
        // Failure reason recorded (this is what the activity-feed bubble surfaces).
        let errorNote = failed?.messages.last(where: {
            $0.content.hasPrefix("\(StepExecution.llmErrorNotePrefix): ")
        })
        XCTAssertNotNil(errorNote, "The failure reason must be recorded for the error bubble")
        XCTAssertTrue(errorNote?.content.contains("404") ?? false,
                      "Recorded reason must carry the HTTP 404 detail")

        // No "attempt N" retry spam in the conversation.
        let retrySpam = failed?.llmConversation.contains(where: {
            $0.content.hasPrefix(LLMConstants.llmServerErrorRetryNotePrefix)
        }) ?? false
        XCTAssertFalse(retrySpam, "A permanent error must not append a retry note")
    }

    /// A context overflow reported by the server fails the step after ONE attempt, and the
    /// recorded reason carries the provider's remedy, not only the server's sentence. Until
    /// 2026-09-07 the step re-sent the byte-identical oversized wire every
    /// `retryDelaySeconds` — with `maxLLMRetries = 0`, forever (playbook R2.7.4).
    func testContextOverflow_failsStepAfterOneAttempt_andNamesTheRemedy() async throws {
        makeService(script: [LLMClientError.providerError(
            "input length (200000 tokens) exceeds the model's maximum context length (32768 tokens)")])
        let stepID = "swe_overflow"
        let task = makeRunningTask(taskID: 3, stepID: stepID)
        mockDelegate.taskToMutate = task

        service.startStepExecution(
            stepID: stepID, taskID: 3, task: task, runIndex: 0, stepIndex: 0)

        try await waitUntil { self.step(in: 3, stepID: stepID)?.status == .failed }

        XCTAssertEqual(stubClient.callCount, 1, "an overflow must not be retried — the resend is byte-identical")
        let failed = step(in: 3, stepID: stepID)
        let errorNote = failed?.messages.last(where: {
            $0.content.hasPrefix("\(StepExecution.llmErrorNotePrefix): ")
        })
        let text = try XCTUnwrap(errorNote?.content)
        XCTAssertTrue(text.contains("context window"), text)
        XCTAssertTrue(text.contains("32768"), "the server's own numbers stay in the reason: \(text)")
        XCTAssertTrue(text.contains("context length"), "the provider remedy is named: \(text)")
        let retrySpam = failed?.llmConversation.contains(where: {
            $0.content.hasPrefix(LLMConstants.llmServerErrorRetryNotePrefix)
        }) ?? false
        XCTAssertFalse(retrySpam, "no \"attempt N\" note for a permanent error")
    }

    /// The other half of the overflow rule, and the reason the arm sits AHEAD of
    /// `isRetryable`: when the conversation can actually be made smaller, the refusal opens a
    /// compaction epoch and the same response is retried once against the folded wire. No LLM
    /// call is spent on a summary — that request would carry the same oversized conversation —
    /// so the seed is built from the notes the step already recorded.
    ///
    /// RED: move the arm below `if !LLMRetryPolicy.isRetryable(error) { throw error }` → the
    /// step fails on the first refusal and `callCount` stays at 1.
    func testContextOverflow_withFoldableWire_compactsAndRetriesTheSameResponse() async throws {
        makeService(script: [
            LLMClientError.providerError("context overflow: the prompt is too long"),
            // The retry's own answer, and a permanent one so the loop ends here rather than
            // running until the safety cap.
            LLMClientError.badHTTPStatus(404, "{\"error\":{\"code\":\"model_not_found\"}}"),
        ])
        let stepID = "swe_overflow_foldable"
        var task = makeRunningTask(taskID: 4, stepID: stepID)
        task.runs[0].steps[0].scratchpad = "Findings: the parser is recursive-descent."
        task.runs[0].steps[0].wireTranscript = [
            ChatMessage(role: .system, content: "System prompt"),
            ChatMessage(role: .user, content: "## Supervisor Task\nBuild it."),
            ChatMessage(role: .assistant, content: "Reading the parser."),
            ChatMessage(role: .tool, content: #"{"ok":true}"#),
        ]
        mockDelegate.taskToMutate = task

        service.startStepExecution(
            stepID: stepID, taskID: 4, task: task, runIndex: 0, stepIndex: 0)

        try await waitUntil { self.step(in: 4, stepID: stepID)?.status == .failed }

        XCTAssertEqual(
            stubClient.callCount, 2,
            "the refusal must be retried exactly once, against the compacted wire")
        let failed = step(in: 4, stepID: stepID)
        XCTAssertTrue(
            failed?.llmConversation.contains { $0.sourceContext == .compaction } ?? false,
            "the epoch reports itself to the feed")
        let retrySpam = failed?.llmConversation.contains {
            $0.content.hasPrefix(LLMConstants.llmServerErrorRetryNotePrefix)
        } ?? false
        XCTAssertFalse(retrySpam, "a compaction is not an error retry — no \"attempt N\" note")
    }

    // MARK: - Transient error → retry path (does not fail fast)

    func testHTTP503_takesRetryPath_appendsNoteAndDoesNotFail() async throws {
        // 503 every call; maxLLMRetries = 0 (unlimited). The loop appends the
        // "attempt 1" note BEFORE its backoff sleep — we assert on that note
        // (fast) and cancel during the sleep so the test stays quick.
        makeService(script: [LLMClientError.badHTTPStatus(503, "model loading")])
        let stepID = "swe_503"
        let task = makeRunningTask(taskID: 2, stepID: stepID)
        mockDelegate.taskToMutate = task

        service.startStepExecution(
            stepID: stepID, taskID: 2, task: task, runIndex: 0, stepIndex: 0)

        try await waitUntil {
            self.step(in: 2, stepID: stepID)?.llmConversation.contains(where: {
                $0.content.hasPrefix(LLMConstants.llmServerErrorRetryNotePrefix)
            }) ?? false
        }

        let s = step(in: 2, stepID: stepID)
        XCTAssertNotEqual(s?.status, .failed,
                          "A transient 503 must keep retrying, not fail the step")
        let failureNote = s?.messages.contains(where: {
            $0.content.hasPrefix("\(StepExecution.llmErrorNotePrefix): ")
        }) ?? false
        XCTAssertFalse(failureNote, "No failure reason should be recorded while still retrying")

        await service.cancelStepExecution(stepID: stepID, taskID: 2)
    }

    // MARK: - The server's own wait

    /// A refusal that names its wait (`Retry-After` on a 503, Splash sends 1…59 s) is retried
    /// after THAT wait, rounded up, and the notice says so. `retryDelaySeconds` is 1 here, so a
    /// loop that slept its own default would have made the second call well inside the window
    /// this test holds open.
    /// RED: `let retryDelay = retryDelaySeconds` → the notice reads "Retrying in 1s…" and the
    /// second call arrives after one second.
    func testServerNamedWait_isTheDelayTheLoopSleeps_andTheNoticeStates() async throws {
        makeService(script: [LLMClientError.serverRefused(LLMServerRefusal(
            status: 503, message: "engine is restarting", type: "server_error", code: "engine_recovering",
            disposition: .retry(afterSeconds: 2.2)))])
        let stepID = "swe_retry_after"
        let task = makeRunningTask(taskID: 6, stepID: stepID)
        mockDelegate.taskToMutate = task

        service.startStepExecution(
            stepID: stepID, taskID: 6, task: task, runIndex: 0, stepIndex: 0)
        try await waitUntil { !self.retryNotes(taskID: 6, stepID: stepID).isEmpty }

        let note = try XCTUnwrap(retryNotes(taskID: 6, stepID: stepID).first)
        XCTAssertTrue(note.hasSuffix("Retrying in 3s…"), "2.2 s rounds UP to the notice's whole seconds: \(note)")
        try await Task.sleep(for: .milliseconds(1600))
        XCTAssertEqual(stubClient.callCount, 1, "the loop slept the server's wait, not its own 1 s")
        await service.cancelStepExecution(stepID: stepID, taskID: 6)
    }

    /// `.rateLimited(retryAfter:)` carried its figure to the loop for releases and nothing read
    /// it; it is the same rule.
    func testRateLimitedRetryAfter_isTheDelayTheNoticeStates() async throws {
        makeService(script: [LLMClientError.rateLimited(retryAfter: 4)])
        let stepID = "swe_rate_limited"
        let task = makeRunningTask(taskID: 7, stepID: stepID)
        mockDelegate.taskToMutate = task

        service.startStepExecution(
            stepID: stepID, taskID: 7, task: task, runIndex: 0, stepIndex: 0)
        try await waitUntil { !self.retryNotes(taskID: 7, stepID: stepID).isEmpty }

        let note = try XCTUnwrap(retryNotes(taskID: 7, stepID: stepID).first)
        XCTAssertTrue(note.hasSuffix("Retrying in 4s…"), note)
        await service.cancelStepExecution(stepID: stepID, taskID: 7)
    }

    /// A failure that names no wait keeps the loop's own.
    func testFailureWithoutANamedWait_keepsTheLoopsOwnDelay() async throws {
        makeService(script: [LLMClientError.serverRefused(LLMServerRefusal(
            status: 503, message: "busy", disposition: .retry(afterSeconds: nil)))])
        let stepID = "swe_no_named_wait"
        let task = makeRunningTask(taskID: 8, stepID: stepID)
        mockDelegate.taskToMutate = task

        service.startStepExecution(
            stepID: stepID, taskID: 8, task: task, runIndex: 0, stepIndex: 0)
        try await waitUntil { !self.retryNotes(taskID: 8, stepID: stepID).isEmpty }

        let note = try XCTUnwrap(retryNotes(taskID: 8, stepID: stepID).first)
        XCTAssertTrue(note.hasSuffix("Retrying in 1s…"), note)
        await service.cancelStepExecution(stepID: stepID, taskID: 8)
    }

    // MARK: - Retry notes collapse into a single bubble

    func testRetryNotes_collapseIntoSingleBubble_acrossAttempts() async throws {
        // 503 is retryable; with unlimited retries the loop appends attempt 1, then
        // REPLACES it with attempt 2 (one 2s backoff between) instead of stacking.
        makeService(script: [LLMClientError.badHTTPStatus(503, "down")])
        let stepID = "swe_collapse"
        let task = makeRunningTask(taskID: 3, stepID: stepID)
        mockDelegate.taskToMutate = task

        service.startStepExecution(
            stepID: stepID, taskID: 3, task: task, runIndex: 0, stepIndex: 0)

        // Wait until the SECOND attempt has produced its (collapsed) note.
        try await waitUntil(timeout: 8) {
            let notes = self.retryNotes(taskID: 3, stepID: stepID)
            return notes.count == 1 && (notes.first?.contains("attempt 2") ?? false)
        }
        await service.cancelStepExecution(stepID: stepID, taskID: 3)

        let notes = retryNotes(taskID: 3, stepID: stepID)
        XCTAssertEqual(notes.count, 1,
                       "Retry notes must collapse into a single bubble across attempts, not stack")
    }

    // MARK: - Permanent error on a continuation step

    func testHTTP404_onContinuationStep_failsFast_recordsReason() async throws {
        // A supervisor/revision continuation step (saved session + revisionComment)
        // must also fail fast on a permanent error — the isRetryable guard sits at
        // the top of the catch, ahead of the continuation session-reset logic.
        makeService(script: [LLMClientError.badHTTPStatus(404, "model_not_found")])
        let stepID = "swe_cont"
        let contStep = StepExecution(
            id: stepID, role: .softwareEngineer, title: "SWE Step", status: .running,
            llmConversation: [LLMMessage(role: .system, content: "System prompt")],
            revisionComment: "Fix it.")
        let task = NTMSTask(id: 4, title: "Test", supervisorTask: "Goal",
                            runs: [Run(id: 0, steps: [contStep])])
        mockDelegate.taskToMutate = task

        service.startStepExecution(
            stepID: stepID, taskID: 4, task: task, runIndex: 0, stepIndex: 0)
        try await waitUntil { self.step(in: 4, stepID: stepID)?.status == .failed }

        XCTAssertEqual(stubClient.callCount, 1,
                       "Permanent error on a continuation step must fail fast — no retry")
        let errorNote = step(in: 4, stepID: stepID)?.messages.last {
            $0.content.hasPrefix("\(StepExecution.llmErrorNotePrefix): ")
        }
        XCTAssertTrue(errorNote?.content.contains("404") ?? false,
                      "Continuation-step failure must still record the reason")
    }

    // MARK: - Transient → permanent transition (features coexist)

    func testTransient503ThenPermanent404_collapsedNoteRemains_andFailureRecorded() async throws {
        // Realistic sequence: LM Studio is loading (503, retry) then the model is
        // genuinely missing (404, fail). The collapsed retry note survives in
        // llmConversation AND the failure reason lands in messages.
        makeService(script: [
            LLMClientError.badHTTPStatus(503, "loading"),
            LLMClientError.badHTTPStatus(404, "model_not_found"),
        ])
        let stepID = "swe_mix"
        let task = makeRunningTask(taskID: 5, stepID: stepID)
        mockDelegate.taskToMutate = task

        service.startStepExecution(
            stepID: stepID, taskID: 5, task: task, runIndex: 0, stepIndex: 0)
        try await waitUntil(timeout: 8) { self.step(in: 5, stepID: stepID)?.status == .failed }

        XCTAssertEqual(stubClient.callCount, 2,
                       "Transient 503 retried once, then permanent 404 failed fast")
        // Never floods across the transition — at most one retry note (the planning
        // phase can re-create/clear it between iterations, but it never stacks).
        XCTAssertLessThanOrEqual(retryNotes(taskID: 5, stepID: stepID).count, 1,
                                 "Retry notes must never stack, even across a transient→permanent transition")
        let errorNote = step(in: 5, stepID: stepID)?.messages.last {
            $0.content.hasPrefix("\(StepExecution.llmErrorNotePrefix): ")
        }
        XCTAssertTrue(errorNote?.content.contains("404") ?? false,
                      "The permanent failure reason must be recorded")
    }

    private func retryNotes(taskID: Int, stepID: String) -> [String] {
        (step(in: taskID, stepID: stepID)?.llmConversation ?? [])
            .map { $0.content }
            .filter { $0.hasPrefix(LLMConstants.llmServerErrorRetryNotePrefix) }
    }

    // MARK: - Helpers

    private func waitUntil(
        timeout: TimeInterval = 5.0,
        _ condition: @MainActor () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline {
                throw WaitTimeoutError(timeout: timeout)
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private struct WaitTimeoutError: Error, LocalizedError {
        let timeout: TimeInterval
        var errorDescription: String? {
            "waitUntil: condition not met within \(timeout)s."
        }
    }
}

// MARK: - Scripted throwing stub LLM client

/// Throws a scripted error per call (clamped to the last entry once the script is
/// exhausted). A `nil` script entry means "succeed": yield one content delta, then
/// suspend until cancelled (mimics a live server holding the connection).
final class ScriptedThrowingStubLLMClient: LLMClient, @unchecked Sendable {
    private let lock = NSLock()
    private var _callCount = 0
    var callCount: Int { lock.withLock { _callCount } }
    private let script: [Error?]

    init(script: [Error?]) {
        precondition(!script.isEmpty, "script must have at least one entry")
        self.script = script
    }

    func streamChat(
        config _: LLMConfig,
        messages _: [ChatMessage],
        tools _: [ToolSchema],
        logger _: NetworkLogger?,
        stepID _: String?,
        roleName _: String?
    ) -> AsyncThrowingStream<StreamEvent, Error> {
        let action: Error? = lock.withLock {
            let i = min(_callCount, script.count - 1)
            _callCount += 1
            return script[i]
        }
        return AsyncThrowingStream { continuation in
            if let error = action {
                continuation.finish(throwing: error)
                return
            }
            let producer = Task.detached {
                continuation.yield(StreamEvent(contentDelta: "ok"))
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(50))
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in producer.cancel() }
        }
    }

    func fetchModels(config _: LLMConfig, visionOnly _: Bool) async throws -> [LLMModelInfo] { [] }
}
