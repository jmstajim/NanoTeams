import Foundation

/// Only cases something constructs (wave 32). Three former siblings were declared error
/// routes the runtime deliberately replaced with RECOVERY, so none could ever fire:
/// `toolNotFound` → the missing-handler guard builds its own `tool_not_found` envelope
/// inline; `invalidArgumentsJSON` → unparseable args are wrapped as `__raw_input__` for
/// handler-side recovery; `emptyKeyInArguments` → empty keys are silently stripped
/// (gpt-oss-20b emits `{"":""}` for no-parameter tools). A declared case nobody can
/// construct makes the reader tracing "how does an unknown tool fail" end in a route that
/// never runs — the `LLMStepStop.needsAcceptance` class.
nonisolated enum ToolRuntimeError: LocalizedError {
    case argumentsNotObject
    /// Malformed JSON starting with `{` or `[` that failed `JSONSerialization` even after
    /// control-character sanitization. Refused as `INVALID_ARGS` rather than wrapped as
    /// `__raw_input__` so broken JSON syntax never silently runs under handler defaults.
    case malformedArgumentsJSON
    /// Two keys that are the same name once the whitespace around them is trimmed. Neither
    /// is chosen: which one survived the trim depended on dictionary order, and the bash gate
    /// judged one while the runtime ran the other (2026-11-09).
    case duplicateArgumentKey(String)

    var errorDescription: String? {
        switch self {
        case .argumentsNotObject:
            // The keys are named by the TOOL's schema, so this says the SHAPE and stops:
            // a concrete placeholder here is copyable, and one was copied verbatim into
            // `read_file` on 2026-09-08 (playbook R3.8.8).
            "Tool arguments must be a JSON object whose keys are this tool's parameter names."
        case .malformedArgumentsJSON:
            "Arguments could not be parsed as a JSON object — fix the JSON syntax and send an object matching this tool's parameters."
        case .duplicateArgumentKey(let key):
            "The arguments name `\(key)` more than once, with whitespace around one of the names. "
                + "Send `\(key)` once."
        }
    }
}

