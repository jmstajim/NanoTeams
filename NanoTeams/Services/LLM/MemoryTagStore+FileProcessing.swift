import Foundation

// MARK: - File Read Processing

nonisolated extension MemoryTagStore {

    /// Both `read_file` and `read_lines` return a `{start_line, end_line, total_lines, content}`
    /// envelope; both are rendered identically. Every read gets a fresh tag —
    /// there is deliberately no "unchanged" detection.
    func processRangedRead(_ result: ToolExecutionResult) -> TagProcessingResult {
        // One parse of the (potentially large) envelope; all keys read off it.
        guard !result.isError,
              let path = extractPath(from: result.argumentsJSON),
              let envelope = parseJSON(result.outputJSON),
              let data = envelope["data"] as? [String: Any],
              let content = data["content"] as? String else {
            return .passthrough
        }

        let startLine = data["start_line"] as? Int ?? 0
        let endLine = data["end_line"] as? Int ?? 0
        let totalLines = data["total_lines"] as? Int
        let nextStartLine = data["next_start_line"] as? Int
        let isTruncated = (envelope["meta"] as? [String: Any])?["truncated"] as? Bool == true

        let tag = nextTag(.read)
        // Strict alphabetical key order (R4.2.4 / REC.3):
        // content, lines, next_start_line?, path, tag, total_lines?, truncated?, warnings?
        var members: [String] = [
            "\"content\":\(jsonEscape(content))",
            "\"lines\":\"\(startLine)-\(endLine)\"",
        ]
        if let nextStartLine {
            members.append("\"next_start_line\":\(nextStartLine)")
        }
        members.append("\"path\":\(jsonEscape(path))")
        members.append("\"tag\":\"\(tag)\"")
        if let totalLines {
            members.append("\"total_lines\":\(totalLines)")
        }
        if isTruncated {
            members.append("\"truncated\":true")
        }
        let taggedContent = "{" + members.joined(separator: ",")
            + warningsMember(of: result.outputJSON) + "}"
        return .tagged(content: taggedContent, tag: tag)
    }
}

// MARK: - Edit / Write Processing

nonisolated extension MemoryTagStore {

    /// The tagged envelope is BUILT, not filtered — which is why it has to carry the
    /// handler's disclosures forward explicitly. Every one that is not listed here is
    /// invisible to the model, whatever the handler wrote into the envelope:
    ///
    /// - `replacements_made`: with `replace_all` the model cannot otherwise tell whether
    ///   it changed one line or forty.
    /// - `matched_ignoring_trailing_whitespace`: `EditFileTool` emits this ONLY when the
    ///   fuzzy fallback fired, precisely "so the model knows the file's bytes differed
    ///   from its anchor". Discarding it presents a fuzzy match as a clean success — the
    ///   one outcome the handler went out of its way to disclose.
    /// - `matched_ignoring_indentation`: the same argument, one tolerance further along,
    ///   and STRONGER — this fallback does not merely locate the window, it REWRITES the
    ///   replacement's leading whitespace. A model told nothing here believes the bytes
    ///   it sent are the bytes on disk, and builds its next anchor from that belief.
    /// - `matched_ignoring_interior_whitespace`: the interior-collapse tier keeps the
    ///   FILE's spacing for every line the model merely reproduced, so the model's
    ///   interior padding is NOT what landed — same next-anchor argument as above.
    /// - `meta.warnings`: the only channel naming lines the tool left in the model's own
    ///   indentation rather than the file's, so a partly-rewritten replacement is not
    ///   presented as wholly rewritten.
    ///
    /// The last two were added to `EditFileTool` and not to this list, which is the
    /// failure this doc comment already describes happening a third and fourth time. If
    /// you add a disclosure to the handler, add it here in the same edit — the envelope
    /// test in `EditFileInsertionReindentTests` passes either way, because it reads the
    /// handler's output and never reaches the wire.
    ///
    /// **`start_line` / `end_line` are the one deliberate omission.** They are not a
    /// disclosure about what the tool DID to the model's replacement — the four flags above
    /// all exist because the bytes on disk differ from the bytes the model sent, which
    /// changes the next anchor it builds. A line number changes nothing the model does:
    /// `edit_file` is anchored by text, not by position, so the number cannot be passed
    /// back to it, and `read_lines` gets its own numbers from its own envelope. Forwarding
    /// it would buy nothing and cost context on every edit, permanently — the cheapest
    /// thing to spend a stock ~4096-token Ollama window on is nothing. They exist for the
    /// activity-feed card and the exported conversation log, where a HUMAN is deciding
    /// where to look. If a future change makes the model act on positions, this is the line
    /// to revisit; until then the omission is the decision, not an oversight.
    func processEdit(_ result: ToolExecutionResult) -> TagProcessingResult {
        guard let path = extractPath(from: result.argumentsJSON),
              !result.isError else {
            return .passthrough
        }

        let tag = nextTag(.edit)
        let envelope = parseJSON(result.outputJSON)
        let data = envelope?["data"] as? [String: Any]
        // Strict alphabetical key order (R4.2.4 / REC.3):
        // matched_ignoring_indentation?, matched_ignoring_interior_whitespace?,
        // matched_ignoring_trailing_whitespace?, path, replacements_made?, status, tag, warnings?
        var members: [String] = []
        if data?["matched_ignoring_indentation"] as? Bool == true {
            members.append("\"matched_ignoring_indentation\":true")
        }
        if data?["matched_ignoring_interior_whitespace"] as? Bool == true {
            members.append("\"matched_ignoring_interior_whitespace\":true")
        }
        if data?["matched_ignoring_trailing_whitespace"] as? Bool == true {
            members.append("\"matched_ignoring_trailing_whitespace\":true")
        }
        members.append("\"path\":\(jsonEscape(path))")
        if let replacements = data?["replacements_made"] as? Int {
            members.append("\"replacements_made\":\(replacements)")
        }
        members.append("\"status\":\"success\"")
        members.append("\"tag\":\"\(tag)\"")
        let taggedContent = "{" + members.joined(separator: ",")
            + warningsMember(of: result.outputJSON) + "}"
        return .tagged(content: taggedContent, tag: tag)
    }

    func processWrite(_ result: ToolExecutionResult) -> TagProcessingResult {
        // For write_file the ARGUMENTS carry the entire file body — parse them
        // once and read both keys, instead of one parse per key.
        guard !result.isError,
              let args = parseJSON(result.argumentsJSON),
              let rawPath = args["path"] as? String else {
            return .passthrough
        }

        let path = canonicalizePath(rawPath)
        let newContent = args["content"] as? String ?? ""
        // The line model the read tools number by (`TextLines`): a final newline ends the last
        // line. Counted, not split — a split allocates one String per line just to produce this
        // integer. Until 2026-11-30 this was "LF bytes plus one", which answered `"lines":4`
        // for a three-line file and sent a model to "fix" a file that was right.
        let lines = TextLines.count(newContent)

        let tag = nextTag(.write)
        // Strict alphabetical key order (R4.2.4 / REC.3): lines, path, status, tag, warnings?
        let taggedContent = "{\"lines\":\(lines),\"path\":\(jsonEscape(path)),\"status\":\"success\",\"tag\":\"\(tag)\""
            + warningsMember(of: result.outputJSON) + "}"
        return .tagged(content: taggedContent, tag: tag)
    }
}
