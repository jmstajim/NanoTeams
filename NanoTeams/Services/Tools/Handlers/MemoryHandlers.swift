import Foundation

private typealias TN = ToolNames
private typealias JS = JSONSchema

// MARK: - update_scratchpad

nonisolated struct UpdateScratchpadTool: ToolHandler {
    static let name = TN.updateScratchpad
    static let schema = ToolSchema(
        name: TN.updateScratchpad,
        description: "Write full updated content for persistent memory or working scratchpad.",
        parameters: JS.object(
            properties: [
                "content": JS.string(
                    "Complete updated markdown (replaces the stored note); merge and keep prior entries you intend to preserve."
                ),
            ],
            required: ["content"]
        )
    )
    static let category: ToolCategory = .memory
    static let undeclaredArguments = ToolArgumentVocabulary.aliases(
        ToolArgumentVocabulary.bodyAlternatives, of: "content")

    static func makeInstance(dependencies: ToolHandlerDependencies) -> Self {
        Self()
    }

    func handle(context _: ToolExecutionContext, args: [String: Any]) async -> ToolExecutionResult {
        await ToolErrorHandler.execute(toolName: Self.name, args: args) {
            // Its other spellings arrive renamed (`undeclaredArguments`); prose that was not
            // JSON is recovered by `requiredString` itself.
            let content = try requiredString(args, "content")

            return makeSuccessResult(
                toolName: Self.name,
                args: args,
                data: ScratchpadUpdateData(
                    updated: true,
                    contentLength: content.count
                )
            )
        }
    }
}

nonisolated private struct ScratchpadUpdateData: Codable {
    var updated: Bool
    var contentLength: Int

    enum CodingKeys: String, CodingKey {
        case updated
        case contentLength = "content_length"
    }
}
