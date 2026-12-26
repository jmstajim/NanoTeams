import Foundation

/// Scanning ONE candidate file: read its bytes (or extract its text), decide whether they are
/// searchable, then run the byte/ICU matcher over every line.
///
/// Split out of `SearchExecutor.run` because it is a distinct reason to change — the matching
/// rules move with `LineScanner`, not with the directory walk. The two parameters are the shape
/// that made the split possible: `SearchScanPlan` is everything read-only the scan needs, and
/// `SearchScanResults` is everything it accumulates. They used to be ~10 separate locals
/// captured implicitly by a nested function.
nonisolated extension SearchExecutor {

    /// Appends every match in `url` to `results`, honouring the per-query cap and the page
    /// budget. Failures (unreadable document, binary, I/O, oversize, cancellation) are routed to
    /// the matching channel on `results` rather than collapsed into one "no matches".
    private struct LineMatchResult {
        let found: Bool
        let regexRange: NSRange?
        let asciiByteOffset: Int?
    }

    private static func loadDocumentContent(
        at url: URL, extensionName: String, relativePath: String, plan: SearchScanPlan,
        into results: inout SearchScanResults
    ) -> Data? {
        guard let real = try? VerifiedFile.verifiedRealURL(url, resolver: plan.resolver) else {
            results.skipped.append(SkippedFile(
                path: relativePath, reason: "symlink points outside the work folder"))
            return nil
        }
        guard let outcome = DocumentTextExtractor.extract(from: real) else {
            results.skipped.append(SkippedFile(
                path: relativePath,
                reason: "document extractor could not open file as .\(extensionName)"
            ))
            return nil
        }
        guard case .text(let extracted, let warnings) = outcome else {
            if let reason = outcome.omissionReason {
                results.skipped.append(SkippedFile(path: relativePath, reason: reason))
            }
            return nil
        }
        results.noteWarnings(warnings)
        return Data(extracted.utf8)
    }

    private static func loadSearchableContent(
        at url: URL, relativePath: String, plan: SearchScanPlan,
        into results: inout SearchScanResults
    ) -> Data? {
        let extensionName = url.pathExtension.lowercased()
        if DocumentTextExtractor.isSupported(extension: extensionName) {
            return loadDocumentContent(
                at: url, extensionName: extensionName, relativePath: relativePath,
                plan: plan, into: &results)
        }
        switch readUTF8Streaming(url: url, resolver: plan.resolver) {
        case .text(let utf8):
            return utf8
        case .binary:
            results.skippedBinaryCount += 1
            return nil
        case .ioError(let reason):
            results.skipped.append(SkippedFile(path: relativePath, reason: reason))
            return nil
        case .cancelled:
            return nil
        case .tooLarge:
            results.skipped.append(SkippedFile(
                path: relativePath,
                reason: "over the \(maxSearchableFileBytes)-byte search limit"
            ))
            return nil
        }
    }

    private static func computePrefilterFlags(
        base: UnsafePointer<UInt8>, byteCount: Int, plan: SearchScanPlan
    ) -> [Bool] {
        var ruledOut = [Bool](repeating: false, count: plan.needles.count)
        for (queryIndex, needle) in plan.needles.enumerated() where plan.regexes[queryIndex] == nil {
            guard needle.isASCII, !needle.isEmpty else { continue }
            if plan.caseSensitive {
                let present = needle.rawBytes.withUnsafeBufferPointer { buffer in
                    LineScanner.asciiContainsExact(
                        haystack: base, count: byteCount,
                        needle: buffer.baseAddress!, needleCount: buffer.count)
                }
                if !present { ruledOut[queryIndex] = true }
            } else if plan.asciiFoldMatchesLocale {
                let present = needle.foldedBytes.withUnsafeBufferPointer { buffer in
                    LineScanner.asciiContains(
                        haystack: base, count: byteCount,
                        needle: buffer.baseAddress!, needleCount: buffer.count)
                }
                if !present { ruledOut[queryIndex] = true }
            }
        }
        return ruledOut
    }

    private static func matchASCIIBytes(
        lineStart: UnsafePointer<UInt8>,
        lineLength: Int,
        needleBytes: [UInt8],
        exact: Bool
    ) -> LineMatchResult {
        let offset = needleBytes.withUnsafeBufferPointer { buffer in
            exact
                ? LineScanner.asciiFirstMatchOffsetExact(
                    haystack: lineStart, count: lineLength,
                    needle: buffer.baseAddress!, needleCount: buffer.count)
                : LineScanner.asciiFirstMatchOffset(
                    haystack: lineStart, count: lineLength,
                    needle: buffer.baseAddress!, needleCount: buffer.count)
        }
        return LineMatchResult(found: offset != nil, regexRange: nil, asciiByteOffset: offset)
    }

    private static func matchQueryOnLine(
        queryIndex: Int,
        needle: LineScanner.CompiledNeedle,
        lineStart: UnsafePointer<UInt8>,
        lineLength: Int,
        lineByteAuthoritative: Bool,
        plan: SearchScanPlan,
        decodeLine: () -> String,
        cachedLine: inout String?,
        into results: inout SearchScanResults
    ) -> LineMatchResult {
        if let regex = plan.regexes[queryIndex] {
            let line = cachedLine ?? decodeLine()
            cachedLine = line
            let range = NSRange(line.startIndex..., in: line)
            let hit = regex.firstMatch(in: line, options: [], range: range)
            return LineMatchResult(found: hit != nil, regexRange: hit?.range, asciiByteOffset: nil)
        }
        if needle.isEmpty {
            return LineMatchResult(found: false, regexRange: nil, asciiByteOffset: nil)
        }
        if needle.isASCII, lineByteAuthoritative, plan.caseSensitive || plan.asciiFoldMatchesLocale {
            return matchASCIIBytes(
                lineStart: lineStart,
                lineLength: lineLength,
                needleBytes: plan.caseSensitive ? needle.rawBytes : needle.foldedBytes,
                exact: plan.caseSensitive)
        }
        let line = cachedLine ?? decodeLine()
        cachedLine = line
        results.stats.icuComparisons += 1
        let found = plan.caseSensitive
            ? line.contains(needle.original)
            : line.localizedCaseInsensitiveContains(needle.original)
        return LineMatchResult(found: found, regexRange: nil, asciiByteOffset: nil)
    }

    private static func makeContextLines(
        range: Range<Int>,
        decodeLine: (Int) -> String,
        into results: inout SearchScanResults
    ) -> [LineRef] {
        guard !range.isEmpty else { return [] }
        return range.map { lineNumber in
            let excerpt = excerptLine(decodeLine(lineNumber), matchRange: nil)
            if excerpt.wasExcerpted { results.noteWarnings([longLineExcerptWarning]) }
            return LineRef(line: lineNumber + 1, text: excerpt.text)
        }
    }

    private static func formatMatchText(
        rawLine: String,
        needle: LineScanner.CompiledNeedle,
        match: LineMatchResult,
        caseSensitive: Bool,
        into results: inout SearchScanResults
    ) -> String {
        guard rawLine.utf8.count > ToolConstants.searchMaxLineChars else { return rawLine }
        let matchRange = resolveMatchRange(
            in: rawLine, needle: needle, match: match, caseSensitive: caseSensitive)
        let excerpt = excerptLine(rawLine, matchRange: matchRange)
        if excerpt.wasExcerpted { results.noteWarnings([longLineExcerptWarning]) }
        return excerpt.text
    }

    private static func resolveMatchRange(
        in rawLine: String,
        needle: LineScanner.CompiledNeedle,
        match: LineMatchResult,
        caseSensitive: Bool
    ) -> Range<String.Index>? {
        if let nsRange = match.regexRange {
            return Range(nsRange, in: rawLine)
        }
        if let byteOffset = match.asciiByteOffset {
            let start = rawLine.utf8.index(rawLine.utf8.startIndex, offsetBy: byteOffset)
            let end = rawLine.utf8.index(start, offsetBy: needle.original.utf8.count)
            return start..<end
        }
        if caseSensitive {
            return rawLine.range(of: needle.original)
        }
        return rawLine.range(of: needle.original, options: [.caseInsensitive], locale: .current)
    }

    private static func canAcceptQueryMatch(
        queryIndex: Int, plan: SearchScanPlan, into results: inout SearchScanResults
    ) -> Bool {
        guard !plan.countOnly else { return true }
        guard results.perQueryMatches[queryIndex].count < plan.collectBudget else {
            results.perQueryBucketSaturated = true
            return false
        }
        return true
    }

    private static func scanBufferRow(
        rowIndex: Int,
        base: UnsafePointer<UInt8>,
        lineIndex: LineScanner.LineIndex,
        relativePath: String,
        plan: SearchScanPlan,
        prefilterRuledOut: [Bool],
        fileMatchCount: inout Int,
        into results: inout SearchScanResults
    ) {
        @inline(__always)
        func decodeLine(_ index: Int) -> String {
            let start = Int(lineIndex.starts[index])
            let end = Int(lineIndex.ends[index])
            return String(decoding: UnsafeBufferPointer(start: base + start, count: end - start), as: UTF8.self)
        }
        var lineString: String?
        let lineByteAuthoritative = lineIndex.byteAuthoritative[rowIndex]
        let lineStart = base + Int(lineIndex.starts[rowIndex])
        let lineLength = Int(lineIndex.ends[rowIndex] - lineIndex.starts[rowIndex])
        for (queryIndex, needle) in plan.needles.enumerated() {
            guard canAcceptQueryMatch(queryIndex: queryIndex, plan: plan, into: &results) else { continue }
            if lineByteAuthoritative, prefilterRuledOut[queryIndex] { continue }
            let match = matchQueryOnLine(
                queryIndex: queryIndex, needle: needle, lineStart: lineStart, lineLength: lineLength,
                lineByteAuthoritative: lineByteAuthoritative, plan: plan,
                decodeLine: { decodeLine(rowIndex) }, cachedLine: &lineString, into: &results)
            guard match.found else { continue }
            if plan.countOnly {
                fileMatchCount += 1
                return
            }
            let contextBefore = plan.contextBefore > 0
                ? makeContextLines(range: max(0, rowIndex - plan.contextBefore)..<rowIndex, decodeLine: decodeLine, into: &results)
                : nil
            let contextAfter = plan.contextAfter > 0
                ? makeContextLines(range: (rowIndex + 1)..<min(lineIndex.count, rowIndex + plan.contextAfter + 1), decodeLine: decodeLine, into: &results)
                : nil
            let matchText = formatMatchText(
                rawLine: lineString ?? decodeLine(rowIndex), needle: needle,
                match: match, caseSensitive: plan.caseSensitive, into: &results)
            results.perQueryMatches[queryIndex].append(SearchMatch(
                path: relativePath, line: rowIndex + 1, text: matchText,
                context_before: contextBefore, context_after: contextAfter))
            results.totalMatchCount += 1
            return
        }
    }

    static func scanFile(
        at url: URL,
        relativePath: String,
        plan: SearchScanPlan,
        into results: inout SearchScanResults
    ) {
        guard !results.budgetExhausted(plan), !Task.isCancelled else { return }
        guard let content = loadSearchableContent(
            at: url, relativePath: relativePath, plan: plan, into: &results)
        else { return }
        var isBinaryByEncoding = false
        content.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let buffer = raw.bindMemory(to: UInt8.self)
            guard let base = buffer.baseAddress, !buffer.isEmpty else { return }
            let lineIndex = LineScanner.buildIndex(base, count: buffer.count)
            guard lineIndex.isValidUTF8 else {
                isBinaryByEncoding = true
                return
            }
            results.stats.filesRead += 1
            results.stats.bytesScanned += buffer.count
            results.stats.linesScanned += lineIndex.count
            let prefilterRuledOut = computePrefilterFlags(base: base, byteCount: buffer.count, plan: plan)
            if lineIndex.fileIsByteAuthoritative, prefilterRuledOut.allSatisfy({ $0 }) {
                results.stats.filesPrefiltered += 1
                results.stats.linesScanned -= lineIndex.count
                return
            }
            var fileMatchCount = 0
            for rowIndex in 0..<lineIndex.count where !results.budgetExhausted(plan) {
                scanBufferRow(
                    rowIndex: rowIndex, base: base, lineIndex: lineIndex,
                    relativePath: relativePath, plan: plan,
                    prefilterRuledOut: prefilterRuledOut,
                    fileMatchCount: &fileMatchCount, into: &results)
            }
            if plan.countOnly, fileMatchCount > 0 {
                results.fileCounts.append(SearchFileCount(path: relativePath, count: fileMatchCount))
                results.totalMatchCount += fileMatchCount
            }
        }
        if isBinaryByEncoding { results.skippedBinaryCount += 1 }
    }

    /// Deduplicated warning emitted in `meta.warnings` whenever a match or context line exceeds
    /// `ToolConstants.searchMaxLineChars` and is excerpted.
    static let longLineExcerptWarning =
        "long matching line(s) excerpted to \(ToolConstants.searchMaxLineChars) chars"

    /// Excerpts a line exceeding `maxChars` characters, centered on `matchRange` when provided,
    /// using `…` markers on truncated sides. Fast-paths normal lines via UTF-8 byte length.
    static func excerptLine(
        _ line: String,
        matchRange: Range<String.Index>?,
        maxChars: Int = ToolConstants.searchMaxLineChars
    ) -> (text: String, wasExcerpted: Bool) {
        guard maxChars >= 3, line.utf8.count > maxChars else { return (line, false) }
        guard let limitIndex = line.index(line.startIndex, offsetBy: maxChars, limitedBy: line.endIndex),
              limitIndex < line.endIndex else { return (line, false) }
        guard let matchRange else {
            let end = line.index(line.startIndex, offsetBy: maxChars - 1)
            return (String(line[..<end]) + "…", true)
        }
        let window = centeredExcerptWindow(in: line, matchRange: matchRange, budget: maxChars - 2)
        let leading = window.lowerBound > line.startIndex ? "…" : ""
        let trailing = window.upperBound < line.endIndex ? "…" : ""
        return (leading + line[window] + trailing, true)
    }

    private static func centeredExcerptWindow(
        in line: String, matchRange: Range<String.Index>, budget: Int
    ) -> Range<String.Index> {
        var matchLength = 0
        var clampedMatchEnd = matchRange.lowerBound
        while clampedMatchEnd < matchRange.upperBound && matchLength < budget {
            clampedMatchEnd = line.index(after: clampedMatchEnd)
            matchLength += 1
        }
        let remaining = budget - matchLength
        let desiredBefore = remaining / 2
        let (start, actualBefore) = stepIndex(
            in: line, from: matchRange.lowerBound, steps: desiredBefore, direction: .backward)
        let afterLimit = (remaining - desiredBefore) + (desiredBefore - actualBefore)
        let (end, actualAfter) = stepIndex(
            in: line, from: clampedMatchEnd, steps: afterLimit, direction: .forward)
        let (finalStart, _) = stepIndex(
            in: line, from: start, steps: afterLimit - actualAfter, direction: .backward)
        return finalStart..<end
    }

    private enum StepDirection {
        case backward
        case forward
    }

    private static func stepIndex(
        in line: String, from index: String.Index, steps: Int, direction: StepDirection
    ) -> (index: String.Index, moved: Int) {
        var current = index
        var moved = 0
        while moved < steps {
            switch direction {
            case .backward:
                guard current > line.startIndex else { return (current, moved) }
                current = line.index(before: current)
            case .forward:
                guard current < line.endIndex else { return (current, moved) }
                current = line.index(after: current)
            }
            moved += 1
        }
        return (current, moved)
    }
}
