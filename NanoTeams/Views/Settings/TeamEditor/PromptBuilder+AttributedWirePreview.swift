import AppKit
import Foundation

// MARK: - Attributed Wire Preview

/// View-layer extension keeping `Colors` and `PlaceholderAttachment` references out of
/// `Services/LLM/PromptBuilder+WirePreview.swift`.
nonisolated extension PromptBuilder {

    /// Same payload as `buildWirePromptPreview`, but rendered as an
    /// `NSAttributedString` with category-colored runs for resolved placeholders.
    /// The trailing global-context separator and Harmony tool-schema block are
    /// emitted as plain monospaced runs.
    ///
    /// No `PlaceholderAttachment` chips materialize — every placeholder is
    /// resolved (synthetic preview values for runtime-only slots like
    /// `meetingTopic`), so the body matches the plain string verbatim.
    static func buildWirePromptPreviewAttributed(
        kind: WirePromptKind,
        inputs: WirePreviewInputs
    ) throws(WirePreviewError) -> NSAttributedString {
        try guardRenderable(team: inputs.team)

        let tools = resolveWirePreviewTools(kind: kind, inputs: inputs)
        let (template, definitions) = wirePreviewTemplateAndDefs(kind: kind, team: inputs.team)
        let values = wirePreviewValues(kind: kind, inputs: inputs)

        let body = PlaceholderParser.attributedString(
            from: template,
            placeholders: definitions,
            resolvedValues: values
        )
        let result = NSMutableAttributedString(attributedString: body)
        // Mirror plain-path `TemplateResolver.resolveSystemPrompt` ordering:
        // strip orphan `Team purpose:` labels BEFORE collapsing blank lines so
        // the removed line's neighbouring newlines collapse correctly.
        stripOrphanInlineLabelsInAttributed(result)
        collapseAttributedBlankLines(result)
        // Mirror plain-path orphan-header strip so the attributed and plain
        // renderers stay byte-equivalent when chips resolve to empty values.
        stripOrphanHeadersInAttributed(result)
        trimAttributedLeadingTrailingWhitespace(result)

        let monoFont = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        let plainAttrs: [NSAttributedString.Key: Any] = [
            .font: monoFont,
            .foregroundColor: Colors.nsTextPrimary,
        ]

        // The chip-less fallback sections (`## Skills`, `## Global guidance`) — the runtime's
        // own list and block (`TemplateResolver.chipLessFallbackSections` / `sectionsBlock`),
        // spliced where the runtime splices them: before a trailing `## Final reminder`.
        let bodyTrimmed = result.string.trimmingCharacters(in: .whitespacesAndNewlines)
        if !bodyTrimmed.isEmpty,
           let sections = TemplateResolver.sectionsBlock(TemplateResolver.chipLessFallbackSections(
               template: template, globalContext: inputs.globalContext,
               roleSkills: values["roleSkills"] ?? ""))
        {
            splicing(
                NSAttributedString(string: sections, attributes: plainAttrs),
                into: result, separatorAttributes: plainAttrs)
        }

        // Harmony `## Tool Calling` block is the resolved tools surface — same
        // semantic category as the inline `{toolList}` placeholder ("tools" → orange).
        let templateHasToolCallingChip = result.string.contains(
            NativeLMStudioClient.toolBlockMarker)
        if !tools.isEmpty && !templateHasToolCallingChip {
            let toolsAttrs: [NSAttributedString.Key: Any] = [
                .font: monoFont,
                .foregroundColor: PlaceholderAttachment.color(for: "tools"),
            ]
            splicing(
                NSAttributedString(
                    string: NativeLMStudioClient.buildToolSchemaSection(
                        tools: tools, mode: inputs.toolCallingMode),
                    attributes: toolsAttrs),
                into: result, separatorAttributes: toolsAttrs)
        }

        return result
    }

    // MARK: - Private helpers

    /// Splices `block` into `result` exactly where `TemplateResolver` splices a block into the
    /// plain string: before a trailing `## Final reminder`, else appended after a blank line —
    /// and alone when `result` is empty.
    private static func splicing(
        _ block: NSAttributedString,
        into result: NSMutableAttributedString,
        separatorAttributes: [NSAttributedString.Key: Any]
    ) {
        let text = result.string
        guard !text.isEmpty else {
            result.append(block)
            return
        }
        let blankLine = NSAttributedString(string: "\n\n", attributes: separatorAttributes)
        guard let split = TemplateResolver.finalReminderSplit(in: text) else {
            result.append(blankLine)
            result.append(block)
            return
        }
        let insertion = NSMutableAttributedString(attributedString: blankLine)
        insertion.append(block)
        insertion.append(blankLine)
        // The gap first: it lies AFTER the leading whitespace, so deleting that afterwards
        // leaves the gap's replacement where it was put.
        result.replaceCharacters(in: NSRange(split.head.upperBound..<split.tailStart, in: text), with: insertion)
        result.deleteCharacters(in: NSRange(text.startIndex..<split.head.lowerBound, in: text))
    }

    /// Mirror of `TemplateResolver.stripOrphanHeaders` for `NSMutableAttributedString`.
    private static func stripOrphanHeadersInAttributed(_ attributed: NSMutableAttributedString) {
        let pattern = #"(?m)^##[ \t]+[^\n]*\n[\s]*(?=^##[ \t]|\z)"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else {
            return
        }
        for _ in 0..<8 {
            let nsRange = NSRange(location: 0, length: (attributed.string as NSString).length)
            let matches = regex.matches(in: attributed.string, range: nsRange).reversed()
            guard !matches.isEmpty else { break }
            for match in matches {
                attributed.replaceCharacters(in: match.range, with: "")
            }
        }
        let trailingPattern = #"(?m)^##[ \t]+[^\n]*[\s]*\z"#
        if let trailingRegex = try? NSRegularExpression(pattern: trailingPattern, options: []) {
            let nsRange = NSRange(location: 0, length: (attributed.string as NSString).length)
            let matches = trailingRegex.matches(in: attributed.string, range: nsRange).reversed()
            for match in matches {
                attributed.replaceCharacters(in: match.range, with: "")
            }
        }
    }

    /// Mirror of `TemplateResolver.stripOrphanInlineLabels` for `NSMutableAttributedString`.
    private static func stripOrphanInlineLabelsInAttributed(_ attributed: NSMutableAttributedString) {
        let pattern = #"(?m)^Team purpose:[ \t]*$\n?"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else {
            return
        }
        let nsRange = NSRange(location: 0, length: (attributed.string as NSString).length)
        let matches = regex.matches(in: attributed.string, range: nsRange).reversed()
        for match in matches {
            attributed.replaceCharacters(in: match.range, with: "")
        }
    }

    /// In-place trim of leading/trailing whitespace + newlines.
    private static func trimAttributedLeadingTrailingWhitespace(_ attributed: NSMutableAttributedString) {
        let trimSet = CharacterSet.whitespacesAndNewlines
        let nsText = attributed.string as NSString
        var leading = 0
        while leading < nsText.length,
              let scalar = nsText.substring(with: NSRange(location: leading, length: 1)).unicodeScalars.first,
              trimSet.contains(scalar) {
            leading += 1
        }
        var trailing = nsText.length
        while trailing > leading,
              let scalar = nsText.substring(with: NSRange(location: trailing - 1, length: 1)).unicodeScalars.first,
              trimSet.contains(scalar) {
            trailing -= 1
        }
        // Trailing first so the leading range stays valid.
        if trailing < nsText.length {
            attributed.replaceCharacters(in: NSRange(location: trailing, length: nsText.length - trailing), with: "")
        }
        if leading > 0 {
            attributed.replaceCharacters(in: NSRange(location: 0, length: leading), with: "")
        }
    }

    /// In-place collapse of `\n{3,}` → `\n\n` on the attributed body.
    private static func collapseAttributedBlankLines(_ attributed: NSMutableAttributedString) {
        // `try!` not `try?` — the pattern is a compile-time literal that cannot fail.
        let regex = try! NSRegularExpression(pattern: "\n{3,}")
        let fullRange = NSRange(location: 0, length: (attributed.string as NSString).length)
        let matches = regex.matches(in: attributed.string, range: fullRange).reversed()
        for match in matches {
            attributed.replaceCharacters(in: match.range, with: "\n\n")
        }
    }
}
