import Foundation

/// Helper type for executing tool implementations with standardized error handling.
nonisolated enum ToolErrorHandler {

    /// Executes a tool implementation with standardized error handling.
    /// Catches common error types and converts them to appropriate error results.
    ///
    /// - Parameters:
    ///   - toolName: The name of the tool being executed
    ///   - args: The tool arguments dictionary
    ///   - implementation: The tool implementation closure that may throw. `async` because
    ///     `ToolHandler.handle` is — `search` fans its per-file scan out across a task group,
    ///     and a sync sibling overload would be a second home for the same catch ladder.
    /// - Returns: The tool result, either from successful execution or error handling
    static func execute(
        toolName: String,
        args: [String: Any],
        implementation: () async throws -> ToolExecutionResult
    ) async -> ToolExecutionResult {
        do {
            return try await implementation()
        } catch {
            return envelope(for: error, toolName: toolName, args: args)
        }
    }

    /// The ONE catch ladder, as a function of the error: what `execute` applies to a throw
    /// from its closure, and what a handler applies itself to an error it holds as a VALUE —
    /// `XcodeBuildGate.withExclusiveAccess` returns a `Result` so the queue duration
    /// survives the failure and can be stamped on the envelope this builds.
    static func envelope(
        for error: Error, toolName: String, args: [String: Any]
    ) -> ToolExecutionResult {
        if let result = argumentOrSandboxEnvelope(for: error, toolName: toolName, args: args) {
            return result
        }
        if let result = processOrMCPEnvelope(for: error, toolName: toolName, args: args) {
            return result
        }
        let (code, message) = classify(error)
        return makeErrorResult(toolName: toolName, args: args, code: code, message: message)
    }

    private static func argumentOrSandboxEnvelope(
        for error: Error, toolName: String, args: [String: Any]
    ) -> ToolExecutionResult? {
        if let argumentError = error as? ToolArgumentError {
            return makeErrorResult(
                toolName: toolName, args: args,
                code: .invalidArgs, message: argumentError.localizedDescription)
        }
        if case SandboxPathError.restrictedPath = error {
            return makeErrorResult(
                toolName: toolName, args: args, code: .fileNotFound, message: "File not found.")
        }
        if let pathError = error as? SandboxPathError {
            return makeErrorResult(
                toolName: toolName, args: args,
                code: .invalidArgs, message: pathError.localizedDescription)
        }
        return nil
    }

    private static func processOrMCPEnvelope(
        for error: Error, toolName: String, args: [String: Any]
    ) -> ToolExecutionResult? {
        if case ProcessRunnerError.cancelled = error {
            return makeCancelledResult(toolName: toolName, argumentsJSON: encodeArgsToJSON(args))
        }
        if let runnerError = error as? ProcessRunnerError {
            let (code, message) = classify(processRunnerError: runnerError)
            return makeErrorResult(toolName: toolName, args: args, code: code, message: message)
        }
        if let coercionError = error as? MCPArgumentCoercion.Failure {
            return makeErrorResult(
                toolName: toolName, args: args, code: .invalidArgs, message: coercionError.message)
        }
        if let mcpError = error as? MCPClientError {
            if case .cancelled = mcpError {
                return makeCancelledResult(toolName: toolName, argumentsJSON: encodeArgsToJSON(args))
            }
            let (code, message) = classify(mcpClientError: mcpError)
            return makeErrorResult(toolName: toolName, args: args, code: code, message: message)
        }
        return nil
    }

    // MARK: - Classification

    /// The three `ProcessRunnerError` cases that are not `.cancelled`, each under the
    /// code its own recovery needs.
    ///
    /// All three used to reach the generic arm as `COMMAND_FAILED`, which
    /// `ToolErrorNotePolicy.direction` steers with "if the message indicates bad
    /// arguments, fix them" — true for exactly one of the three. The messages
    /// themselves are `ProcessRunnerError`'s own: app-authored, English, and already
    /// written for this reader (`.launchFailed` even names `working_directory` as the
    /// thing to check), so nothing is paraphrased here.
    static func classify(
        processRunnerError error: ProcessRunnerError
    ) -> (code: ToolErrorCode, message: String) {
        let message = error.errorDescription ?? "The command could not be run."
        switch error {
        case .timeout:
            return (.commandTimedOut, message)
        case .launchFailed:
            // The overwhelmingly common cause is an argument — a `working_directory`
            // that does not exist or cannot be searched (see the case's own doc).
            // `INVALID_ARGS` is what makes the policy print the tool's required list.
            return (.invalidArgs, message)
        case .executableNotFound:
            return (.commandFailed, message)
        case .cancelled:
            // Handled by its own arm above; kept exhaustive so a new case cannot
            // silently inherit a wrong code.
            return (.cancelled, message)
        }
    }

    /// One external server's failures, split by what the model can do about each.
    ///
    /// The messages are `MCPClientError`'s own — app-authored English, already written for
    /// this reader — except the server's `-32602` text, which is the one part of an
    /// "invalid params" that names the argument at fault.
    ///
    /// `.cancelled` is not here: it is answered one arm above with the unified cancellation
    /// envelope, so an abandoned MCP call looks identical to a paused `bash` one.
    static func classify(
        mcpClientError error: MCPClientError
    ) -> (code: ToolErrorCode, message: String) {
        switch error {
        case .rpc(let code, _, _) where code == MCPErrorCode.invalidParams:
            return (.invalidArgs, error.message)
        case .rpc, .inputRequired:
            // The server answered and refused this call — or would not finish it without input
            // this client cannot give. Not `MCP_SERVER_UNAVAILABLE`: it is reachable, and a
            // different call may well succeed.
            return (.mcpToolError, error.message)
        case .timedOut:
            return (.mcpTimedOut, error.message)
        case .notConnected, .transport, .unsupportedProtocolVersion, .handshakeRefused:
            return (.mcpServerUnavailable, error.message)
        case .malformedResult, .pageLimitExceeded, .unknownResultType:
            // The server is reachable and answering — with something this client cannot
            // read. Grouped with "unavailable" because the recovery is the same one:
            // nothing in the CALL reaches it, and the repair is the server.
            return (.mcpServerUnavailable, error.message)
        case .cancelled:
            // Kept exhaustive so a new case cannot silently inherit a wrong code.
            return (.cancelled, error.message)
        }
    }

    /// Classifies everything else ~50 tools can throw — `FileManager`,
    /// `Data(contentsOf:)`, `JSONDecoder`, `Process` — into a typed code and a
    /// STABLE English sentence.
    ///
    /// What this replaced was `error.localizedDescription`, unconditionally, under
    /// `COMMAND_FAILED`. Three harms, and the third is what made it a defect rather
    /// than a style complaint:
    ///
    /// 1. **It is localized.** Cocoa's file errors come back in the user's system
    ///    language, so on a non-English Mac the model is handed a Russian or Japanese
    ///    sentence mid-conversation — and, because nudges are never retired, that
    ///    sentence then rides the prefix of every later request of the step.
    /// 2. **It names absolute paths** (`/Users/<name>/…`), which is precisely what
    ///    `SandboxPathError.restrictedPath` is careful not to leak one arm above.
    /// 3. **It teaches nothing, because the code is always the same.** "no such file"
    ///    and "you don't have permission" arrived under one code, so the policy steered
    ///    both with the generic arm. Classifying restores the distinction the OS
    ///    already made.
    ///
    /// App-authored `LocalizedError`s pass through verbatim: they are English,
    /// sandbox-relative, and written for this reader. Only the system's are rewritten.
    static func classify(_ error: Error) -> (code: ToolErrorCode, message: String) {
        if let decoding = error as? DecodingError {
            return (.commandFailed, describe(decoding))
        }
        if let llmError = error as? LLMClientError {
            return (.commandFailed, llmError.modelFacingDescription)
        }
        if let localized = error as? LocalizedError,
           let text = localized.errorDescription, !text.isEmpty {
            return (.commandFailed, text)
        }
        let nsError = error as NSError
        return classifyNSError(nsError)
    }

    private struct NSErrorKey: Hashable {
        let domain: String
        let code: Int
    }

    private static let knownNSErrors: [NSErrorKey: (code: ToolErrorCode, message: String)] = [
        NSErrorKey(domain: NSCocoaErrorDomain, code: 4): (.fileNotFound, "File not found."),
        NSErrorKey(domain: NSCocoaErrorDomain, code: 260): (.fileNotFound, "File not found."),
        NSErrorKey(domain: NSPOSIXErrorDomain, code: 2): (.fileNotFound, "File not found."),
        NSErrorKey(domain: NSCocoaErrorDomain, code: 257): (.permissionDenied, "Permission denied."),
        NSErrorKey(domain: NSCocoaErrorDomain, code: 513): (.permissionDenied, "Permission denied."),
        NSErrorKey(domain: NSPOSIXErrorDomain, code: 13): (.permissionDenied, "Permission denied."),
        NSErrorKey(domain: NSCocoaErrorDomain, code: 514): (.invalidArgs, "The path is not a valid file name."),
        NSErrorKey(domain: NSCocoaErrorDomain, code: 512): (.commandFailed, "The file could not be written."),
        NSErrorKey(domain: NSCocoaErrorDomain, code: 516): (.conflict, "A file already exists at that path."),
        NSErrorKey(domain: NSCocoaErrorDomain, code: 640): (.commandFailed, "No space left on the volume."),
        NSErrorKey(domain: NSPOSIXErrorDomain, code: 28): (.commandFailed, "No space left on the volume."),
        NSErrorKey(domain: NSPOSIXErrorDomain, code: 21): (.notAFile, "That path is a directory."),
        NSErrorKey(domain: NSCocoaErrorDomain, code: 3840): (.commandFailed, "The file's contents are not valid JSON."),
        NSErrorKey(domain: NSCocoaErrorDomain, code: 261): (
            .commandFailed,
            "The file could not be decoded with the requested text encoding."
        ),
        NSErrorKey(domain: NSURLErrorDomain, code: NSURLErrorTimedOut): (
            .commandFailed, "The request timed out."
        ),
        NSErrorKey(domain: NSURLErrorDomain, code: NSURLErrorCannotFindHost): (
            .commandFailed, "The server could not be reached."
        ),
        NSErrorKey(domain: NSURLErrorDomain, code: NSURLErrorCannotConnectToHost): (
            .commandFailed, "The server could not be reached."
        ),
        NSErrorKey(domain: NSURLErrorDomain, code: NSURLErrorNetworkConnectionLost): (
            .commandFailed, "The server could not be reached."
        ),
        NSErrorKey(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet): (
            .commandFailed, "The server could not be reached."
        ),
    ]

    private static func classifyNSError(_ nsError: NSError) -> (code: ToolErrorCode, message: String) {
        if let mapped = knownNSErrors[NSErrorKey(domain: nsError.domain, code: nsError.code)] {
            return mapped
        }
        return (
            .commandFailed,
            "The tool failed with an unclassified system error (\(nsError.domain) \(nsError.code))."
        )
    }

    /// Formats a `DecodingError.Context` with bracketed array indices and dotted keys:
    /// `"<debugDescription> (at `roles[0].name`)"`, or bare `debugDescription` when empty.
    static func formatDecodingContext(_ context: DecodingError.Context) -> String {
        guard !context.codingPath.isEmpty else { return context.debugDescription }
        var path = ""
        for key in context.codingPath {
            if let index = key.intValue {
                path += "[\(index)]"
            } else if path.isEmpty {
                path += key.stringValue
            } else {
                path += ".\(key.stringValue)"
            }
        }
        return "\(context.debugDescription) (at `\(path)`)"
    }

    /// `DecodingError` in the model's terms: which key or type, not Foundation's
    /// localized "The data couldn't be read because it isn't in the correct format."
    ///
    /// `codingPath` is included because it is the only part that says WHERE, and it is
    /// derived from the document being decoded rather than from the filesystem — so
    /// unlike `localizedDescription` it cannot carry a path outside the sandbox.
    private static func describe(_ error: DecodingError) -> String {
        func path(_ context: DecodingError.Context) -> String {
            let keys = context.codingPath.map(\.stringValue)
            return keys.isEmpty ? "the top level" : keys.joined(separator: ".")
        }
        switch error {
        case .keyNotFound(let key, let context):
            return "Malformed JSON: required key '\(key.stringValue)' is missing at \(path(context))."
        case .typeMismatch(let type, let context):
            return "Malformed JSON: expected \(type) at \(path(context))."
        case .valueNotFound(let type, let context):
            return "Malformed JSON: found null where \(type) was required at \(path(context))."
        case .dataCorrupted(let context):
            return "Malformed JSON at \(path(context))."
        @unknown default:
            return "Malformed JSON."
        }
    }
}
