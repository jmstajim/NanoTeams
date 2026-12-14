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
    static func scanFile(
        at url: URL,
        relativePath: String,
        plan: SearchScanPlan,
        into results: inout SearchScanResults
    ) {
        guard !results.budgetExhausted(plan) else { return }
        // Cancel checkpoint at file boundary. The detached tool batch in
        // `LLMExecutionService.executeToolCalls` cancels this task on pause;
        // a 100-MB project with hundreds of files would otherwise keep
        // grepping for seconds after pause-and-decide.
        if Task.isCancelled { return }

        var content: Data
        let ext = url.pathExtension.lowercased()
        if DocumentTextExtractor.isSupported(extension: ext) {
            // Unreachable while the supported set and the extractor registry
            // agree: `extract` returns `nil` for exactly one reason — no
            // registered extractor for the extension — and this branch is
            // already behind `isSupported`. Widening
            // `DocumentConstants.supportedReadExtensions` without registering an
            // extractor is what makes it live, and that coupling is pinned by
            // `DocumentFormatExtractorsTests.
            // testFacade_everySupportedExtensionResolvesToAStrategy`. Kept as a
            // report rather than a crash so such a slip degrades to one skipped
            // file with a reason.
            guard let real = try? VerifiedFile.verifiedRealURL(url, resolver: plan.resolver) else {
                // The walk permitted this entry's real path; a refusal here means the name was
                // re-pointed since. Reported like the walk's own symlink skip.
                results.skipped.append(SkippedFile(
                    path: relativePath, reason: "symlink points outside the work folder"))
                return
            }
            guard let outcome = DocumentTextExtractor.extract(from: real) else {
                results.skipped.append(SkippedFile(
                    path: relativePath,
                    reason: "document extractor could not open file as .\(ext)"
                ))
                return
            }
            guard case .text(let extracted, let warnings) = outcome else {
                // Only an OMISSION is reported. A document read end to end that holds no
                // text — a scanned, image-only PDF — is not one: zero matches is the whole
                // truth about it, and listing it would say a file was passed over when
                // nothing was. `omissionReason` owns that judgement, so it cannot drift
                // between the surfaces that render it.
                if let reason = outcome.omissionReason {
                    results.skipped.append(SkippedFile(path: relativePath, reason: reason))
                }
                return
            }
            results.noteWarnings(warnings)
            // The document path already produced text; hand its bytes to the same scanner.
            content = Data(extracted.utf8)
        } else {
            // Chunked 1-MiB streaming read with `Task.isCancelled` checks
            // between chunks — a paused step stops mid-file. The typed
            // outcome separates the three failure modes (binary / I/O
            // error / cancellation) so each routes to the right reporting
            // channel — collapsing them into one `nil` would silently
            // inflate `results.skippedBinaryCount` after a pause.
            switch readUTF8Streaming(url: url, resolver: plan.resolver) {
            case .text(let utf8):
                content = utf8
            case .binary:
                results.skippedBinaryCount += 1
                return
            case .ioError(let reason):
                results.skipped.append(SkippedFile(path: relativePath, reason: reason))
                return
            case .cancelled:
                // Don't touch the per-file counters — the count would
                // otherwise grow with every file the cancel walked past.
                return
            case .tooLarge:
                // The reason names the RULE, not this file's byte count. A per-file number
                // makes every oversize file its own group, so a folder of large logs floods
                // exactly as it did before folding — and `paths` already says which files.
                results.skipped.append(SkippedFile(
                    path: relativePath,
                    reason: "over the \(maxSearchableFileBytes)-byte search limit"
                ))
                return
            }
        }

        // One byte pass over the file: line spans, per-line non-ASCII flags, and matching —
        // with `String` materialised only for reported lines and for the ICU fallback.
        var isBinaryByEncoding = false
        content.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let buf = raw.bindMemory(to: UInt8.self)
            guard let base = buf.baseAddress, !buf.isEmpty else { return }
            let lineIndex = LineScanner.buildIndex(base, count: buf.count)
            guard lineIndex.isValidUTF8 else { isBinaryByEncoding = true; return }
            results.stats.filesRead += 1
            results.stats.bytesScanned += buf.count
            results.stats.linesScanned += lineIndex.count

            /// Decodes one line's byte span. Every span is independently valid UTF-8 because no
            /// separator can land mid-scalar (see `buildIndex`).
            @inline(__always)
            func text(_ i: Int) -> String {
                let start = Int(lineIndex.starts[i])
                let end = Int(lineIndex.ends[i])
                return String(
                    decoding: UnsafeBufferPointer(start: base + start, count: end - start),
                    as: UTF8.self
                )
            }

            // Whole-file prefilter. A line is a contiguous subrange of the buffer, so an ASCII
            // needle absent from the WHOLE buffer cannot occur on any ASCII line — and the byte
            // scan is authoritative for exactly those. One scan per (file, query) replaces one
            // per (line, query), which is the zero-hit case this rewrite exists for.
            //
            // Note what this does NOT claim: lines carrying a scalar that could fold or
            // decompose into ASCII are untouched by it and still go to ICU, because ICU can match
            // where the bytes do not (`straße` vs `strasse`). Gating the prefilter on the whole
            // file being pure ASCII would be simpler and nearly useless — 86% of files in this
            // repo carry at least one non-ASCII line, so it would almost never fire.
            var prefilterRuledOut = [Bool](repeating: false, count: plan.needles.count)
            for (qIdx, needle) in plan.needles.enumerated() where plan.regexes[qIdx] == nil {
                guard needle.isASCII, !needle.isEmpty else { continue }
                if plan.caseSensitive {
                    let present = needle.rawBytes.withUnsafeBufferPointer { nb in
                        LineScanner.asciiContainsExact(
                            haystack: base, count: buf.count,
                            needle: nb.baseAddress!, needleCount: nb.count)
                    }
                    if !present { prefilterRuledOut[qIdx] = true }
                } else {
                    guard plan.asciiFoldMatchesLocale else { continue }
                    let present = needle.foldedBytes.withUnsafeBufferPointer { nb in
                        LineScanner.asciiContains(
                            haystack: base, count: buf.count,
                            needle: nb.baseAddress!, needleCount: nb.count)
                    }
                    if !present { prefilterRuledOut[qIdx] = true }
                }
            }
            // Every query ruled out AND no line needs ICU ⇒ this file cannot match at all.
            if lineIndex.fileIsByteAuthoritative, prefilterRuledOut.allSatisfy({ $0 }) {
                results.stats.filesPrefiltered += 1
                results.stats.linesScanned -= lineIndex.count
                return
            }

            var fileMatchCount = 0
            for idx in 0..<lineIndex.count {
                if results.budgetExhausted(plan) { return }
                // Materialised at most once per line, shared by the regex path, the ICU fallback
                // and the reported match.
                var lineString: String?
                let lineByteAuthoritative = lineIndex.byteAuthoritative[idx]
                let lineStart = base + Int(lineIndex.starts[idx])
                let lineLength = Int(lineIndex.ends[idx] - lineIndex.starts[idx])

                for (qIdx, needle) in plan.needles.enumerated() {
                    if !plan.countOnly {
                        guard results.perQueryMatches[qIdx].count < plan.collectBudget else {
                            // This bucket is full at `collectBudget`, so matches for this query
                            // are being discarded. Record it so `total_matches` stays honest.
                            results.perQueryBucketSaturated = true
                            continue
                        }
                    }
                    // Ruled out by the whole-file prefilter — but only for ASCII lines, which is
                    // the scope the prefilter can speak for.
                    if lineByteAuthoritative, prefilterRuledOut[qIdx] { continue }
                    let found: Bool
                    var regexMatchNSRange: NSRange?
                    var asciiMatchByteOffset: Int?
                    if let regex = plan.regexes[qIdx] {
                        let line = lineString ?? text(idx)
                        lineString = line
                        let range = NSRange(line.startIndex..., in: line)
                        if let hit = regex.firstMatch(in: line, options: [], range: range) {
                            found = true
                            regexMatchNSRange = hit.range
                        } else {
                            found = false
                        }
                    } else if needle.isEmpty {
                        // ICU reports no match for an empty needle; a byte scan would say
                        // "found at offset 0". Keep the ICU answer.
                        found = false
                    } else if plan.caseSensitive {
                        if needle.isASCII, lineByteAuthoritative {
                            let offset = needle.rawBytes.withUnsafeBufferPointer { nb in
                                LineScanner.asciiFirstMatchOffsetExact(
                                    haystack: lineStart, count: lineLength,
                                    needle: nb.baseAddress!, needleCount: nb.count)
                            }
                            found = offset != nil
                            asciiMatchByteOffset = offset
                        } else {
                            let line = lineString ?? text(idx)
                            lineString = line
                            results.stats.icuComparisons += 1
                            found = line.contains(needle.original)
                        }
                    } else if needle.isASCII, lineByteAuthoritative, plan.asciiFoldMatchesLocale {
                        let offset = needle.foldedBytes.withUnsafeBufferPointer { nb in
                            LineScanner.asciiFirstMatchOffset(
                                haystack: lineStart, count: lineLength,
                                needle: nb.baseAddress!, needleCount: nb.count)
                        }
                        found = offset != nil
                        asciiMatchByteOffset = offset
                    } else {
                        // Non-ASCII on either side ⇒ ICU decides, whatever the bytes say.
                        let line = lineString ?? text(idx)
                        lineString = line
                        results.stats.icuComparisons += 1
                        found = line.localizedCaseInsensitiveContains(needle.original)
                    }
                    guard found else { continue }

                    if plan.countOnly {
                        fileMatchCount += 1
                        break
                    }

                    var contextBeforeLines: [LineRef]?
                    var contextAfterLines: [LineRef]?
                    if plan.contextBefore > 0 {
                        let startIdx = max(0, idx - plan.contextBefore)
                        contextBeforeLines = (startIdx..<idx).map { i in
                            let excerpt = Self.excerptLine(text(i), matchRange: nil)
                            if excerpt.wasExcerpted {
                                results.noteWarnings([Self.longLineExcerptWarning])
                            }
                            return LineRef(line: i + 1, text: excerpt.text)
                        }
                    }
                    if plan.contextAfter > 0 {
                        let endIdx = min(lineIndex.count, idx + plan.contextAfter + 1)
                        contextAfterLines = ((idx + 1)..<endIdx).map { i in
                            let excerpt = Self.excerptLine(text(i), matchRange: nil)
                            if excerpt.wasExcerpted {
                                results.noteWarnings([Self.longLineExcerptWarning])
                            }
                            return LineRef(line: i + 1, text: excerpt.text)
                        }
                    }

                    let rawLine = lineString ?? text(idx)
                    let matchText: String
                    if rawLine.utf8.count > ToolConstants.searchMaxLineChars {
                        let matchRange: Range<String.Index>?
                        if let nsRange = regexMatchNSRange {
                            matchRange = Range(nsRange, in: rawLine)
                        } else if let byteOff = asciiMatchByteOffset {
                            let start = rawLine.utf8.index(rawLine.utf8.startIndex, offsetBy: byteOff)
                            let end = rawLine.utf8.index(start, offsetBy: needle.original.utf8.count)
                            matchRange = start..<end
                        } else if plan.caseSensitive {
                            matchRange = rawLine.range(of: needle.original)
                        } else {
                            matchRange = rawLine.range(
                                of: needle.original, options: [.caseInsensitive], locale: .current)
                        }
                        let excerpt = Self.excerptLine(rawLine, matchRange: matchRange)
                        matchText = excerpt.text
                        if excerpt.wasExcerpted {
                            results.noteWarnings([Self.longLineExcerptWarning])
                        }
                    } else {
                        matchText = rawLine
                    }

                    results.perQueryMatches[qIdx].append(SearchMatch(
                        path: relativePath,
                        line: idx + 1,
                        text: matchText,
                        context_before: contextBeforeLines,
                        context_after: contextAfterLines
                    ))
                    results.totalMatchCount += 1
                    // Line is consumed — don't double-count against other queries.
                    break
                }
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
        guard let limitIdx = line.index(line.startIndex, offsetBy: maxChars, limitedBy: line.endIndex),
              limitIdx < line.endIndex
        else {
            return (line, false)
        }

        guard let matchRange else {
            let end = line.index(line.startIndex, offsetBy: maxChars - 1)
            return (String(line[..<end]) + "…", true)
        }

        let budget = maxChars - 2
        var matchLen = 0
        var clampedMatchEnd = matchRange.lowerBound
        while clampedMatchEnd < matchRange.upperBound && matchLen < budget {
            clampedMatchEnd = line.index(after: clampedMatchEnd)
            matchLen += 1
        }

        let remaining = budget - matchLen
        let desiredBefore = remaining / 2
        let desiredAfter = remaining - desiredBefore

        var start = matchRange.lowerBound
        var actualBefore = 0
        while start > line.startIndex && actualBefore < desiredBefore {
            start = line.index(before: start)
            actualBefore += 1
        }

        var end = clampedMatchEnd
        var actualAfter = 0
        let afterLimit = desiredAfter + (desiredBefore - actualBefore)
        while end < line.endIndex && actualAfter < afterLimit {
            end = line.index(after: end)
            actualAfter += 1
        }

        var extraBefore = afterLimit - actualAfter
        while start > line.startIndex && extraBefore > 0 {
            start = line.index(before: start)
            extraBefore -= 1
        }

        let leading = start > line.startIndex ? "…" : ""
        let trailing = end < line.endIndex ? "…" : ""
        return (leading + line[start..<end] + trailing, true)
    }
}
