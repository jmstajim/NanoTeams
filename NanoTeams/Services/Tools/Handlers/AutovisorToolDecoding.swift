import Foundation

/// Failure of `AutovisorToolDecoding.decode`, carrying the ready-to-return `ToolExecutionResult`
/// (with `INVALID_ARGS` envelope in `outputJSON`).
nonisolated struct AutovisorDecodeFailure: Error, Hashable, Sendable {
    let result: ToolExecutionResult

    var outputJSON: String { result.outputJSON }
    var isError: Bool { result.isError }
}

/// Single argument decoding and schema-type validation boundary for Autovisor tools across
/// both surfaces (`.inApp` and `.externalMCP`).
nonisolated enum AutovisorToolDecoding {

    /// The schema a shared Autovisor tool is decoded and type-checked against. The same on both
    /// surfaces since 2026-11-13: `answer_task_question` lost its in-app variant on 2026-11-09 and
    /// `set_work_folder_context` was the last tool absent from `.externalMCP`. What still differs
    /// between the surfaces is decided where the call is decoded (`decode(tool:args:surface:)`)
    /// or by the hosted handler, never by which schema applies.
    private static let schemaByToolName: [String: ToolSchema] = [
        ToolNames.listTasks: ListTasksTool.schema,
        ToolNames.taskStatus: TaskStatusTool.schema,
        ToolNames.createManagedTask: CreateManagedTaskTool.schema,
        ToolNames.controlTask: ControlTaskTool.schema,
        ToolNames.manageRole: ManageRoleTool.schema,
        ToolNames.answerTaskQuestion: AnswerTaskQuestionTool.schema,
        ToolNames.messageTask: MessageTaskTool.schema,
        ToolNames.scheduleTask: ScheduleTaskTool.schema,
        ToolNames.setWorkFolderContext: SetWorkFolderContextTool.schema,
        ToolNames.waitForEvents: WaitForEventsTool.schema,
    ]

    static func schema(for tool: String) -> ToolSchema? {
        schemaByToolName[tool]
    }

    static func decode(
        tool: String,
        rawArgs: String,
        surface: AutovisorSurface = .inApp
    ) -> Result<AutovisorCommand, AutovisorDecodeFailure> {
        let args: [String: Any]
        do {
            args = try ToolRuntime.dispatchedArguments(rawArgs, toolName: tool)
        } catch {
            return .failure(AutovisorDecodeFailure(
                result: ToolErrorHandler.envelope(for: error, toolName: tool, args: [:])
            ))
        }
        return decode(tool: tool, args: args, surface: surface, checkSchemaTypes: true)
    }

    private static func invalidArgsFailure(tool: String, args: [String: Any], message: String) -> AutovisorDecodeFailure {
        AutovisorDecodeFailure(
            result: makeErrorResult(toolName: tool, args: args, code: .invalidArgs, message: message))
    }

    private static func deriveTaskTitle(args: [String: Any], brief: String) -> String {
        if let explicit = (args["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !explicit.isEmpty {
            return explicit
        }
        let firstLine = brief.components(separatedBy: .newlines)[0]
        let truncated = firstLine.prefix(30)
        return truncated.count < firstLine.count ? String(truncated) + "…" : String(truncated)
    }

    private static func decodeTimeoutSeconds(args: [String: Any], surface: AutovisorSurface) -> Int? {
        guard surface == .externalMCP else { return optionalInt(args, "timeout_seconds") }
        guard let raw = args["timeout_seconds"], !(raw is NSNull) else { return nil }
        if let intValue = raw as? Int { return intValue }
        if raw is Double || raw is Float { return nil }
        guard let string = raw as? String else { return nil }
        return Int(string.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private static func decodeControlTask(
        tool: String, args: [String: Any], surface: AutovisorSurface
    ) throws -> Result<AutovisorCommand, AutovisorDecodeFailure> {
        let taskID = try requiredInt(args, "task_id")
        let timeoutSeconds = decodeTimeoutSeconds(args: args, surface: surface)
        let rawTimeout = timeoutSeconds == nil ? args["timeout_seconds"] : nil
        switch ControlVerb.parse(
            action: extractString(args, "action") ?? "",
            arg: extractString(args, "arg"),
            timeoutSeconds: timeoutSeconds,
            rawTimeout: rawTimeout,
            surface: surface
        ) {
        case .failure(let error):
            return .failure(invalidArgsFailure(tool: tool, args: args, message: error.message))
        case .success(let verb):
            return .success(.controlTask(taskID: taskID, verb: verb))
        }
    }

    private static func decodeManageRole(
        tool: String, args: [String: Any]
    ) throws -> Result<AutovisorCommand, AutovisorDecodeFailure> {
        let taskID = try requiredInt(args, "task_id")
        let roleID = try requiredNonEmptyString(args, "role_id").trimmingCharacters(in: .whitespacesAndNewlines)
        switch RoleVerb.parse(action: extractString(args, "action") ?? "", comment: extractString(args, "comment")) {
        case .failure(let error):
            return .failure(invalidArgsFailure(tool: tool, args: args, message: error.message))
        case .success(let verb):
            return .success(.manageRole(taskID: taskID, roleID: roleID, verb: verb))
        }
    }

    private static func decodeCommand(
        tool: String, args: [String: Any], surface: AutovisorSurface
    ) throws -> Result<AutovisorCommand, AutovisorDecodeFailure> {
        switch tool {
        case ToolNames.listTasks:
            return .success(.listTasks)
        case ToolNames.taskStatus:
            return .success(.taskStatus(taskID: try requiredInt(args, "task_id")))
        case ToolNames.createManagedTask:
            let brief = try requiredNonEmptyString(args, "brief").trimmingCharacters(in: .whitespacesAndNewlines)
            return .success(.createManagedTask(
                title: deriveTaskTitle(args: args, brief: brief),
                brief: brief,
                teamID: extractString(args, "team_id")))
        case ToolNames.controlTask:
            return try decodeControlTask(tool: tool, args: args, surface: surface)
        case ToolNames.manageRole:
            return try decodeManageRole(tool: tool, args: args)
        default:
            return try decodeSecondaryCommand(tool: tool, args: args)
        }
    }

    private static func decodeSecondaryCommand(
        tool: String, args: [String: Any]
    ) throws -> Result<AutovisorCommand, AutovisorDecodeFailure> {
        switch tool {
        case ToolNames.answerTaskQuestion:
            let taskID = try requiredInt(args, "task_id")
            let answer = try requiredNonEmptyString(args, "answer").trimmingCharacters(in: .whitespacesAndNewlines)
            return .success(.answerTaskQuestion(taskID: taskID, answer: answer, roleID: extractString(args, "role_id")))
        case ToolNames.messageTask:
            let taskID = try requiredInt(args, "task_id")
            let message = try requiredNonEmptyString(args, "message").trimmingCharacters(in: .whitespacesAndNewlines)
            return .success(.messageTask(taskID: taskID, text: message, roleID: extractString(args, "role_id")))
        case ToolNames.scheduleTask:
            let taskID = try requiredInt(args, "task_id")
            let minutes = try requiredInt(args, "interval_minutes")
            guard minutes >= 0 else {
                throw ToolArgumentError.invalidValue(
                    key: "interval_minutes",
                    detail: "must be >= 0 minutes; pass 0 to clear the interval.")
            }
            return .success(.scheduleTask(taskID: taskID, intervalMinutes: minutes))
        case ToolNames.setWorkFolderContext:
            let content = try requiredString(args, "content")
            guard !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw ToolArgumentError.invalidValue(key: "content", detail: Self.emptyContextDetail)
            }
            return .success(.setWorkFolderContext(content: content))
        case ToolNames.waitForEvents:
            return .success(.waitForEvents)
        default:
            assertionFailure("AutovisorToolDecoding: '\(tool)' has a schema but no decode case")
            return .failure(notOnThisSurface(tool: tool, args: args))
        }
    }

    static func decode(
        tool: String,
        args: [String: Any],
        surface: AutovisorSurface = .inApp,
        checkSchemaTypes: Bool = true
    ) -> Result<AutovisorCommand, AutovisorDecodeFailure> {
        guard let toolSchema = schema(for: tool) else {
            return .failure(notOnThisSurface(tool: tool, args: args))
        }
        if checkSchemaTypes {
            let violations = argumentTypeViolations(args: args, schema: toolSchema.parameters)
            if !violations.isEmpty {
                return .failure(invalidArgsFailure(
                    tool: tool, args: args,
                    message: violations.joined(separator: " ") + " Fix the value, or omit the argument."))
            }
        }
        do {
            return try decodeCommand(tool: tool, args: args, surface: surface)
        } catch {
            return .failure(AutovisorDecodeFailure(
                result: ToolErrorHandler.envelope(for: error, toolName: tool, args: args)))
        }
    }

    /// What an empty `set_work_folder_context` is told, after "Argument 'content' ". Shared by
    /// both surfaces since 2026-11-13: the built-in manager and an external agent replace the
    /// same text, and only the person may clear it.
    /// runtime-prompt
    static let emptyContextDetail = "must not be empty — it replaces the whole work-folder context."

    /// The refusal of a tool this surface does not decode — one builder for the schema guard and
    /// the switch's default, so the two can never answer the same name differently.
    private static func notOnThisSurface(tool: String, args: [String: Any]) -> AutovisorDecodeFailure {
        AutovisorDecodeFailure(
            result: makeErrorResult(
                toolName: tool,
                args: args,
                code: .invalidArgs,
                message: "Tool '\(tool)' is not available on this surface. Check the tool list and retry."
            )
        )
    }

    static func decodeToToolResult(
        tool: String,
        args: [String: Any],
        surface: AutovisorSurface = .inApp
    ) -> ToolExecutionResult {
        switch decode(tool: tool, args: args, surface: surface, checkSchemaTypes: false) {
        case .success(let command):
            return ToolExecutionResult(
                toolName: tool,
                argumentsJSON: encodeArgsToJSON(args),
                outputJSON: makeSuccessEnvelope(data: ["status": "pending"]),
                isError: false,
                signal: command.toolSignal
            )
        case .failure(let failure):
            return failure.result
        }
    }
}
