import XCTest

@testable import NanoTeams

/// Tests for LLMExecutionService+ToolExecution — tool execution pipeline,
/// authorization, identical-write rejection, result processing,
/// loop detection, and Supervisor auto-answer handling.
@MainActor
final class ToolExecutionTests: XCTestCase {

    var service: LLMExecutionService!
    var mockDelegate: MockLLMExecutionDelegate!
    var tempDir: URL!
    var runtime: ToolRuntime!
    var tracker: ToolCallTracker!
    var orphanService: LLMExecutionService!

    override func setUp() async throws {
        try await super.setUp()
        MonotonicClock.shared.reset()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        service = LLMExecutionService(repository: NTMSRepository())
        mockDelegate = MockLLMExecutionDelegate()
        mockDelegate.workFolderURL = tempDir
        service.attach(delegate: mockDelegate)

        let (_, rt) = ToolRegistry.defaultRegistry(
            workFolderRoot: tempDir,
            toolCallsLogURL: tempDir.appendingPathComponent("tool_calls.jsonl"),
            isDefaultStorage: false
        )
        runtime = rt
        tracker = ToolCallTracker()
    }

    override func tearDown() async throws {
        runtime = nil
        tracker = nil
        orphanService = nil
        service = nil
        mockDelegate = nil
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        tempDir = nil
        try await super.tearDown()
    }

    // MARK: - Helpers

    private func makeToolCall(
        name: String,
        args: String = "{}",
        providerID: String? = nil
    ) -> StepToolCall {
        StepToolCall(
            providerID: providerID ?? UUID().uuidString,
            name: name,
            argumentsJSON: args
        )
    }

    private func makeTask() -> NTMSTask {
        let run = Run(id: 0, roleStatuses: ["eng": .working])
        return NTMSTask(id: 0, title: "Test Task", supervisorTask: "Goal", runs: [run])
    }

    /// Mutable reference cell for capturing booleans across the synchronous
    /// handler/test boundary. The handler runs on a cooperative-pool thread;
    /// the test reads back on `@MainActor` after `await batch.value`.
    /// `@unchecked Sendable` is sound because there's no concurrent access —
    /// the read happens-after the write via the await suspension point.
    private final class ThreadCaptureBox: @unchecked Sendable {
        var onMain: Bool?
    }

    /// `Thread.isMainThread` and `Thread.sleep` are `@available(*, noasync)`, and registry
    /// handlers became `async` when `ToolHandler.handle` did. Both probes below want exactly
    /// what the attribute warns about — reading the thread, and OCCUPYING it — so the escape
    /// is a synchronous wrapper rather than a rewrite that would change what is pinned.
    /// `Task.sleep` in `holdThread` would SUSPEND instead of holding, and the suspended task
    /// would then observe the cancel in flight — the opposite of the "a sync handler already
    /// running completes" arm this test exists to pin.
    private nonisolated static func isOnMainThread() -> Bool { Thread.isMainThread }
    private nonisolated static func holdThread(_ seconds: TimeInterval) {
        Thread.sleep(forTimeInterval: seconds)
    }

    // MARK: - executeToolCalls: Authorization

    func testExecuteToolCalls_unauthorizedTool_returnsError() async {
        let task = makeTask()
        let call = makeToolCall(name: "write_file", args: #"{"path":"/test.txt","content":"hi"}"#)

        let batch = await service.executeToolCalls(
            resolvedToolCalls: [call],
            gateRefusals: [],
            allowedToolNames: ["read_file", "list_files"],
            runtime: runtime,
            tracker: tracker,
            task: task,
            runIndex: 0,
            roleID: "test_role"
        )

        XCTAssertEqual(batch.count, 1)
        XCTAssertTrue(batch[0].isError)
        XCTAssertTrue(batch[0].outputJSON.contains("tool_not_authorized"))
    }

    // MARK: - executeToolCalls: pre-runtime rejections mirror into BOTH audit logs

    /// A runtime owning both per-run logger instances pointed at the given URLs.
    private func makeRuntimeWithBothLogs(jsonlURL: URL, netURL: URL) -> ToolRuntime {
        let (_, rt) = ToolRegistry.defaultRegistry(
            workFolderRoot: tempDir,
            toolCallsLogURL: jsonlURL,
            networkLogger: NetworkLogger(logURL: netURL)
        )
        return rt
    }

    private func networkToolCallRecords(at url: URL) throws -> [NetworkLogRecord] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        let all = try NetworkLogTestReading.strictRecords(at: url)
        return all.filter { $0.direction == .toolCall }
    }

