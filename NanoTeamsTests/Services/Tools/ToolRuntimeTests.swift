import XCTest
@testable import NanoTeams

@MainActor
final class ToolRuntimeTests: XCTestCase, @unchecked Sendable {
    private let fileManager = FileManager.default
    private var workFolderRoot: URL!
    private var runtime: ToolRuntime!
    private var logURL: URL!
    private var context: ToolExecutionContext!

    private func jsonString(_ object: Any) -> String {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return text
    }

    private func decodeJSONObject(_ text: String) -> [String: Any] {
        guard let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data, options: []),
              let dict = object as? [String: Any] else {
            return [:]
        }
        return dict
    }

    private func makeTempProjectRoot() throws -> URL {
        let fileManager = FileManager.default
        let caches = try? fileManager.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let base = caches ?? fileManager.temporaryDirectory
        let testRoot = base.appendingPathComponent("NanoTeamsTests", isDirectory: true)
        try fileManager.createDirectory(at: testRoot, withIntermediateDirectories: true)
        let tempDir = testRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fileManager.createDirectory(at: tempDir, withIntermediateDirectories: true)
        return tempDir
    }

    private func makeRegistryAndRuntime(workFolderRoot: URL) -> (ToolRuntime, URL) {
        let paths = NTMSPaths(workFolderRoot: workFolderRoot)
        let logURL = paths.toolCallsJSONL(taskID: 0, runID: 0)
        let (_, runtime) = ToolRegistry.defaultRegistry(workFolderRoot: workFolderRoot, toolCallsLogURL: logURL)
        return (runtime, logURL)
    }

    private func makeContext(workFolderRoot: URL) -> ToolExecutionContext {
        ToolExecutionContext(workFolderRoot: workFolderRoot, taskID: Int(), runID: 0, roleID: "test_role")
    }

    private func executeTool(runtime: ToolRuntime, context: ToolExecutionContext, name: String, args: [String: Any]) async -> ToolExecutionResult {
        let call = StepToolCall(name: name, argumentsJSON: jsonString(args))
        return await runtime.executeAll(context: context, toolCalls: [call]).first!
    }

    private func runGit(_ args: [String], in directory: URL) throws -> (Int, String, String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = args
        process.currentDirectoryURL = directory

        let outPipe = Pipe()
        let errorPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errorPipe

        try process.run()
        process.waitUntilExit()

        let stdout = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let stderr = String(data: errorPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        return (Int(process.terminationStatus), stdout, stderr)
    }

    // MARK: - durationMS invariant

    /// `durationMS != nil` iff a handler body actually ran.
    ///
    /// It is documented in CLAUDE.md as an invariant and is the reason `durationMS` is measured
    /// around `handler(context, args)` rather than around the whole call: the value answers "how
    /// long did the tool take", so a record for a call that never reached a tool must carry no
    /// number at all rather than the cost of looking one up and failing.
    private func loggedRecords() throws -> [[String: Any]] {
        let text = try String(contentsOf: logURL, encoding: .utf8)
        return text.split(separator: "\n").compactMap { line in
            guard let data = line.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { return nil }
            return object
        }
    }

    func testDurationMS_presentWhenAHandlerRan() async throws {
        _ = await executeTool(runtime: runtime, context: context, name: ToolNames.listFiles, args: ["path": "."])

        let records = try loggedRecords()
        XCTAssertEqual(records.count, 1)
        let duration = try XCTUnwrap(records[0]["durationMS"] as? Double, "a handler ran, so it must be timed")
        XCTAssertGreaterThanOrEqual(duration, 0)
    }

    /// A tool that ran and FAILED still ran — the catch path times it too.
    func testDurationMS_presentWhenTheHandlerThrew() async throws {
        _ = await executeTool(runtime: runtime, context: context, name: ToolNames.readFile,
                              args: ["path": "does_not_exist_\(UUID().uuidString).txt"])

        let records = try loggedRecords()
        XCTAssertEqual(records.count, 1)
        XCTAssertNotNil(records[0]["durationMS"] as? Double, "an error result is still a run")
    }

    /// No handler, no duration: an unknown tool never reached one.
    func testDurationMS_absentWhenNoHandlerExists() async throws {
        let result = await executeTool(runtime: runtime, context: context,
                                       name: "definitely_not_a_tool", args: [:])
        XCTAssertTrue(result.isError)

        let records = try loggedRecords()
        XCTAssertEqual(records.count, 1)
        XCTAssertNil(records[0]["durationMS"], "nothing ran, so there is nothing to time")
    }

    override func setUp() async throws {
        try await super.setUp()
        workFolderRoot = try makeTempProjectRoot()
        let (runtime, logURL) = makeRegistryAndRuntime(workFolderRoot: workFolderRoot)
        self.runtime = runtime
        self.logURL = logURL
        context = makeContext(workFolderRoot: workFolderRoot)
    }

    override func tearDown() async throws {
        if let workFolderRoot {
            try? fileManager.removeItem(at: workFolderRoot)
        }
        try await super.tearDown()
    }

    func testToolExecutionIsLogged() async throws {
        let fileURL = workFolderRoot.appendingPathComponent("hello.txt", isDirectory: false)
        try "hello".write(to: fileURL, atomically: true, encoding: .utf8)

        let args: [String: Any] = ["path": "."]
        let argsJSON = jsonString(args)
        let call = StepToolCall(name: "list_files", argumentsJSON: argsJSON)
        let result = await runtime.executeAll(context: context, toolCalls: [call]).first!

        let logText = try String(contentsOf: logURL, encoding: .utf8)
        let lines = logText.split(separator: "\n", omittingEmptySubsequences: true)
        XCTAssertEqual(lines.count, 1)

        let record = decodeJSONObject(String(lines[0]))
        XCTAssertEqual(record["toolName"] as? String, "list_files")
        XCTAssertEqual(record["argumentsJSON"] as? String, argsJSON)
        XCTAssertEqual(record["taskID"] as? Int, context.taskID)
        XCTAssertEqual(record["runID"] as? Int, context.runID)
        XCTAssertEqual(record["roleID"] as? String, context.roleID)
        XCTAssertEqual(record["resultJSON"] as? String, result.outputJSON)
        let errorValue = record["errorMessage"]
        XCTAssertTrue(errorValue == nil || errorValue is NSNull)
    }

    func testGitAddStagesFile() async throws {
        _ = try runGit(["init"], in: workFolderRoot)

        let fileURL = workFolderRoot.appendingPathComponent("hello.txt", isDirectory: false)
        try "hello".write(to: fileURL, atomically: true, encoding: .utf8)

        let result = await executeTool(runtime: runtime, context: context, name: "git_add", args: ["paths": ["hello.txt"]])
        let payload = decodeJSONObject(result.outputJSON)
        XCTAssertEqual(payload["ok"] as? Bool, true)

        let (_, statusOut, _) = try runGit(["status", "--porcelain=v1"], in: workFolderRoot)
        XCTAssertTrue(statusOut.contains("A  hello.txt"))
    }

    // MARK: - Tool Arguments Validation Tests

    func testEmptyKeyInArgumentsIsStripped() async {
        // Empty keys are silently stripped (LLMs like gpt-oss-20b emit {"":""} for no-param tools)
        let call = StepToolCall(name: "list_files", argumentsJSON: "{\"\": \"value\"}")
        let result = await runtime.executeAll(context: context, toolCalls: [call]).first!

        // Should succeed — empty key stripped, treated as {}
        let payload = decodeJSONObject(result.outputJSON)
        let errorMessage = payload["error"] as? String ?? ""
        XCTAssertFalse(errorMessage.contains("empty key"))
    }

    func testWhitespaceOnlyKeyIsStripped() async {
        // Whitespace-only keys are silently stripped after trimming
        let call = StepToolCall(name: "list_files", argumentsJSON: "{\"   \": \"value\"}")
        let result = await runtime.executeAll(context: context, toolCalls: [call]).first!

        // Should succeed — whitespace-only key stripped, treated as {}
        let payload = decodeJSONObject(result.outputJSON)
        let errorMessage = payload["error"] as? String ?? ""
        XCTAssertFalse(errorMessage.contains("empty key"))
    }

    func testMalformedJSON_isRefusedAsInvalidArgsNotWrappedAsRawInput() async {
        // Malformed JSON starting with `{` or `[` must be refused cleanly with INVALID_ARGS
        // rather than wrapped in `__raw_input__` (T17d / P1.4).
        for raw in ["{not valid json}", "[unclosed"] {
            let call = StepToolCall(name: "list_files", argumentsJSON: raw)
            let result = await runtime.executeAll(context: context, toolCalls: [call]).first!

            XCTAssertTrue(result.isError, "Malformed JSON must fail: \(raw)")
            let payload = decodeJSONObject(result.outputJSON)
            let error = payload["error"] as? [String: Any]
            XCTAssertEqual(error?["code"] as? String, ToolErrorCode.invalidArgs.rawValue, result.outputJSON)
            let message = error?["message"] as? String ?? ""
            XCTAssertTrue(message.contains("fix the JSON syntax"), result.outputJSON)
            XCTAssertFalse(message.contains("isn't in the correct format"), "No Foundation localizedDescription")
        }
    }

    func testBareProse_refusedOnZeroRequiredStringTool_recoveredOnRequiredStringTool() async throws {
        // `list_files` declares no required string parameter -> bare prose is refused.
        let listCall = StepToolCall(name: ToolNames.listFiles, argumentsJSON: "some plain prose")
        let listResult = await runtime.executeAll(context: context, toolCalls: [listCall]).first!
        XCTAssertTrue(listResult.isError, listResult.outputJSON)
        let listError = decodeJSONObject(listResult.outputJSON)["error"] as? [String: Any]
        XCTAssertEqual(listError?["code"] as? String, ToolErrorCode.invalidArgs.rawValue, listResult.outputJSON)

        // `ask_supervisor` declares required string `question` -> bare prose still recovers via `__raw_input__`.
        let askCall = StepToolCall(name: ToolNames.askSupervisor, argumentsJSON: "Should I proceed?")
        let askResult = await runtime.executeAll(context: context, toolCalls: [askCall]).first!
        XCTAssertFalse(askResult.isError, askResult.outputJSON)
        XCTAssertEqual(askResult.signal, .supervisorQuestion("Should I proceed?"))
    }

    func testEmptyJSONObjectIsValid() async {
        // Empty JSON object {} should be valid
        let call = StepToolCall(name: "list_files", argumentsJSON: "{}")
        let result = await runtime.executeAll(context: context, toolCalls: [call]).first!

        // Should not be an error (though the tool itself might fail for other reasons)
        // The validation should pass for empty object
        let payload = decodeJSONObject(result.outputJSON)
        let errorMessage = payload["error"] as? String ?? ""
        XCTAssertFalse(errorMessage.contains("empty key"))
    }

    func testValidJSONArgsWork() async throws {
        // Create a file so ls has something to list
        let fileURL = workFolderRoot.appendingPathComponent("test.txt", isDirectory: false)
        try "test".write(to: fileURL, atomically: true, encoding: .utf8)

        let call = StepToolCall(name: "list_files", argumentsJSON: "{\"path\": \".\"}")
        let result = await runtime.executeAll(context: context, toolCalls: [call]).first!

        XCTAssertFalse(result.isError)
        let payload = decodeJSONObject(result.outputJSON)
        XCTAssertEqual(payload["ok"] as? Bool, true)
    }

    func testEmptyStringArgumentsIsValid() async {
        // Empty string args should be treated as empty object
        let call = StepToolCall(name: "list_files", argumentsJSON: "")
        let result = await runtime.executeAll(context: context, toolCalls: [call]).first!

        // Empty string should be converted to {} which is valid
        let payload = decodeJSONObject(result.outputJSON)
        let errorMessage = payload["error"] as? String ?? ""
        XCTAssertFalse(errorMessage.contains("empty key"))
    }

    func testWhitespaceOnlyArgumentsIsValid() async {
        // Whitespace-only args should be treated as empty object
        let call = StepToolCall(name: "list_files", argumentsJSON: "   ")
        let result = await runtime.executeAll(context: context, toolCalls: [call]).first!

        // Whitespace should be converted to {} which is valid
        let payload = decodeJSONObject(result.outputJSON)
        let errorMessage = payload["error"] as? String ?? ""
        XCTAssertFalse(errorMessage.contains("empty key"))
    }

    func testLiteralNewlinesInJSONArgsAreSanitized() async throws {
        // LLMs stream markdown with literal newlines inside JSON string values.
        // ToolRuntime should sanitize these before JSON parsing so tools get correct args.
        let fileURL = workFolderRoot.appendingPathComponent("test.txt", isDirectory: false)
        try "existing content".write(to: fileURL, atomically: true, encoding: .utf8)

        // Simulate LLM emitting JSON with literal newline inside a string value
        let argsWithLiteralNewline = "{\"path\":\"test.txt\",\"content\":\"line1\nline2\nline3\"}"
        let call = StepToolCall(name: "write_file", argumentsJSON: argsWithLiteralNewline)
        let result = await runtime.executeAll(context: context, toolCalls: [call]).first!

        // Should succeed — sanitize fixes the JSON before parsing
        XCTAssertFalse(result.isError, "write_file should succeed after sanitizing literal newlines")

        // Verify the file was written with correct content (newlines preserved via round-trip)
        let written = try String(contentsOf: fileURL, encoding: .utf8)
        XCTAssertEqual(written, "line1\nline2\nline3")
    }

    // MARK: - escapeJSON Control Characters (Round 5 regression)

    // MARK: - Cancellation envelope emission

    /// When the surrounding `Task` is cancelled before `executeAll` runs, every
    /// call in the batch — including the first — must come back as a cancellation
    /// envelope. The caller's index-paired interleave in
    /// `LLMExecutionService.executeToolCalls` reads `freshResults[freshIdx++]`
    /// per non-cached/non-rejected call; without 1:1 results-per-call,
    /// `freshIdx += 1` walks off the end and crashes with an out-of-range trap.
    func testExecuteAll_preCancelledTask_emitsCancellationEnvelopeForEveryCall() async {
        let runtimeRef = self.runtime!
        let contextRef = self.context!
        let calls = [
            StepToolCall(providerID: "p1", name: "list_files", argumentsJSON: #"{"path":"."}"#),
            StepToolCall(providerID: "p2", name: "list_files", argumentsJSON: #"{"path":"."}"#),
            StepToolCall(providerID: "p3", name: "list_files", argumentsJSON: #"{"path":"."}"#),
        ]
        let task = Task.detached { () -> [ToolExecutionResult] in
            await runtimeRef.executeAll(context: contextRef, toolCalls: calls)
        }
        task.cancel()
        let results = await task.value

        XCTAssertEqual(results.count, calls.count,
                       "Cancellation must preserve 1:1 result-per-call mapping; the interleave at LLMExecutionService+ToolExecution depends on this invariant.")
        for (index, r) in results.enumerated() {
            XCTAssertTrue(r.isError, "Cancelled result #\(index) must be marked isError=true")
            // Unified envelope shape: `{ok:false, error:{code:"CANCELLED", ...}}`.
            // The same shape is emitted by `ToolErrorHandler` when it catches
            // `ProcessRunnerError.cancelled` — downstream classifiers
            // (`MemoryTagStore.processBuild` / `processTests`, the
            // conversation-repair tail scanner) match on `error.code` and
            // must see one signal regardless of the cancel source.
            XCTAssertTrue(
                r.outputJSON.contains(#""ok":false"#),
                "Cancelled result #\(index) must use the unified error envelope shape; got: \(r.outputJSON)"
            )
            XCTAssertTrue(
                r.outputJSON.contains(#""code":"CANCELLED""#),
                "Cancelled result #\(index) must carry CANCELLED code (matches ToolErrorCode.cancelled.rawValue); got: \(r.outputJSON)"
            )
            XCTAssertEqual(r.toolName, calls[index].name,
                           "Envelope must carry the original tool name so the conversation feedback names what the model called.")
            XCTAssertEqual(r.argumentsJSON, calls[index].argumentsJSON,
                           "Envelope must echo the original arguments so the conversation history stays consistent.")
        }
    }

    /// On an UNCANCELLED batch, every call must still execute normally — pins
    /// that the cancellation loop in `executeAll` doesn't accidentally short-
    /// circuit the happy path (e.g. by reading a stale `Task.isCancelled` from
    /// a parent context that wasn't ours).
    func testExecuteAll_uncancelled_executesEveryCall() async throws {
        let fileURL = workFolderRoot.appendingPathComponent("present.txt")
        try "present".write(to: fileURL, atomically: true, encoding: .utf8)

        let calls = [
            StepToolCall(providerID: "p1", name: "list_files", argumentsJSON: #"{"path":"."}"#),
            StepToolCall(providerID: "p2", name: "read_file", argumentsJSON: #"{"path":"present.txt"}"#),
        ]
        let results = await runtime.executeAll(context: context, toolCalls: calls)
        XCTAssertEqual(results.count, 2)
        for (index, r) in results.enumerated() {
            XCTAssertFalse(r.isError,
                           "Uncancelled call #\(index) must succeed; got envelope: \(r.outputJSON)")
            XCTAssertFalse(
                r.outputJSON.contains("\"error\":\"cancelled\""),
                "Uncancelled call #\(index) must NOT carry a cancellation envelope; got: \(r.outputJSON)"
            )
        }
    }

    func testEscapeJSON_ControlCharacters_ProducesValidJSON() async throws {
        let root = try makeTempProjectRoot()
        let (rt, _) = makeRegistryAndRuntime(workFolderRoot: root)
        let context = makeContext(workFolderRoot: root)

        // Create .nanoteams directory
        let paths = NTMSPaths(workFolderRoot: root)
        try FileManager.default.createDirectory(at: paths.nanoteamsDir, withIntermediateDirectories: true)

        // Call a non-existent tool whose name contains ANSI escape and null chars
        let badName = "tool\u{1b}_test\u{0}_end\u{1f}"
        let call = StepToolCall(name: badName, argumentsJSON: "{}")
        let result = await rt.executeAll(context: context, toolCalls: [call]).first!

        // The outputJSON must be valid JSON (parseable by JSONSerialization)
        let data = result.outputJSON.data(using: .utf8)!
        let parsed = try? JSONSerialization.jsonObject(with: data, options: [])
        XCTAssertNotNil(parsed, "outputJSON with control chars must be valid JSON")

        // Should indicate tool not found
        XCTAssertTrue(result.outputJSON.contains("tool_not_found") || result.outputJSON.contains("not_found"),
                      "Should contain tool_not_found error")
        XCTAssertTrue(result.isError)
    }

    // MARK: - T27: Deferred vs parking signal logging in tool_calls.jsonl

    func testDeferredFinalizedSignals_skipInterimStubInToolCallsJSONL_whileParkingSignalsStillLog() async throws {
        // Non-parking deferred signal (`task_status`) emits an interim pending stub that finalizers
        // replace, so `ToolRuntime.executeOne` must NOT write a duplicate stub to `tool_calls.jsonl`.
        let deferredResult = await executeTool(
            runtime: runtime, context: context, name: ToolNames.taskStatus, args: ["task_id": 1])
        XCTAssertFalse(deferredResult.isError, deferredResult.outputJSON)
        XCTAssertTrue(ToolRuntime.isDeferredFinalizedSignal(deferredResult.signal))
        XCTAssertFalse(
            fileManager.fileExists(atPath: logURL.path),
            "Non-parking deferred signal must not log an interim stub in tool_calls.jsonl")

        // Synchronous validation error on the same tool (`signal == nil`) DOES log immediately.
        let badResult = await executeTool(
            runtime: runtime, context: context, name: ToolNames.taskStatus, args: [:])
        XCTAssertTrue(badResult.isError)
        XCTAssertEqual(try loggedRecords().count, 1)

        // Parking signals (`ask_supervisor`, `wait_for_events`) STILL log pending immediately.
        let askResult = await executeTool(
            runtime: runtime, context: context, name: ToolNames.askSupervisor, args: ["question": "Ready?"])
        XCTAssertFalse(askResult.isError)
        XCTAssertFalse(ToolRuntime.isDeferredFinalizedSignal(askResult.signal))

        let waitResult = await executeTool(
            runtime: runtime, context: context, name: ToolNames.waitForEvents, args: [:])
        XCTAssertFalse(waitResult.isError)
        XCTAssertFalse(ToolRuntime.isDeferredFinalizedSignal(waitResult.signal))

        XCTAssertEqual(try loggedRecords().count, 3)

        // `logDeferredCall` writes ONE resolved record with `durationMS`.
        runtime.logDeferredCall(
            taskID: context.taskID,
            runID: context.runID,
            roleID: context.roleID,
            toolName: ToolNames.taskStatus,
            argumentsJSON: #"{"task_id":1}"#,
            resultJSON: #"{"ok":true,"data":{"status":"running"}}"#,
            errorMessage: nil,
            durationMS: 42.5)
        let records = try loggedRecords()
        XCTAssertEqual(records.count, 4)
        XCTAssertEqual(records[3]["toolName"] as? String, ToolNames.taskStatus)
        XCTAssertEqual(records[3]["durationMS"] as? Double, 42.5)
    }

    func testUnknownToolHint_usesModeNeutralToolListWording() async {
        let result = await executeTool(
            runtime: runtime, context: context, name: "nonexistent_tool_probe", args: [:])
        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.outputJSON.contains("in your tool list"), result.outputJSON)
        XCTAssertFalse(result.outputJSON.contains("in your system prompt"), result.outputJSON)
    }
}
