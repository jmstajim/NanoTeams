import Foundation

/// Stateless helper that assembles a supervisor answer from text, clips, and file attachments.
///
/// Extracted from `QuickCaptureController.submitAnswer()` so all answer surfaces
/// (QuickCapture, ActivityFeed, Watchtower) can apply the same processing.
enum AnswerTextBuilder {

    struct Result {
        let answer: String
        let failedFiles: [String]
        /// IDs of attachments whose content was successfully embedded inline.
        /// Caller should exclude these from the attachment paths sent to the LLM
        /// to avoid duplicate references.
        let embeddedAttachmentIDs: Set<String>
    }

    /// Per-file outcome of reading + formatting one attachment for inline embedding.
    /// Used by `build(...)` (supervisor answers + goal-attachment embedding) so the
    /// `## Attached File:` format + read/skip/fail rules have a single source of truth.
    enum EmbedOutcome: Equatable {
        case embedded(section: String)
        case skippedBinary
        case failed(fileName: String)
    }

    /// Reads one file and formats it as a `## Attached File: <name>\n<content>`
    /// section, or reports why it couldn't. Image/binary extensions are skipped
    /// (they belong as attachment paths, not inline text). Extraction goes through
    /// `DocumentTextExtractor` (PDF/DOCX/…) with a UTF-8 fallback; a failure message
    /// or unreadable file yields `.failed`.
    static func embedSection(url: URL) -> EmbedOutcome {
        let ext = url.pathExtension.lowercased()
        if VisionConstants.supportedExtensions.contains(ext) {
            return .skippedBinary
        }
        let fileName = url.lastPathComponent
        let content: String
        if let outcome = DocumentTextExtractor.extract(from: url) {
            guard case .text(let extracted, _) = outcome else {
                return .failed(fileName: fileName)
            }
            content = extracted
        } else if let utf8 = try? String(contentsOf: url, encoding: .utf8) {
            // A verbatim read that succeeded is embedded whatever the bytes say. This branch
            // used to run the extraction-failure check over its own result, so a plain text
            // file whose body happened to open with that sentence was reported as failed.
            content = utf8
        } else {
            return .failed(fileName: fileName)
        }
        // FENCED, not re-levelled: this is arbitrary file bytes, and `nestedBody` would
        // rewrite a `# comment` at column 0 in a shell or Python file into `### comment`,
        // corrupting the very content the user attached. `artifactFence` outgrows any
        // backtick run inside, so nothing in the file can close the wrapper early and spill
        // into prompt structure.
        let fence = PromptBuilder.artifactFence(for: content)
        return .embedded(
            section: "## Attached File: \(fileName)\n\(fence)\n\(content)\n\(fence)")
    }

    /// Renders staged clip strings into prompt sections. Skill clips (see
    /// `SkillClip`) become `## Skill: <name>` sections FIRST — a skill is an
    /// instruction for handling the request, closest to the user text — then
    /// plain / `SourceContext`-enriched clips become `## Clipped Text` sections.
    /// The `N of M` numbering counts only non-skill clips.
    ///
    /// Single source of truth for the clip-section format, shared by `build(...)`
    /// (live submits + queue drains) and `NTMSTask.effectiveSupervisorBrief`
    /// (persisted task creation) so the two can never drift.
    ///
    /// `nonisolated` so the `nonisolated NTMSTask` extension can call it.
    nonisolated static func clipSections(from clips: [String]) -> [String] {
        Clip.sections(from: clips)
    }

    /// Builds the full answer string by combining user text, clipped texts, and optionally
    /// embedded file contents.
    ///
    /// Section order: user text → `## Skill:` → `## Clipped Text` → `## Attached File:`
    /// (embedded) → (caller-appended) `## Attached Files` (path list).
    ///
    /// - Parameters:
    ///   - text: The user-typed answer (trimmed).
    ///   - clips: Clipped text snippets (may include `SourceContext` or `SkillClip` headers).
    ///   - attachments: Staged file attachments.
    ///   - embedFiles: When `true`, reads file contents and injects inline.
    static func build(
        text: String,
        clips: [String] = [],
        attachments: [StagedAttachment] = [],
        embedFiles: Bool = false
    ) -> Result {
        var fullAnswer = text
        let sections = clipSections(from: clips)
        if !sections.isEmpty {
            appendSection(sections.joined(separator: "\n\n"), to: &fullAnswer)
        }
        var failedFiles: [String] = []
        var embeddedIDs: Set<String> = []
        if embedFiles && !attachments.isEmpty {
            embedAttachments(
                attachments, into: &fullAnswer, failedFiles: &failedFiles, embeddedIDs: &embeddedIDs)
        }
        return Result(answer: fullAnswer, failedFiles: failedFiles, embeddedAttachmentIDs: embeddedIDs)
    }

    private static func appendSection(_ section: String, to answer: inout String) {
        answer = answer.isEmpty ? section : answer + "\n\n" + section
    }

    private static func embedAttachments(
        _ attachments: [StagedAttachment],
        into answer: inout String,
        failedFiles: inout [String],
        embeddedIDs: inout Set<String>
    ) {
        for attachment in attachments {
            switch embedSection(url: attachment.url) {
            case .skippedBinary:
                continue
            case .failed(let fileName):
                failedFiles.append(fileName)
            case .embedded(let section):
                embeddedIDs.insert(attachment.id)
                appendSection(section, to: &answer)
            }
        }
    }
}