nonisolated final class ToolRuntime: @unchecked Sendable {
    private let registry: ToolRegistry
    private let logger: ToolCallLogger?
    /// The per-run `network_log.json` writer, SHARED with the streaming client so
    /// every tool call lands in the same audit file (one instance = one serial
    /// queue = no read-rewrite race). Nil when logging is disabled.
    private let networkLogger: NetworkLogger?

    init(
        registry: ToolRegistry,
        logger: ToolCallLogger?,
        networkLogger: NetworkLogger? = nil
    ) {
        self.registry = registry
        self.logger = logger
        self.networkLogger = networkLogger
    }

    /// How many read-only tool calls of one batch run at once.
    ///
    /// Small on purpose, and the reason is compounding rather than throughput: `search` is one
    /// of the tools admitted here, and it fans its own scan out `SearchExecutor
    /// .defaultScanConcurrency` wide. Four concurrent searches is therefore up to 32 files
    /// resident at `maxSearchableFileBytes` apiece. A model emits a handful of calls per turn
    /// and rarely two searches in one, so the width buys the realistic case (several
    /// `read_file`s, or a read beside a `git_diff`) without authorising the pathological one.
    static let readOnlyBatchConcurrency = 4

    /// Whether this batch may run concurrently.
    ///
    /// Membership comes from `ToolHandlerRegistry.readOnlyTools`, which is DERIVED from
    /// `ToolCategory` (`.fileRead` ∪ `.gitRead`) rather than listed here — so a read-only tool
    /// added later joins automatically, and a tool that changes category leaves. A hand-list
    /// would be a second home for "which tools only observe the work folder", and the one that
    /// drifts (CLAUDE.md #51).
    ///
    /// `bash` is deliberately absent even though most invocations only read: membership is a
    /// property of the TOOL, decided without seeing the command, and `bash` writes or does not
    /// depending on the string. `readOnlyTools`' own doc records the same reasoning for the same
    /// reason.
    ///
    /// A signal-emitting tool is NOT excluded, and `search` is one. Signals are consumed later,
    /// in call order, by `LLMExecutionService+ToolResultProcessing` — running the handler that
    /// produced one concurrently changes nothing about when or in what order it is handled.
    private static func isParallelisable(_ toolCalls: [StepToolCall]) -> Bool {
        toolCalls.count > 1 && toolCalls.allSatisfy {
            ToolHandlerRegistry.readOnlyTools.contains(ToolRegistry.resolveToolName($0.name))
        }
    }

    func executeAll(context: ToolExecutionContext, toolCalls: [StepToolCall]) async
        -> [ToolExecutionResult]
    {
        if Self.isParallelisable(toolCalls) {
            return await executeReadOnlyBatch(context: context, toolCalls: toolCalls)
        }
        var results: [ToolExecutionResult] = []
        results.reserveCapacity(toolCalls.count)
        for (i, call) in toolCalls.enumerated() {
            // Emit one cancellation envelope per remaining call so the caller's
            // index-paired interleave in `LLMExecutionService.executeToolCalls`
            // still gets a 1:1 result-per-call mapping. Without 1:1, `freshIdx`
            // walks off the end of the results array.
            if Task.isCancelled {
                for remaining in toolCalls[i...] {
                    results.append(makeCancelledResult(
                        toolName: remaining.name,
                        argumentsJSON: remaining.argumentsJSON,
                        providerID: remaining.providerID ?? UUID().uuidString
                    ))
                }
                return results
            }
            results.append(await executeOne(context: context, call: call))
        }
        return results
    }

    /// Runs a batch of read-only calls concurrently, returning results in CALL order.
    ///
    /// Order is not cosmetic. The caller interleaves these back against the model's emission
    /// positions by index, and `MemoryTagStore` then stamps them — `<§R1§>`, `<§R2§>` — in that
    /// same order. Tags are handles the model refers back to across turns, so a batch that
    /// numbered them by whichever read finished first would mint a different transcript on every
    /// run for identical inputs. The stamping itself stays where it was, sequential and outside
    /// this class; all that is required here is that the array come back in the order it went in.
    ///
    /// Cancellation differs from the sequential path, deliberately. There, `Task.isCancelled` is
    /// consulted BETWEEN handlers and every remaining call gets a cancel envelope. Here every
    /// call has already started, so the check happens once, before any of them do; a cancel that
    /// lands mid-batch reaches each handler through its own `Task.isCancelled` (these are child
    /// tasks) and the ones that check it — `search` reads it per file — stop early on their own.
    /// The 1:1 result-per-call mapping the caller's `freshIdx` walk depends on holds either way.
    private func executeReadOnlyBatch(
        context: ToolExecutionContext, toolCalls: [StepToolCall]
    ) async -> [ToolExecutionResult] {
        if Task.isCancelled {
            return toolCalls.map {
                makeCancelledResult(
                    toolName: $0.name,
                    argumentsJSON: $0.argumentsJSON,
                    providerID: $0.providerID ?? UUID().uuidString)
            }
        }

        // Collected as (index, result) pairs and sorted at the end rather than written into a
        // pre-sized optional array. Same order, but no "and if a slot were somehow empty" arm:
        // the loop adds exactly `toolCalls.count` tasks and drains the group, so an empty slot
        // was unreachable — and an unreachable fallback is a branch nothing can ever exercise
        // sitting on the path a reader traces to answer "what happens if a tool call vanishes".
        var collected: [(index: Int, result: ToolExecutionResult)] = []
        collected.reserveCapacity(toolCalls.count)
        await withTaskGroup(of: (Int, ToolExecutionResult).self) { group in
            var next = 0
            let window = min(Self.readOnlyBatchConcurrency, toolCalls.count)
            while next < window {
                let index = next
                group.addTask { (index, await self.executeOne(context: context, call: toolCalls[index])) }
                next += 1
            }
            while let (index, result) = await group.next() {
                collected.append((index, result))
                if next < toolCalls.count {
                    let queued = next
                    group.addTask {
                        (queued, await self.executeOne(context: context, call: toolCalls[queued]))
                    }
                    next += 1
                }
            }
        }
        return collected.sorted { $0.index < $1.index }.map(\.result)
    }

    private func executeOne(context: ToolExecutionContext, call: StepToolCall) async
        -> ToolExecutionResult
    {
        let name = ToolRegistry.resolveToolName(call.name)
        let rawArgs = call.argumentsJSON

        let baseRecord = ToolCallLogRecord(
            createdAt: MonotonicClock.shared.now(),
            taskID: context.taskID,
            runID: context.runID,
            roleID: context.roleID,
            toolName: call.name,
            argumentsJSON: rawArgs,
            resultJSON: nil,
            errorMessage: nil
        )

        let providerID = call.providerID ?? UUID().uuidString

        guard let handler = registry.handler(for: name) else {
            let hint = name == call.name
                ? "No handler for '\(call.name)'. Use a tool in your tool list."
                : "No handler for '\(call.name)' (resolved to '\(name)'). Use a tool in your tool list."
            let result = ToolExecutionResult(
                providerID: providerID,
                toolName: call.name,
                argumentsJSON: rawArgs,
                outputJSON: toolErrorJSON(type: "tool_not_found", message: hint),
                isError: true
            )
            logger?.append(baseRecord.withResult(result: result))
            appendNetworkRecord(context: context, call: call, result: result, errorMessage: hint)
            return result
        }

        // Single measurement site covering every tool. `ContinuousClock` (not `MonotonicClock`,
        // which is an ordering source — see `ToolCallLogRecord.durationMS`) and suspend-inclusive,
        // which is the right semantic for perceived tool latency. Two clock reads cost ~40 ns
        // against calls measured in milliseconds, so this is NOT gated behind `#if DEBUG` — the
        // numbers are most needed in release builds and headless runs. The sink is already gated:
        // `logger` is nil when `loggingEnabled` is off.
        let started = ContinuousClock.now
        func elapsedMS() -> Double { (ContinuousClock.now - started).milliseconds }

        do {
            // The ONE reading of the arguments — the same function the approval gates and the
            // write guard read (`ToolCallArguments`), so what was judged is what runs. Through
            // the REGISTRY's schema lookup, not the static table: an MCP tool's schema is the
            // projection of what its server published, registered with its handler, and it is
            // the only thing that can say a call's arguments are the wrong shape before they
            // leave the machine. For a built-in tool the two return the same schema.
            let dispatch: ToolCallArguments.Dispatch
            switch ToolCallArguments.prepare(
                rawJSON: rawArgs, emittedName: call.name,
                schema: { [registry] in registry.schema(for: $0) },
                canRoute: { [registry] in registry.handler(for: $0) != nil }
            ) {
            case .dispatch(let prepared):
                dispatch = prepared
            case .unreadable(let error):
                // An argument fault like any other refusal of the reading — `INVALID_ARGS`, so
                // the model is told to fix the arguments rather than read a bare
                // `execution_failed`; under the resolved name, the raw document as it came.
                let message = ToolErrorHandler.classify(error).message
                let result = ToolExecutionResult(
                    providerID: providerID,
                    toolName: name,
                    argumentsJSON: rawArgs,
                    outputJSON: makeErrorEnvelope(code: .invalidArgs, message: message),
                    isError: true)
                logger?.append(baseRecord.withResult(result: result, errorMessage: message, durationMS: elapsedMS()))
                appendNetworkRecord(context: context, call: call, result: result, errorMessage: message)
                return result
            case .invalid(let toolName, let args, let message):
                var result = makeErrorResult(
                    toolName: toolName, args: args, code: .invalidArgs, message: message)
                result.providerID = providerID
                let note = "arguments refused: " + message
                logger?.append(baseRecord.withResult(result: result, errorMessage: note, durationMS: elapsedMS()))
                appendNetworkRecord(context: context, call: call, result: result, errorMessage: note)
                return result
            }
            // The supervisor-ask routing may have named a different tool than the one emitted.
            let handler = registry.handler(for: dispatch.toolName) ?? handler
            var result = try await handler(context, dispatch.args)
            result.providerID = providerID
            // What the reading did to the call — a renamed or ignored argument — told to the
            // model on the result of the call it changed (REC.5). Both logs record it too:
            // they record this envelope, beside the RAW arguments the model sent.
            result.outputJSON = appendingWarnings(dispatch.notes, toEnvelope: result.outputJSON)
            // Non-parking deferred signals emit an interim `"pending"`/`"exploring"` stub here and
            // are resolved asynchronously by their finalizers, which log ONE resolved record with
            // the raw untagged output and true end-to-end duration (R4.6.2). Parking signals
            // (`ask_supervisor`, `ask_supervisor_form`, `wait_for_events`) still log pending here.
            if !Self.isDeferredFinalizedSignal(result.signal) {
                logger?.append(baseRecord.withResult(result: result, durationMS: elapsedMS()))
            }
            appendNetworkRecord(context: context, call: call, result: result, errorMessage: nil)
            return result
        } catch {
            // One classifier for every foreign error that becomes text the model reads: an
            // app-authored `LocalizedError` passes verbatim, anything else becomes a typed
            // English sentence instead of Foundation's localized one (playbook R1.8.2).
            let message = ToolErrorHandler.classify(error).message
            let result = ToolExecutionResult(
                providerID: providerID,
                toolName: call.name,
                argumentsJSON: rawArgs,
                outputJSON: toolErrorJSON(type: "execution_failed", message: message),
                isError: true
            )
            logger?.append(baseRecord.withResult(
                result: result, errorMessage: message, durationMS: elapsedMS()))
            appendNetworkRecord(context: context, call: call, result: result, errorMessage: message)
            return result
        }
    }

    /// Mirrors an executed tool call into the shared `network_log.json` as a
    /// `.toolCall` record (no-op when network logging is disabled). Cancellation
    /// envelopes (built in `executeAll`, never through `executeOne`) are NOT
    /// logged — parity with `tool_calls.jsonl`.
    private func appendNetworkRecord(
        context: ToolExecutionContext,
        call: StepToolCall,
        result: ToolExecutionResult,
        errorMessage: String?
    ) {
        guard let networkLogger else { return }
        networkLogger.append(NetworkLogger.createToolCallRecord(
            toolName: call.name,
            argumentsJSON: call.argumentsJSON,
            resultJSON: result.outputJSON,
            errorMessage: errorMessage,
            stepID: context.roleID
        ))
    }

    /// True when `signal` is a non-parking deferred signal whose interim `"pending"`/`"exploring"`
    /// stub is replaced asynchronously by a finalizer (`LLMExecutionService`). Those finalizers
    /// write ONE resolved `ToolCallLogRecord` to `tool_calls.jsonl` with the real outcome and
    /// end-to-end duration; parking signals (`ask_supervisor`, `ask_supervisor_form`,
    /// `wait_for_events`) and synchronous results log directly in `executeOne`.
    ///
    /// Exhaustive over `ToolSignal` (no `default`) so adding a new signal forces an explicit choice.
    nonisolated static func isDeferredFinalizedSignal(_ signal: ToolSignal?) -> Bool {
        guard let signal else { return false }
        switch signal {
        case .exploratorySearch, .visionAnalysis, .computerUse,
             .teammateConsultation, .teamMeeting, .changeRequest,
             .delegateToTeam, .cancelDelegation, .resumeDelegation, .forwardToTeam,
             .listTasks, .taskStatus, .createManagedTask, .controlTask, .manageRole,
             .answerTaskQuestion, .messageTask, .scheduleTask, .setWorkFolderContext:
            return true
        case .supervisorQuestion, .supervisorForm, .waitForEvents,
             .concludeMeeting, .artifact, .teamCreation:
            return false
        }
    }

    /// Records the resolved outcome of a deferred call whose interim stub was skipped in
    /// `executeOne`, preserving the `durationMS != nil ⟺ handler executed` invariant.
    func logDeferredCall(
        taskID: Int,
        runID: Int,
        roleID: String,
        toolName: String,
        argumentsJSON: String,
        resultJSON: String,
        errorMessage: String?,
        durationMS: Double
    ) {
        logger?.append(ToolCallLogRecord(
            createdAt: MonotonicClock.shared.now(),
            taskID: taskID,
            runID: runID,
            roleID: roleID,
            toolName: toolName,
            argumentsJSON: argumentsJSON,
            resultJSON: resultJSON,
            errorMessage: errorMessage,
            durationMS: durationMS
        ))
    }

    /// Records a tool call that did NOT go through `executeOne` — pre-runtime
    /// rejections (unauthorized / duplicate-write) and parse failures (malformed /
    /// missing-name). Writes to BOTH per-run sinks the runtime owns:
    /// `tool_calls.jsonl` and `network_log.json`. Each is a single shared instance
    /// (one serial queue), so this is the race-free home for "log a non-executed
    /// call". No-ops for whichever sink has logging disabled.
    func logNonExecutedCall(
        taskID: Int,
        runID: Int,
        roleID: String,
        toolName: String,
        argumentsJSON: String,
        resultJSON: String?,
        errorMessage: String?
    ) {
        logger?.append(ToolCallLogRecord(
            createdAt: MonotonicClock.shared.now(),
            taskID: taskID,
            runID: runID,
            roleID: roleID,
            toolName: toolName,
            argumentsJSON: argumentsJSON,
            resultJSON: resultJSON,
            errorMessage: errorMessage
        ))
        networkLogger?.append(NetworkLogger.createToolCallRecord(
            toolName: toolName,
            argumentsJSON: argumentsJSON,
            resultJSON: resultJSON,
            errorMessage: errorMessage,
            stepID: roleID
        ))
    }

    /// The key under which a document that is not JSON reaches a handler whole, so a built-in
    /// handler reading its arguments leniently can recover it (`requiredString`). An external
    /// MCP server declared no such key, and is never sent it (`MCPDynamicTool`).
    static let rawInputKey = "__raw_input__"

    /// The arguments a tool's handler receives for the document the model wrote — the ONE
    /// reading of it. The runtime dispatches exactly this, and the MCP preflight reads it too
    /// (`MCPDynamicTool.preflight`), so the approval card built from it and what a server
    /// receives cannot disagree.
    nonisolated static func dispatchedArguments(_ rawArgs: String, toolName: String) throws -> [String: Any] {
        // An envelope's inner object is the model's document too, so its keys are read the
        // same way — trimmed, and refused when two of them are one name.
        try normalizedKeys(unwrapReentrantEnvelope(try normalizedArguments(rawArgs), expectedToolName: toolName))
    }

    /// Parses raw JSON arguments string into a normalized [String: Any] dictionary.
    /// Handles empty args, non-JSON plain strings (wraps as `rawInputKey`), and sanitizes keys.
    ///
    /// A `null` document is no arguments, exactly as an empty one is: it is JSON, not prose, and
    /// JSON's word for nothing. `JSONSerialization` refuses a top-level scalar without
    /// `.fragmentsAllowed`, so until 2026-10-28 `null` was filed as prose — a built-in tool read
    /// the text "null" as its first required string, and an MCP server was sent
    /// `{"__raw_input__":"null"}` while the approval card showed "null".
    private nonisolated static func normalizedArguments(_ rawArgs: String) throws -> [String: Any] {
        let trimmedArgs = rawArgs.trimmingCharacters(in: .whitespacesAndNewlines)
        let argsAny: Any
        if trimmedArgs.isEmpty || trimmedArgs == "null" {
            argsAny = [:]
        } else {
            let sanitized = JSONUtilities.sanitizeJSONControlCharacters(trimmedArgs)
            if let data = sanitized.data(using: .utf8),
               let parsed = try? JSONSerialization.jsonObject(with: data, options: [])
            {
                argsAny = parsed
            } else if trimmedArgs.hasPrefix("{") || trimmedArgs.hasPrefix("[") {
                throw ToolRuntimeError.malformedArgumentsJSON
            } else {
                // LLM passed a plain string instead of a JSON object — wrap it so
                // tool handlers declaring a required string can recover via __raw_input__.
                argsAny = [rawInputKey: trimmedArgs] as [String: Any]
            }
        }

        guard let args = argsAny as? [String: Any] else {
            throw ToolRuntimeError.argumentsNotObject
        }

        return try normalizedKeys(args)
    }

    /// The keys as a handler reads them. LLMs sometimes emit keys with leading/trailing
    /// whitespace or newlines (`"\nnew_text"` for `new_text`) — trimmed rather than rejected;
    /// gpt-oss-20b emits `{"":""}` for no-parameter tools — an empty key is dropped. Two keys
    /// that are ONE name once trimmed are refused, never resolved: which of them survived used
    /// to depend on dictionary order, and the bash gate judged one while the runtime ran the
    /// other (2026-11-09). Rebuilt into a fresh dictionary, so the answer cannot depend on the
    /// order the source is visited in either.
    private nonisolated static func normalizedKeys(_ args: [String: Any]) throws -> [String: Any] {
        var out: [String: Any] = [:]
        for (key, value) in args {
            let trimmedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedKey.isEmpty { continue }
            guard out[trimmedKey] == nil else { throw ToolRuntimeError.duplicateArgumentKey(trimmedKey) }
            out[trimmedKey] = value
        }
        return out
    }

    /// Builds an error JSON string for ToolExecutionResult.outputJSON.
    private func toolErrorJSON(type: String, message: String?) -> String {
        if let message {
            return #"{"error":""# + type + #"","message":""# + escapeJSON(message) + #""}"#
        }
        return #"{"error":""# + type + #""}"#
    }

    private func escapeJSON(_ text: String) -> String {
        var out = ""
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x22: out.append(#"\""#)  // "
            case 0x5C: out.append(#"\\"#)  // \
            case 0x0A: out.append(#"\n"#)
            case 0x0D: out.append(#"\r"#)
            case 0x09: out.append(#"\t"#)
            case 0x00...0x08, 0x0B, 0x0C, 0x0E...0x1F:
                out.append(String(format: "\\u%04x", scalar.value))
            default:
                out.append(String(scalar))
            }
        }
        return out
    }

    nonisolated deinit {}
}

nonisolated extension ToolCallLogRecord {
    fileprivate func withResult(
        result: ToolExecutionResult,
        errorMessage: String? = nil,
        durationMS: Double? = nil
    ) -> ToolCallLogRecord {
        ToolCallLogRecord(
            createdAt: createdAt,
            taskID: taskID,
            runID: runID,
            roleID: roleID,
            toolName: toolName,
            argumentsJSON: argumentsJSON,
            resultJSON: result.outputJSON,
            errorMessage: errorMessage,
            durationMS: durationMS,
            // Carried by the RESULT, not measured here: only the handler knows it queued.
            queuedMS: result.queuedMS
        )
    }
}
