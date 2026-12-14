import Foundation

// MARK: - Bash Processing

nonisolated extension MemoryTagStore {

    /// Tags `bash` command output. Skips errors (denied commands).
    /// Held-for-approval commands never reach here — the gate awaits the human
    /// in-loop and only the REAL command output is processed.
    func processBash(_ result: ToolExecutionResult) -> TagProcessingResult {
        guard !result.isError else { return .passthrough }

        let tag = nextTag(.shell)
        // Strict alphabetical key order (R4.2.4 / REC.3): content, tag.
        let content = parseJSON(result.outputJSON) != nil
            ? result.outputJSON
            : jsonEscape(result.outputJSON)
        return .tagged(content: "{\"content\":\(content),\"tag\":\"\(tag)\"}", tag: tag)
    }
}