    private func jsonlLines(at url: URL) -> [String] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").map(String.init).filter { !$0.isEmpty }
    }

    func testExecuteToolCalls_unauthorized_logsBothLogs() async throws {
        let task = makeTask()
        let jsonlURL = tempDir.appendingPathComponent("rej_unauth.jsonl")
        let netURL = tempDir.appendingPathComponent("rej_unauth.json")
        let rt = makeRuntimeWithBothLogs(jsonlURL: jsonlURL, netURL: netURL)
        let call = makeToolCall(name: "write_file", args: #"{"path":"/test.txt","content":"hi"}"#)

        _ = await service.executeToolCalls(
            resolvedToolCalls: [call],
            gateRefusals: [],
            allowedToolNames: ["read_file", "list_files"],
            runtime: rt,
            tracker: tracker,
            task: task,
            runIndex: 0,
            roleID: "test_role"
        )

        let netRecords = try networkToolCallRecords(at: netURL)
        XCTAssertEqual(netRecords.count, 1)
        XCTAssertTrue(netRecords[0].body?.contains("tool_not_authorized") == true)
        XCTAssertNotNil(netRecords[0].errorMessage)

        let lines = jsonlLines(at: jsonlURL)
        XCTAssertEqual(lines.count, 1)
        XCTAssertTrue(lines[0].contains("write_file"))
        XCTAssertTrue(lines[0].contains("tool_not_authorized"))
    }

    func testExecuteToolCalls_identicalWrite_logsBothLogs() async throws {
        let task = makeTask()
        let jsonlURL = tempDir.appendingPathComponent("rej_dup.jsonl")
        let netURL = tempDir.appendingPathComponent("rej_dup.json")
        let rt = makeRuntimeWithBothLogs(jsonlURL: jsonlURL, netURL: netURL)
        let args = #"{"path":"dup.txt","content":"same"}"#
        let first = makeToolCall(name: "write_file", args: args)
        let second = makeToolCall(name: "write_file", args: args)

        // First write executes (also logged, since this runtime has both loggers),
        // second is the identical-write rejection.
        _ = await service.executeToolCalls(
            resolvedToolCalls: [first, second],
            gateRefusals: [],
            allowedToolNames: ["write_file"],
            runtime: rt,
            tracker: tracker,
            task: task,
            runIndex: 0,
            roleID: "test_role"
        )

        let netRecords = try networkToolCallRecords(at: netURL)
        XCTAssertTrue(netRecords.contains { $0.body?.contains("identical_write_loop") == true })

        let lines = jsonlLines(at: jsonlURL)
        XCTAssertTrue(lines.contains { $0.contains("identical_write_loop") })
    }

    func testExecuteToolCalls_mixedBatch_everyCallLoggedToBoth() async throws {
        let task = makeTask()
        let jsonlURL = tempDir.appendingPathComponent("mixed.jsonl")
        let netURL = tempDir.appendingPathComponent("mixed.json")
        let rt = makeRuntimeWithBothLogs(jsonlURL: jsonlURL, netURL: netURL)
        let executed = makeToolCall(name: "list_files", args: #"{"path":"."}"#)
        let rejected = makeToolCall(name: "write_file", args: #"{"path":"/x.txt","content":"hi"}"#)

        _ = await service.executeToolCalls(
            resolvedToolCalls: [executed, rejected],
            gateRefusals: [],
            allowedToolNames: ["list_files"],
            runtime: rt,
            tracker: tracker,
            task: task,
            runIndex: 0,
            roleID: "test_role"
        )

        // The user-facing promise: EVERY call (executed + rejected) appears in BOTH
        // logs — record count equals call count.
        let netRecords = try networkToolCallRecords(at: netURL)
        XCTAssertEqual(netRecords.count, 2)
        let netBodies = netRecords.compactMap(\.body).joined()
        XCTAssertTrue(netBodies.contains("list_files"))
        XCTAssertTrue(netBodies.contains("write_file"))

        let lines = jsonlLines(at: jsonlURL)
        XCTAssertEqual(lines.count, 2)
    }

    func testExecuteToolCalls_emptyBatch_noLogsNoCrash() async {
        let task = makeTask()
        let jsonlURL = tempDir.appendingPathComponent("empty.jsonl")
        let netURL = tempDir.appendingPathComponent("empty.json")
        let rt = makeRuntimeWithBothLogs(jsonlURL: jsonlURL, netURL: netURL)

        let batch = await service.executeToolCalls(
            resolvedToolCalls: [],
            gateRefusals: [],
            allowedToolNames: ["list_files"],
            runtime: rt,
            tracker: tracker,
            task: task,
            runIndex: 0,
            roleID: "test_role"
        )
        XCTAssertTrue(batch.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: jsonlURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: netURL.path))
    }

    /// Pins the documented ordering: rejections are grouped and logged BEFORE the
    /// executed batch, so a rejected call emitted AFTER an executed one still lands
    /// first in the log (not interleaved into emission position).
    func testExecuteToolCalls_rejectionLoggedBeforeExecuted() async throws {
        let task = makeTask()
        let jsonlURL = tempDir.appendingPathComponent("order.jsonl")
        let netURL = tempDir.appendingPathComponent("order.json")
        let rt = makeRuntimeWithBothLogs(jsonlURL: jsonlURL, netURL: netURL)
        let executed = makeToolCall(name: "list_files", args: #"{"path":"."}"#)        // idx 0
        let rejected = makeToolCall(name: "write_file", args: #"{"path":"/x.txt","content":"hi"}"#)  // idx 1

        _ = await service.executeToolCalls(
            resolvedToolCalls: [executed, rejected],
            gateRefusals: [],
            allowedToolNames: ["list_files"],
            runtime: rt,
            tracker: tracker,
            task: task,
            runIndex: 0,
            roleID: "test_role"
        )

        let lines = jsonlLines(at: jsonlURL)
        XCTAssertEqual(lines.count, 2)
        let writeIndex = lines.firstIndex { $0.contains("write_file") }
        let listIndex = lines.firstIndex { $0.contains("\"list_files\"") }
        XCTAssertNotNil(writeIndex)
        XCTAssertNotNil(listIndex)
        XCTAssertLessThan(writeIndex!, listIndex!,
                          "Rejected call (emitted 2nd) is logged before the executed call (emitted 1st)")
    }

    func testExecuteToolCalls_loggingDisabled_doesNotCrash() async {
        let task = makeTask()
        let jsonlURL = tempDir.appendingPathComponent("none.jsonl")
        let netURL = tempDir.appendingPathComponent("none.json")
        // Runtime with NO loggers.
        let (_, rt) = ToolRegistry.defaultRegistry(workFolderRoot: tempDir, toolCallsLogURL: nil)
        let call = makeToolCall(name: "write_file", args: #"{"path":"/x.txt","content":"hi"}"#)

        let batch = await service.executeToolCalls(
            resolvedToolCalls: [call],
            gateRefusals: [],
            allowedToolNames: ["read_file"],
            runtime: rt,
            tracker: tracker,
            task: task,
            runIndex: 0,
            roleID: "test_role"
        )
        XCTAssertEqual(batch.count, 1)
        XCTAssertTrue(batch[0].isError)
        XCTAssertFalse(FileManager.default.fileExists(atPath: jsonlURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: netURL.path))
    }

    func testExecuteToolCalls_authorizedTool_executes() async {
        let task = makeTask()

        // ls on the project root (relative path ".") should succeed
        let call = makeToolCall(name: "list_files", args: #"{"path":"."}"#)

        let batch = await service.executeToolCalls(
            resolvedToolCalls: [call],
            gateRefusals: [],
            allowedToolNames: ["list_files"],
            runtime: runtime,
            tracker: tracker,
            task: task,
            runIndex: 0,
            roleID: "test_role"
        )

        XCTAssertEqual(batch.count, 1)
        XCTAssertFalse(batch[0].isError)
    }

    func testExecuteToolCalls_aliasResolution_grepToSearch() async {
        let task = makeTask()

        // "grep" should alias to "search" — but "search" must be in allowed set
        let call = makeToolCall(name: "grep", args: #"{"query":"test"}"#)

        let batch = await service.executeToolCalls(
            resolvedToolCalls: [call],
            gateRefusals: [],
            allowedToolNames: ["search"],
            runtime: runtime,
            tracker: tracker,
            task: task,
            runIndex: 0,
            roleID: "test_role"
        )

        XCTAssertEqual(batch.count, 1)
        // The alias should resolve to search, which is in allowed set
        XCTAssertFalse(batch[0].isError,
                       "Aliased tool 'grep' should resolve to 'search' and pass authorization")
    }

    // MARK: - executeToolCalls: Re-execution (no cache) + identical-write guard

    /// Counts handler invocations across the synchronous handler/test boundary.
    /// `@unchecked Sendable` is sound: each call is awaited before the next is issued,
    /// so there's no concurrent access — reads happen-after writes via the await
    /// suspension point. NSLock guards the rare case the runtime ever invokes the
    /// handler on a different thread for the same call (defense in depth).
    private final class CallCounterBox: @unchecked Sendable {
        private let lock = NSLock()
        private var _count = 0
        var count: Int {
            lock.withLock { _count }
        }
        func increment() {
            lock.withLock { _count += 1 }
        }
    }

    /// Regression pin (PT2): "every authorized call hits `ToolRuntime`" is a behavioural
    /// guarantee — not a string-absence in the envelope. A counting probe handler is
    /// invoked once per `executeToolCalls` pass with identical args. After two
    /// sequential passes, `counter.count` MUST be 2. Any regression that re-introduces
    /// a result-replay short-circuit (regardless of marker name) would observe 1.
    func testExecuteToolCalls_repeatRead_runtimeInvokedEachTime() async {
        let probeName = "probe_invocation_count"
        let counter = CallCounterBox()
        let registry = ToolRegistry()
        registry.register(name: probeName) { _, _ in
            counter.increment()
            return ToolExecutionResult(
                toolName: probeName,
                argumentsJSON: "{}",
                outputJSON: #"{"ok":true,"data":{}}"#,
                isError: false
            )
        }
        service.executionStates[TaskStepKey(taskID: 0, stepID: "test_role")] = LLMExecutionService.StepExecutionState()
        let probeRuntime = ToolRuntime(registry: registry, logger: nil)

        for _ in 0..<2 {
            _ = await service.executeToolCalls(
                resolvedToolCalls: [makeToolCall(name: probeName)],
                gateRefusals: [],
                allowedToolNames: [probeName],
                runtime: probeRuntime,
                tracker: tracker,
                task: makeTask(),
                runIndex: 0,
                roleID: "test_role"
            )
        }

        XCTAssertEqual(counter.count, 2,
                       "Probe handler must run on every executeToolCalls pass — no cache short-circuit. A regression that reintroduces result replay would observe 1.")
    }

    /// Regression pin (PT1): two `write_file` calls with identical `(path, content)`
    /// emitted in ONE LLM response (same batch) MUST result in: index 0 executes once,
    /// index 1 is rejected with `identical_write_loop`. The atomic
    /// `tracker.checkAndRecordWrite` inside `executeToolCalls` is what makes the
    /// second-call rejection structural rather than ordering-dependent. A regression
    /// that reverts to two split calls (`isDuplicate?` then later `record`) where the
    /// record happens AFTER the dispatch boundary would leak both writes to disk.
    func testExecuteToolCalls_twoIdenticalWritesInSingleBatch_secondRejected() async {
        // write_file requires relative paths (sandboxed under workFolderRoot).
        let args = #"{"path":"dup.txt","content":"hello"}"#
        let call1 = makeToolCall(name: "write_file", args: args)
        let call2 = makeToolCall(name: "write_file", args: args)
        service.executionStates[TaskStepKey(taskID: 0, stepID: "test_role")] = LLMExecutionService.StepExecutionState()

        let batch = await service.executeToolCalls(
            resolvedToolCalls: [call1, call2],
            gateRefusals: [],
            allowedToolNames: ["write_file"],
            runtime: runtime,
            tracker: tracker,
            task: makeTask(),
            runIndex: 0,
            roleID: "test_role"
        )

        XCTAssertEqual(batch.count, 2)
        XCTAssertFalse(batch[0].isError, "First write_file must execute")
        XCTAssertFalse(batch[0].outputJSON.contains("identical_write_loop"),
                       "First write must NOT carry the identical-write envelope")
        XCTAssertTrue(batch[1].isError, "Second identical write_file must be rejected")
        XCTAssertTrue(batch[1].outputJSON.contains("identical_write_loop"),
                      "Second-call rejection must carry the `identical_write_loop` envelope")
    }

    func testExecuteToolCalls_emptyList_returnsEmpty() async {
        let task = makeTask()

        let batch = await service.executeToolCalls(
            resolvedToolCalls: [],
            gateRefusals: [],
            allowedToolNames: ["read_file"],
            runtime: runtime,
            tracker: tracker,
            task: task,
            runIndex: 0,
            roleID: "test_role"
        )

        XCTAssertTrue(batch.isEmpty)
    }

    // MARK: - processToolResults: pre-finalize skip predicate

    /// `processToolResults` skips its pre-record loop for `.exploratorySearch` and
    /// `.visionAnalysis` signals — their async finalizers (`appendExploratorySearchResult`,
    /// `appendVisionResult`) self-record the REAL envelope into the tracker once the
    /// placeholder `{"status":"exploring"}` / `{"status":"analyzing"}` is rewritten.
    /// Without this skip, the loop detector's `recentCalls` snapshot would see a
    /// placeholder on the next iteration instead of the real result.
    ///
    /// Pinning the skip-predicate as a pure helper means the invariant is testable
    /// without rebuilding the entire `processToolResults` pipeline (client, memoryStore,
    /// conversation, delegate, etc.) — a regression that flips the predicate is caught
    /// here directly.
    func testShouldRecordInTrackerPreFinalize_skipsExploratorySearch() throws {
        let payload = try ExploratorySearchPayload(
            query: "x",
            mode: .substring,
            paths: nil,
            fileGlob: nil,
            contextBefore: 0,
            contextAfter: 0,
            maxResults: 10
        )
        let signal: ToolSignal = .exploratorySearch(payload)
        XCTAssertFalse(LLMExecutionService.shouldRecordInTrackerPreFinalize(signal: signal),
                       "Exploratory search placeholder must be skipped — finalizer self-records the real envelope")
    }

    func testShouldRecordInTrackerPreFinalize_skipsVisionAnalysis() {
        let signal: ToolSignal = .visionAnalysis(imagePath: "x.png", prompt: "describe")
        XCTAssertFalse(LLMExecutionService.shouldRecordInTrackerPreFinalize(signal: signal),
                       "Vision analysis placeholder must be skipped — finalizer self-records the real envelope")
    }

    func testShouldRecordInTrackerPreFinalize_recordsRegularResult() {
        XCTAssertTrue(LLMExecutionService.shouldRecordInTrackerPreFinalize(signal: nil),
                      "Regular (non-async-finalized) results must be recorded in the pre-record loop")
    }

    func testShouldRecordInTrackerPreFinalize_recordsOtherSignals() {
        // Collaboration / artifact / team-creation signals all carry their final envelope
        // synchronously — the pre-record loop must capture them.
        let teamMeeting: ToolSignal = .teamMeeting(topic: "x", participants: [], context: nil)
        XCTAssertTrue(LLMExecutionService.shouldRecordInTrackerPreFinalize(signal: teamMeeting))
    }

    func testExecuteToolCalls_noDelegate_returnsEmpty() async {
        // Service with no delegate attached
        orphanService = LLMExecutionService(repository: NTMSRepository())
        let task = makeTask()
        let call = makeToolCall(name: "list_files", args: "{}")

        let batch = await orphanService.executeToolCalls(
            resolvedToolCalls: [call],
            gateRefusals: [],
            allowedToolNames: ["list_files"],
            runtime: runtime,
            tracker: tracker,
            task: task,
            runIndex: 0,
            roleID: "test_role"
        )

        XCTAssertTrue(batch.isEmpty)
    }

    // MARK: - executeToolCalls: Mixed Batch

    func testExecuteToolCalls_mixedBatch_correctOrdering() async {
        let task = makeTask()

        // Pre-seed the tracker (simulating a prior iteration's read).
        let readArgs = #"{"path":""# + tempDir.path + #"/cached.txt"}"#
        tracker.record(
            toolName: "read_file",
            argumentsJSON: readArgs,
            resultJSON: #"{"content":"cached"}"#,
            isError: false
        )

        let call1 = makeToolCall(name: "write_file") // unauthorized
        let call2 = makeToolCall(name: "read_file", args: readArgs) // re-executes (no cache)
        let call3 = makeToolCall(name: "list_files", args: #"{"path":"."}"#) // fresh

        let batch = await service.executeToolCalls(
            resolvedToolCalls: [call1, call2, call3],
            gateRefusals: [],
            allowedToolNames: ["read_file", "list_files"],
            runtime: runtime,
            tracker: tracker,
            task: task,
            runIndex: 0,
            roleID: "test_role"
        )

        XCTAssertEqual(batch.count, 3)
        // First: unauthorized
        XCTAssertTrue(batch[0].isError)
        XCTAssertTrue(batch[0].outputJSON.contains("tool_not_authorized"))
        // Second: re-executed through ToolRuntime — no `_cached` marker even though
        // an identical entry exists in the tracker. (read_file on a missing path
        // returns an error envelope; ordering preservation is what matters here.)
        XCTAssertFalse(batch[1].outputJSON.contains("\"_cached\""))
        // Third: fresh
        XCTAssertFalse(batch[2].outputJSON.contains("\"_cached\""))
    }

    func testExecuteToolCalls_allUnauthorized_allErrors() async {
        let task = makeTask()

        let calls = [
            makeToolCall(name: "write_file"),
            makeToolCall(name: "delete_file"),
            makeToolCall(name: "git_commit"),
        ]

        let batch = await service.executeToolCalls(
            resolvedToolCalls: calls,
            gateRefusals: [],
            allowedToolNames: ["read_file"],
            runtime: runtime,
            tracker: tracker,
            task: task,
            runIndex: 0,
            roleID: "test_role"
        )

        XCTAssertEqual(batch.count, 3)
        XCTAssertTrue(batch.allSatisfy(\.isError))
    }

    // MARK: - Off-main dispatch + end-to-end cancellation

    /// Pins the off-main dispatch contract: a registered probe handler captures
    /// `Thread.isMainThread` during `handle()`. Caller is `@MainActor`; the
    /// handler must observe `false` because `executeToolCalls` wraps the runtime
    /// dispatch in `Task.detached`. A regression that reverts to a synchronous
    /// `await runtime.executeAll(...)` would silently observe `true` — that's the
    /// original main-thread-hang regression class.
    ///
    /// The `Task.detached` hop is the WHOLE mechanism, and the handler being `async` did not add
    /// a second one — measured, not assumed. Under `SWIFT_APPROACHABLE_CONCURRENCY` (SE-0461) a
    /// `nonisolated async` function runs on the CALLER's executor, so an async handler reached
    /// from a `@MainActor` caller would run on the main actor exactly as the sync one did.
    func testExecuteToolCalls_runsHandlerOffMainActor() async {
        let probeName = "probe_thread_isolation"
        let captured = ThreadCaptureBox()
        let registry = ToolRegistry()
        registry.register(name: probeName) { _, _ in
            captured.onMain = Self.isOnMainThread()
            return ToolExecutionResult(
                toolName: probeName,
                argumentsJSON: "{}",
                outputJSON: #"{"ok":true,"data":{}}"#,
                isError: false
            )
        }
        // Seed an execution state so `currentToolBatchTask` wiring uses the
        // real path rather than the orphan-cancel branch.
        service.executionStates[TaskStepKey(taskID: 0, stepID: "test_role")] = LLMExecutionService.StepExecutionState()

        let probeRuntime = ToolRuntime(registry: registry, logger: nil)
        let batch = await service.executeToolCalls(
            resolvedToolCalls: [makeToolCall(name: probeName)],
            gateRefusals: [],
            allowedToolNames: [probeName],
            runtime: probeRuntime,
            tracker: tracker,
            task: makeTask(),
            runIndex: 0,
            roleID: "test_role"
        )

        XCTAssertEqual(batch.count, 1)
        XCTAssertFalse(batch[0].isError)
        XCTAssertNotNil(captured.onMain, "probe handler must have run")
        XCTAssertFalse(captured.onMain ?? true,
                       "Tool handler MUST execute off main actor (Task.detached). A regression to sync dispatch would freeze the run loop during file I/O / subprocess waits / document extraction.")
    }

    /// Pins the end-to-end cancel wiring: `cancelAllExecutions` cancels the
    /// stored `currentToolBatchTask`; `ToolRuntime.executeAll` observes the
    /// cancellation between calls and emits the unified `cancelled` envelope
    /// for everything that hasn't run yet. Probe #1 holds the worker thread
    /// long enough that the cancel arrives before probe #2 starts.
    func testCancelAllExecutions_propagatesIntoMidBatchToolRuntime() async {
        let probe1Name = "probe_slow"
        let probe2Name = "probe_fast"
        let registry = ToolRegistry()
        let probe1Started = ToolProbeStartSignal()
        registry.register(name: probe1Name) { _, _ in
            // Sync hold — a handler body that never suspends (bash, xcodebuild, git all
            // block their thread), so cancellation can only be observed BETWEEN handlers in
            // `ToolRuntime.executeAll`. The 250 ms hold gives the test time to call
            // `cancelAllExecutions` while probe #1 is still running.
            probe1Started.signal()
            Self.holdThread(0.25)
            return ToolExecutionResult(
                toolName: probe1Name,
                argumentsJSON: "{}",
                outputJSON: #"{"ok":true,"data":{}}"#,
                isError: false
            )
        }
        registry.register(name: probe2Name) { _, _ in
            return ToolExecutionResult(
                toolName: probe2Name,
                argumentsJSON: "{}",
                outputJSON: #"{"ok":true,"data":{}}"#,
                isError: false
            )
        }

        service.executionStates[TaskStepKey(taskID: 0, stepID: "test_role")] = LLMExecutionService.StepExecutionState()
        let probeRuntime = ToolRuntime(registry: registry, logger: nil)
        let call1 = makeToolCall(name: probe1Name)
        let call2 = makeToolCall(name: probe2Name)

        // Spawn the batch on the main actor so executeToolCalls runs in our
        // isolation context but suspends on `await batchTask.value`. The
        // suspension is the window for `cancelAllExecutions` to run.
        let executeTask = Task { @MainActor in
            await self.service.executeToolCalls(
                resolvedToolCalls: [call1, call2],
                gateRefusals: [],
                allowedToolNames: [probe1Name, probe2Name],
                runtime: probeRuntime,
                tracker: self.tracker,
                task: self.makeTask(),
                runIndex: 0,
                roleID: "test_role"
            )
        }

        // This window is TWO-SIDED — the cancel must land after probe #1 starts and before its
        // 250 ms hold ends — and a fixed 80 ms sleep guessed at both ends, so a miss in either
        // direction broke a DIFFERENT assertion below (DEBTS.md D-30). The lower bound is now a
        // FACT: probe #1 raises a signal as its first statement, so the wait ends exactly when
        // it is running. That also widens the upper margin from "250 − 80, if the sleep landed"
        // to the full hold measured from the real start. Same shape as
        // `VisionAndComputerUseApprovalFlowTests.hold(_:)`, which waits for the waiter to be
        // REGISTERED rather than for a duration.
        await waitUntil("probe #1 to begin running on the cooperative pool") {
            probe1Started.hasStarted
        }
        service.cancelAllExecutions()

        let batch = await executeTask.value
        XCTAssertEqual(batch.count, 2)
        // Probe #1 was already running when cancel arrived — sync handlers
        // don't observe in-flight cancellation, so it completes normally.
        XCTAssertFalse(
            batch[0].isError,
            "probe #1 ran to completion before cancel boundary; got envelope: \(batch[0].outputJSON)"
        )
        // Probe #2 is the regression target: the cancel must reach
        // `ToolRuntime.executeAll`'s between-calls check and emit the unified
        // cancelled envelope for probe #2.
        XCTAssertTrue(
            batch[1].isError,
            "probe #2 must be marked cancelled; got envelope: \(batch[1].outputJSON)"
        )
        XCTAssertTrue(
            batch[1].outputJSON.contains(#""code":"CANCELLED""#),
            "probe #2 envelope must carry the unified CANCELLED code; got: \(batch[1].outputJSON)"
        )
    }

    // MARK: - buildCollaborationToolResult

    func testBuildCollaborationToolResult_validJSON() {
        let result = service.buildCollaborationToolResult(
            toolName: "ask_teammate",
            response: "The design spec looks good."
        )

        XCTAssertTrue(result.contains("ask_teammate"))
        XCTAssertTrue(result.contains("The design spec looks good."))
        XCTAssertTrue(result.contains("\"ok\":true") || result.contains("\"ok\" : true"))
    }

    func testBuildCollaborationToolResult_emptyResponse() {
        let result = service.buildCollaborationToolResult(toolName: "ask_supervisor", response: "")

        XCTAssertTrue(result.contains("ask_supervisor"))
    }

    // MARK: - resolveTeam

    func testResolveTeam_withPreferredTeamID_returnsTeam() async {
        await setupProjectWithTask()

        let team = mockDelegate.snapshot?.workFolder.activeTeam
        let task = NTMSTask(id: 0, title: "T", supervisorTask: "G", preferredTeamID: team?.id)

        let resolved = service.resolveTeam(task: task)

        XCTAssertNotNil(resolved)
        XCTAssertEqual(resolved?.id, team?.id)
    }

    func testResolveTeam_withoutPreferredTeamID_fallsBackToActiveTeam() async {
        await setupProjectWithTask()

        let task = NTMSTask(id: 0, title: "T", supervisorTask: "G")

        let resolved = service.resolveTeam(task: task)

        XCTAssertNotNil(resolved)
    }

    // MARK: - checkAndInjectLoopWarning

    func testCheckAndInjectLoopWarning_noLoop_noWarning() async {
        let stepID = "test_step"
        var messages: [ChatMessage] = []

        service._testRegisterStepTask(stepID: stepID, taskID: Int())
        setupDelegateWithTask(stepID: stepID)

        // Record a single tool call — not enough for loop detection
        tracker.record(toolName: "read_file", argumentsJSON: "{}", resultJSON: "{}", isError: false)

        await service.checkAndInjectLoopWarning(
            stepID: stepID,
            taskID: 0,
            tracker: tracker,
            allowedToolNames: [],
            conversationMessages: &messages
        )

        XCTAssertTrue(messages.isEmpty, "No loop detected, so no warning should be injected")
    }

    func testCheckAndInjectLoopWarning_repetitiveTool_injectsWarning() async {
        let stepID = "test_step"
        var messages: [ChatMessage] = []

        service._testRegisterStepTask(stepID: stepID, taskID: Int())
        setupDelegateWithTask(stepID: stepID)

        // Record many identical calls to trigger loop detection
        for _ in 0..<10 {
            tracker.record(
                toolName: "read_file",
                argumentsJSON: #"{"path":"/test.txt"}"#,
                resultJSON: #"{"content":"same"}"#,
                isError: false
            )
        }

        await service.checkAndInjectLoopWarning(
            stepID: stepID,
            taskID: 0,
            tracker: tracker,
            allowedToolNames: [ToolNames.askSupervisor],
            conversationMessages: &messages
        )

        // Deterministic since the all-reads category arm was removed: an all-read window
        // now reaches the identity branch, so 10 identical reads ARE `.repetitiveTool`.
        // (Before that, this window hit `.readOnlyLoop` first and the asserts here were
        // conditional — green for the wrong reason.)
        XCTAssertEqual(messages.count, 1, "10 identical reads must fire the loop warning")
        XCTAssertTrue(messages[0].content?.contains("Loop detected") ?? false)
        XCTAssertTrue(messages[0].content?.contains("identical arguments") ?? false)
    }

    // MARK: - loopWarningMessage (pure, tool-aware)

    /// The loop warning must name ONLY tools present in the role's schema —
    /// the pre-fix text steered every role toward edit_file/git_commit/
    /// create_artifact, sending read-only and chat roles into a
    /// tool_not_authorized ping-pong.
    func testLoopWarningMessage_scratchpadLoop_writerRole_namesEditFile() {
        let message = LLMExecutionService.loopWarningMessage(
            loopDetection: .repetitivePlanning(count: 4),
            allowedToolNames: [ToolNames.editFile, ToolNames.writeFile, ToolNames.askSupervisor]
        )
        XCTAssertTrue(message.contains("edit_file"))
        XCTAssertTrue(message.contains("ask_supervisor"))
        XCTAssertFalse(message.contains("create_artifact"), "not in this role's schema")
    }

    func testLoopWarningMessage_scratchpadLoop_readOnlyRole_namesNoWriteTools() {
        let message = LLMExecutionService.loopWarningMessage(
            loopDetection: .repetitivePlanning(count: 4),
            allowedToolNames: [ToolNames.readFile, ToolNames.search]
        )
        XCTAssertFalse(message.contains("edit_file"))
        XCTAssertFalse(message.contains("git_commit"))
        XCTAssertFalse(message.contains("create_artifact"))
        XCTAssertFalse(message.contains("ask_supervisor"), "not in schema → not suggested")
    }

    /// The message states the observed FACT and then one directive. It used to interpolate
    /// a string the DETECTOR had composed, which is how a read-only role came to be told to
    /// "make a code change or commit"; the fact is now stated here, where the schema is
    /// known. Tone assertions unchanged.
    func testLoopWarningMessage_genericLoop_statesTheFact_noShouting() {
        let message = LLMExecutionService.loopWarningMessage(
            loopDetection: .repetitiveTool(tool: ToolNames.readFile, count: 3),
            allowedToolNames: [ToolNames.askSupervisor]
        )
        XCTAssertTrue(message.contains("identical arguments"), message)
        XCTAssertTrue(
            message.contains("3 times in a row"),
            "the claim must match the detector's consecutive-run semantics: \(message)")
        XCTAssertFalse(message.contains("⚠️"), "no emoji decoration")
        XCTAssertFalse(message.contains("LOOP DETECTED"), "no caps-shouting")
    }

    // MARK: - handleSupervisorAutoAnswer

    func testHandleSupervisorAutoAnswer_manualMode_returnsNil() async {
        let stepID = "test_step"
        let outcome = LLMExecutionService.ToolResultsOutcome(
            shouldStopForSupervisor: true,
            supervisorQuestion: "What framework?",
            supervisorToolCallProviderIDs: ["tc-1"]
        )
        var messages: [ChatMessage] = []
        let task = makeTask()

        let result = try? await service.handleSupervisorAutoAnswer(
            outcome: outcome,
            stepID: stepID,
            supervisorMode: .manual,
            task: task,
            runIndex: 0,
            stepIndex: 0,
            client: NativeLMStudioClient(),
            config: LLMConfig(),
            conversationMessages: &messages
        )

        XCTAssertNil(result, "Manual mode should not auto-answer")
    }

    func testHandleSupervisorAutoAnswer_autovisorSupervised_suppressesAutoAnswer() async {
        // Autovisor universal-supervisor gate (AutovisorPolicy.supervisesTask):
        // a top-level non-manager task in autonomous mode must NOT be
        // auto-answered while the feature + trigger are on — the step parks at
        // .needsSupervisorInput and the manager answers it. Returning nil here
        // (without touching the conversation) is what makes the tool loop stop
        // for supervisor instead of generating an in-loop answer.
        mockDelegate.snapshot = WorkFolderContext(
            projection: WorkFolderProjection(
                state: WorkFolderState(name: "Test", autovisorTaskID: 99),
                settings: ProjectSettings(autovisorEnabled: true),
                teams: []
            ),
            tasksIndex: TasksIndex(),
            toolDefinitions: [],
            activeTaskID: nil,
            activeTask: nil
        )

        let outcome = LLMExecutionService.ToolResultsOutcome(
            shouldStopForSupervisor: true,
            supervisorQuestion: "What framework?",
            supervisorToolCallProviderIDs: ["tc-1"]
        )
        var messages: [ChatMessage] = []
        let task = makeTask()  // id 0, top-level — not the manager (99)

        let result = try? await service.handleSupervisorAutoAnswer(
            outcome: outcome,
            stepID: "test_step",
            supervisorMode: .autonomous,
            task: task,
            runIndex: 0,
            stepIndex: 0,
            client: NativeLMStudioClient(),
            config: LLMConfig(),
            conversationMessages: &messages
        )

        XCTAssertNil(result, "Supervised task must not auto-answer — the manager answers it")
        XCTAssertTrue(messages.isEmpty, "Suppression must not inject any answer message")
    }

    func testHandleSupervisorAutoAnswer_noQuestion_returnsNil() async {
        let stepID = "test_step"
        let outcome = LLMExecutionService.ToolResultsOutcome(
            shouldStopForSupervisor: false,
            supervisorQuestion: nil,
            supervisorToolCallProviderIDs: []
        )
        var messages: [ChatMessage] = []
        let task = makeTask()

        let result = try? await service.handleSupervisorAutoAnswer(
            outcome: outcome,
            stepID: stepID,
            supervisorMode: .autonomous,
            task: task,
            runIndex: 0,
            stepIndex: 0,
            client: NativeLMStudioClient(),
            config: LLMConfig(),
            conversationMessages: &messages
        )

        XCTAssertNil(result, "No question should return nil")
    }

    // MARK: - Cleanup Verification

    /// Seeds a running Task that observes its own cancellation, so the assertion
    /// proves `cleanup()` actually CANCELLED it — entry removal alone would leave
    /// an in-flight `run_xcodebuild`/`bash` subprocess running unobserved.
    private func makeCancellationLatch(stepID: String, taskID: Int) -> XCTestExpectation {
        let cancelled = expectation(description: "running task cancelled for \(stepID)")
        let task = Task<Void, Never> {
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(5))
            }
            cancelled.fulfill()
        }
        service._testInjectRunningTask(stepID: stepID, taskID: taskID, runningTask: task)
        return cancelled
    }

    func testClearRunningTask_cleansAllState_andCancelsTheRunningTask() async {
        let stepID = "test_step"
        let cancelled = makeCancellationLatch(stepID: stepID, taskID: 0)
        service._testSetActiveModel(stepID: stepID, taskID: 0, base: "http://x", model: "m")

        service.clearRunningTask(stepID: stepID, taskID: 0)

        await fulfillment(of: [cancelled], timeout: 3)
        XCTAssertTrue(service.activeModelKeys().isEmpty)
    }

    func testCancelStepExecution_cleansState_andCancelsTheRunningTask() async {
        let stepID = "test_step"
        let cancelled = makeCancellationLatch(stepID: stepID, taskID: 0)
        service._testSetActiveModel(stepID: stepID, taskID: 0, base: "http://x", model: "m")

        await service.cancelStepExecution(stepID: stepID, taskID: 0)

        await fulfillment(of: [cancelled], timeout: 3)
        XCTAssertTrue(service.activeModelKeys().isEmpty)
    }

    func testCancelAllExecutions_cleansAllState_andCancelsEveryRunningTask() async {
        let first = makeCancellationLatch(stepID: "step1", taskID: 0)
        let second = makeCancellationLatch(stepID: "step2", taskID: 0)
        service._testSetActiveModel(stepID: "step1", taskID: 0, base: "http://x", model: "m1")
        service._testSetActiveModel(stepID: "step2", taskID: 0, base: "http://x", model: "m2")

        service.cancelAllExecutions()

        await fulfillment(of: [first, second], timeout: 3)
        XCTAssertTrue(service.activeModelKeys().isEmpty)
    }

    // MARK: - P0.9 / T14: WireToolOutputGuard

    func testWireToolOutputGuard_clampsUnboundedStreamsToValidJSONWithHeadTailAndWarning() throws {
        // Multi-byte Cyrillic + ASCII payload exceeding the custom limit for `bash`, `bash_output`, and MCP tools.
        let headMarker = "HEAD_MARKER_ПРИВЕТ_"
        let tailMarker = "_TAIL_MARKER_КОНЕЦ"
        let hugeStdout = headMarker + String(repeating: "строка вывода лога 0123456789\n", count: 600) + tailMarker
        let rawEnvelope = makeSuccessEnvelope(data: ["stdout": hugeStdout, "exit_code": "0"])
        XCTAssertGreaterThan(rawEnvelope.utf8.count, 4_000)

        for tool in [ToolNames.bash, ToolNames.bashOutput, "mcp__logs__dump"] {
            let clamped = WireToolOutputGuard.clampIfNeeded(toolName: tool, outputJSON: rawEnvelope, maxBytes: 4_000)
            XCTAssertLessThanOrEqual(clamped.utf8.count, 4_000, "\(tool) output must stay <= maxBytes")
            let parsed = try XCTUnwrap(
                JSONSerialization.jsonObject(with: Data(clamped.utf8)) as? [String: Any],
                "\(tool) clamped output must remain valid JSON")
            let meta = try XCTUnwrap(parsed["meta"] as? [String: Any])
            XCTAssertEqual(meta["truncated"] as? Bool, true)
            let warnings = meta["warnings"] as? [String] ?? []
            XCTAssertFalse(warnings.isEmpty, "\(tool) must include an actionable R1.8.1 narrowing warning")
            let data = try XCTUnwrap(parsed["data"] as? [String: Any])
            let excerpt = (data["stdout"] as? String) ?? (data["output_excerpt"] as? String) ?? ""
            XCTAssertTrue(excerpt.contains("HEAD_MARKER"), "\(tool) must preserve head: \(excerpt)")
            XCTAssertTrue(excerpt.contains("TAIL_MARKER"), "\(tool) must preserve tail: \(excerpt)")
        }
    }

    func testWireToolOutputGuard_neverTruncatesReadFileBelow100KB_butClampsExtremeBomb() throws {
        let twentyKB = makeSuccessEnvelope(data: ["content": String(repeating: "a", count: 20_000)])
        for tool in [ToolNames.readFile, ToolNames.readLines] {
            let untouched = WireToolOutputGuard.clampIfNeeded(toolName: tool, outputJSON: twentyKB, maxBytes: 2_000)
            XCTAssertEqual(untouched, twentyKB,
                           "R2.5.6: \(tool) must never be silently truncated below WireToolOutputGuard.maxBytes (100 KB)")
        }

        let bomb = makeSuccessEnvelope(data: ["content": String(repeating: "x", count: 140_000)])
        let clampedBomb = WireToolOutputGuard.clampIfNeeded(toolName: ToolNames.readFile, outputJSON: bomb)
        XCTAssertLessThanOrEqual(clampedBomb.utf8.count, WireToolOutputGuard.maxBytes)
        let parsed = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(clampedBomb.utf8)) as? [String: Any])
        XCTAssertEqual((parsed["meta"] as? [String: Any])?["truncated"] as? Bool, true)
    }

    func testWireToolOutputGuard_clampsNonStringDataAndAlternateTopLevelKeys() throws {
        // 1. Massive non-string payload inside `data` (array of ints) without a `meta` key:
        //    clamps by excerpting the serialized `data` dictionary and creating `meta`.
        let numbers = Array(0..<800)
        let arrayData = try JSONSerialization.data(withJSONObject: ["ok": true, "data": ["items": numbers]])
        let arrayJSON = try XCTUnwrap(String(data: arrayData, encoding: .utf8))
        let clampedArray = WireToolOutputGuard.clampIfNeeded(
            toolName: ToolNames.bash, outputJSON: arrayJSON, maxBytes: 1_500)
        XCTAssertLessThanOrEqual(clampedArray.utf8.count, 1_500)
        let parsedArray = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(clampedArray.utf8)) as? [String: Any])
        XCTAssertEqual((parsedArray["meta"] as? [String: Any])?["truncated"] as? Bool, true)
        XCTAssertNotNil((parsedArray["data"] as? [String: Any])?["excerpt"] as? String)

        // 2. Top-level string `data`, `content`, and `response` shapes each get excerpted in place.
        let bigText = "START_" + String(repeating: "payload_chunk_", count: 300) + "_FINISH"
        for key in ["data", "content", "response"] {
            let objectData = try JSONSerialization.data(withJSONObject: ["ok": true, key: bigText])
            let objectJSON = try XCTUnwrap(String(data: objectData, encoding: .utf8))
            let clamped = WireToolOutputGuard.clampIfNeeded(
                toolName: ToolNames.bash, outputJSON: objectJSON, maxBytes: 1_500)
            XCTAssertLessThanOrEqual(clamped.utf8.count, 1_500, "key=\(key)")
            let parsed = try XCTUnwrap(
                JSONSerialization.jsonObject(with: Data(clamped.utf8)) as? [String: Any])
            let field = try XCTUnwrap(parsed[key] as? String, "expected excerpted string for \(key)")
            XCTAssertTrue(field.contains("START_"), "head missing for \(key)")
            XCTAssertTrue(field.contains("_FINISH"), "tail missing for \(key)")
            XCTAssertEqual((parsed["meta"] as? [String: Any])?["truncated"] as? Bool, true)
        }

        // 3. Unknown top-level key with no `ok` field falls through to makeFallbackEnvelope (`ok ?? true`).
        let unknownData = try JSONSerialization.data(withJSONObject: ["payload": bigText])
        let unknownJSON = try XCTUnwrap(String(data: unknownData, encoding: .utf8))
        let clampedUnknown = WireToolOutputGuard.clampIfNeeded(
            toolName: ToolNames.bash, outputJSON: unknownJSON, maxBytes: 1_500)
        XCTAssertLessThanOrEqual(clampedUnknown.utf8.count, 1_500)
        let parsedUnknown = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(clampedUnknown.utf8)) as? [String: Any])
        XCTAssertEqual(parsedUnknown["ok"] as? Bool, true)
        XCTAssertNotNil((parsedUnknown["data"] as? [String: Any])?["excerpt"] as? String)
    }

    func testWireToolOutputGuard_fallbackEnvelopeHandlesRawTextEscapingAndShortBudget() throws {
        // Non-JSON raw text bypasses dictionary clamping and lands in makeFallbackEnvelope.
        let rawText = "RAW_HEAD_" + String(repeating: "plain log line\n", count: 200) + "_RAW_TAIL"
        let clampedRaw = WireToolOutputGuard.clampIfNeeded(
            toolName: ToolNames.bash, outputJSON: rawText, maxBytes: 1_200)
        XCTAssertLessThanOrEqual(clampedRaw.utf8.count, 1_200)
        let parsedRaw = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(clampedRaw.utf8)) as? [String: Any])
        XCTAssertEqual(parsedRaw["ok"] as? Bool, true)
        let rawExcerpt = try XCTUnwrap((parsedRaw["data"] as? [String: Any])?["excerpt"] as? String)
        XCTAssertTrue(rawExcerpt.contains("RAW_HEAD_"))
        XCTAssertTrue(rawExcerpt.contains("_RAW_TAIL"))

        // Control-character raw text expands 6x under JSON escaping (`\u0001`), driving the
        // proportional shrink loop inside makeFallbackEnvelope.
        let escapedRaw = String(repeating: "\u{0001}", count: 1_500)
        let clampedEscaped = WireToolOutputGuard.clampIfNeeded(
            toolName: ToolNames.bash, outputJSON: escapedRaw, maxBytes: 1_000)
        XCTAssertLessThanOrEqual(clampedEscaped.utf8.count, 1_000)

        // Tight limit where even the 64-byte floor expands past `limitBytes` returns via `excerptBudget <= 64`.
        let clampedFloor = WireToolOutputGuard.clampIfNeeded(
            toolName: ToolNames.bash, outputJSON: escapedRaw, maxBytes: 300)
        let parsedFloor = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(clampedFloor.utf8)) as? [String: Any])
        XCTAssertEqual((parsedFloor["meta"] as? [String: Any])?["truncated"] as? Bool, true)

        // Control-character-bracketed payload stays over `limitBytes` through all 4 shrink attempts
        // while keeping `excerptBudget > 64`, exercising the post-loop empty-excerpt fallback.
        let bracketed = String(repeating: "\u{0001}", count: 400)
            + String(repeating: "a", count: 4_000)
            + String(repeating: "\u{0001}", count: 400)
        let clampedBracketed = WireToolOutputGuard.clampIfNeeded(
            toolName: ToolNames.bash, outputJSON: bracketed, maxBytes: 4_000)
        let parsedBracketed = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(clampedBracketed.utf8)) as? [String: Any])
        XCTAssertEqual((parsedBracketed["data"] as? [String: Any])?["excerpt"] as? String, "")

        // Valid JSON dictionary under an ultra-tight limit exceeds `effectiveLimit` after
        // `clampEnvelopeDictionary` and falls back through `clampIfNeeded`'s outer fallback.
        let tinyDictData = try JSONSerialization.data(
            withJSONObject: ["ok": false, "data": ["stdout": String(repeating: "z", count: 400)]])
        let tinyDictJSON = try XCTUnwrap(String(data: tinyDictData, encoding: .utf8))
        let clampedTiny = WireToolOutputGuard.clampIfNeeded(
            toolName: ToolNames.bash, outputJSON: tinyDictJSON, maxBytes: 120)
        let parsedTiny = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(clampedTiny.utf8)) as? [String: Any])
        XCTAssertEqual(parsedTiny["ok"] as? Bool, false)

        // Tiny `maxUTF8Bytes` (<= reserveMarkerBytes + 16) returns a direct UTF-8 prefix.
        let shortPrefix = WireToolOutputGuard.excerptHeadAndTail(
            "hello world this string is well past twenty bytes", maxUTF8Bytes: 20)
        XCTAssertLessThanOrEqual(shortPrefix.utf8.count, 20)
        XCTAssertTrue(shortPrefix.hasPrefix("hello"))
    }

    func testLogResolvedDeferredToolCall_fallsBackToRunZero_andAppendCollaborationHandlesEmptyRuns() async {
        // Explicit nil runID with no loaded task resolves to runID 0 and writes to run 0's log.
        mockDelegate.loggingEnabled = true
        mockDelegate.workFolderURL = tempDir
        mockDelegate.taskToMutate = nil
        service.logResolvedDeferredToolCall(
            stepID: "step1",
            taskID: 77,
            runID: nil,
            toolName: ToolNames.search,
            argumentsJSON: #"{"query":"x"}"#,
            resultJSON: #"{"ok":true}"#,
            isError: false,
            durationMS: 12
        )
        let expectedLog = NTMSPaths(workFolderRoot: tempDir)
            .toolCallsJSONL(taskID: 77, runID: 0, ancestors: [])
        XCTAssertTrue(FileManager.default.fileExists(atPath: expectedLog.path))

        // `appendCollaborationResult` with a deferred-finalized signal on a task with empty `runs`
        // resolves `resolvedRunID` via `task.runs.last?.id ?? 0`.
        let emptyRunsTask = NTMSTask(id: 78, title: "Empty", supervisorTask: "Goal", runs: [])
        service._testRegisterStepTask(stepID: "autovisor", taskID: emptyRunsTask.id)
        let listResult = ToolExecutionResult(
            providerID: "tc_list",
            toolName: ToolNames.listTasks,
            argumentsJSON: "{}",
            outputJSON: #"{"ok":true,"data":{"status":"pending"}}"#,
            isError: false,
            signal: .listTasks
        )
        var conversation: [ChatMessage] = []
        _ = await service.appendCollaborationResult(
            result: listResult,
            toolCallID: UUID(),
            roleForMessage: .autovisor,
            stepID: "autovisor",
            task: emptyRunsTask,
            runIndex: 0,
            stepIndex: 0,
            client: NativeLMStudioClient(),
            config: LLMConfig(),
            networkLogger: nil,
            conversationMessages: &conversation
        )
        XCTAssertEqual(conversation.count, 1)
        XCTAssertEqual(conversation[0].role, .tool)
    }

    // MARK: - P1.1: update_scratchpad wire note folds into `.tool` turn

    func testProcessRegularToolResult_foldsScratchpadFailureWarningIntoToolTurn() async {
        let team = TeamTemplateFactory.autovisor()
        let managerStep = StepExecution(id: "autovisor", role: .autovisor, title: "Manager", status: .running)
        var task = NTMSTask(
            id: 42, title: "T", supervisorTask: "G",
            runs: [Run(id: 0, steps: [managerStep], roleStatuses: ["autovisor": .working])])
        task.preferredTeamID = team.id
        mockDelegate.taskToMutate = task
        mockDelegate.snapshot = WorkFolderContext(
            projection: WorkFolderProjection(
                state: WorkFolderState(name: "T", activeTeamID: team.id),
                settings: .defaults, teams: [team]),
            tasksIndex: TasksIndex(), toolDefinitions: [],
            activeTaskID: task.id, activeTask: task)
        mockDelegate.persistAutovisorMemoryResult = false
        service._testRegisterStepTask(stepID: "autovisor", taskID: task.id)

        let result = ToolExecutionResult(
            providerID: "tc_mem",
            toolName: ToolNames.updateScratchpad,
            argumentsJSON: #"{"content":"Standing memory note"}"#,
            outputJSON: #"{"ok":true,"data":{"status":"saved"}}"#,
            isError: false)
        var conversation: [ChatMessage] = []
        var outcome = LLMExecutionService.ToolResultsOutcome()
        let memoryStore = MemoryTagStore(workFolderRoot: tempDir)

        await service.processRegularToolResult(
            result: result,
            stepID: "autovisor",
            taskID: task.id,
            memoryStore: memoryStore,
            wireIsMidPlanning: false,
            allowedToolNames: [],
            conversationMessages: &conversation,
            outcome: &outcome)

        XCTAssertEqual(conversation.count, 1,
                       "Memory write failure warning must fold into update_scratchpad's .tool turn (zero standalone .user turn)")
        XCTAssertEqual(conversation[0].role, .tool)
        XCTAssertEqual(conversation[0].toolCallID, "tc_mem")
        XCTAssertTrue((conversation[0].content ?? "").contains("Memory write to disk failed"),
                      "got: \(conversation[0].content ?? "nil")")
    }

    // MARK: - P0.4: processToolResults mirrors exploratory search error into effectiveResults

    func testProcessToolResults_mirrorsExploratorySearchErrorIntoEffectiveResults() async throws {
        setupDelegateWithTask(stepID: "test_step")
        mockDelegate.exploratorySearchEnabled = false
        let payload = try ExploratorySearchPayload(
            query: "x", mode: .substring, paths: ["/etc/passwd"],
            fileGlob: nil, contextBefore: 0, contextAfter: 0, maxResults: 10)
        let call = StepToolCall(providerID: "tc_es", name: ToolNames.search, argumentsJSON: #"{"query":"x","exploratory":true}"#)
        let interimResult = ToolExecutionResult(
            providerID: "tc_es", toolName: ToolNames.search,
            argumentsJSON: call.argumentsJSON,
            outputJSON: #"{"ok":true,"data":{"status":"exploring"}}"#,
            isError: false, signal: .exploratorySearch(payload))
        var conversation: [ChatMessage] = []
        let outcome = await service.processToolResults(
            resolvedToolCalls: [call],
            results: [interimResult],
            stepID: "test_step",
            roleForMessage: .softwareEngineer,
            task: mockDelegate.taskToMutate!,
            runIndex: 0,
            stepIndex: 0,
            assistantContent: "",
            client: NativeLMStudioClient(),
            config: LLMConfig(),
            tracker: tracker,
            memoryStore: MemoryTagStore(workFolderRoot: tempDir),
            wireIsMidPlanning: false,
            allowedToolNames: [ToolNames.search],
            conversationMessages: &conversation)

        XCTAssertEqual(outcome.effectiveResults.count, 1)
        XCTAssertTrue(outcome.effectiveResults[0].isError,
                      "processToolResults must mirror appendExploratorySearchResult's isError == true into effectiveResults")
    }

    // MARK: - Private Helpers

    private func setupProjectWithTask() async {
        let orchestrator = TestOrchestrator.make()
        await orchestrator.openWorkFolder(tempDir)
        mockDelegate.snapshot = orchestrator.snapshot
        mockDelegate.workFolderURL = tempDir
    }

    private func setupDelegateWithTask(stepID: String) {
        let step = StepExecution(
            id: stepID,
            role: .softwareEngineer,
            title: "Code",
            status: .running
        )
        let run = Run(id: 0, steps: [step], roleStatuses: ["eng": .working])
        let task = NTMSTask(id: 0, title: "Test", supervisorTask: "Goal", runs: [run])

        let taskID = task.id
        service._testRegisterStepTask(stepID: stepID, taskID: taskID)
        mockDelegate.taskToMutate = task
    }
}


/// A one-way flag a tool handler can raise from OFF the main actor, so a test can wait for
/// "the handler is running" instead of sleeping for a guess at how long starting it takes.
/// `NSLock` rather than an actor because the handler body is synchronous by construction — the
/// whole point of the probe it serves is that it never suspends.
private final class ToolProbeStartSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var started = false

    func signal() { lock.withLock { started = true } }
    var hasStarted: Bool { lock.withLock { started } }
}
