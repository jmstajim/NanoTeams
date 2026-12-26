import Foundation

/// Byte-level line indexing and ASCII substring matching for `SearchExecutor`.
///
/// Replaces the `content.components(separatedBy: .newlines)` +
/// `line.localizedCaseInsensitiveContains(query)` pair that dominated search cost: the split
/// allocated one `String` per line of every file (330k allocations / ~115 ms on a 1500-file tree)
/// and the ICU call ran once per line per query (~256 ms per query). Both are replaced by one
/// pass over the raw UTF-8 bytes, with `String` materialised only for lines that are actually
/// reported or that need the ICU fallback.
///
/// ## The two correctness rules
///
/// **1. Case folding is `A-Z -> a-z` and nothing else.** The tempting `byte | 0x20` also maps
/// `[`→`{`, `@`→`` ` ``, `^`→`~` and NUL→space. In a code search that makes `foo{` match `foo[`.
///
/// **2. A byte scan is authoritative ONLY for pure-ASCII input.** On a line containing any byte
/// >= 0x80 it disagrees with `localizedCaseInsensitiveContains` in BOTH directions:
///
/// | line | query | ICU | bytes |
/// |---|---|---|---|
/// | `cafe` + U+0301 | `cafe` | no | yes — false positive |
/// | `straße` | `strasse` | yes | no — false negative (ß folds to ss) |
/// | U+212A + `elvin` | `kelvin` | yes | no — false negative (KELVIN SIGN folds to k) |
///
/// So such lines go to ICU regardless of what the byte scan said. The decision is per LINE, not
/// per file: 86% of files in this repo contain at least one non-ASCII line, but only 6% of lines
/// do — a per-file rule would send almost everything down the slow path.
///
/// Symmetrically, a NON-ASCII needle can legitimately match ASCII content (U+212A → `k`,
/// U+017F ſ → `s`), so it must always take the ICU path.
nonisolated enum LineScanner {

    /// ASCII lowercase fold: only `A-Z` move, every other byte maps to itself.
    ///
    /// The wraparound trick (`c - 'A' < 26` on unsigned bytes) is branch-free and covers exactly
    /// `0x41...0x5A`; anything below `A` underflows to a large value and fails the test.
    @inline(__always)
    static func fold(_ byte: UInt8) -> UInt8 {
        (byte &- 0x41) < 26 ? byte &+ 0x20 : byte
    }

    /// A query prepared once per `run()` rather than re-inspected per line.
    nonisolated struct CompiledNeedle {
        /// Verbatim query — the operand handed to ICU on the slow path.
        let original: String
        /// `"abc".localizedCaseInsensitiveContains("")` is FALSE, while a byte scan would report a
        /// match at offset 0. Reachable through a mixed query array such as `["foo", ""]`, which
        /// is not list mode.
        let isEmpty: Bool
        /// Whether the byte fast path is even a candidate for this needle.
        let isASCII: Bool
        /// ASCII-lowercased bytes; empty when `!isASCII`.
        let foldedBytes: [UInt8]
        /// Exact UTF-8 bytes when `isASCII`; empty when `!isASCII`.
        let rawBytes: [UInt8]

        init(_ query: String) {
            original = query
            let utf8 = Array(query.utf8)
            isEmpty = utf8.isEmpty
            isASCII = utf8.allSatisfy { $0 < 0x80 }
            foldedBytes = isASCII ? utf8.map { LineScanner.fold($0) } : []
            rawBytes = isASCII ? utf8 : []
        }
    }

    /// Whether a scalar starting with this byte forces the ICU path.
    ///
    /// **Any non-ASCII scalar does.** That is deliberately blunt, and it was measured rather than
    /// assumed: a script-aware version — treating Cyrillic (`0xD0...0xD3`) and CJK
    /// (`0xE4...0xED`) as byte-decidable, since neither can fold or decompose into ASCII — was
    /// implemented, tested and then reverted, because on this corpus it removed only **5%** of
    /// ICU calls (18,464 → 17,531). The lines that need ICU here are overwhelmingly ordinary
    /// prose punctuation — em-dashes and arrows in comments and docs (`0xE2`) — which is
    /// genuinely folding-sensitive and stays on the slow path either way.
    ///
    /// Deriving the safe set reliably also proved harder than it looks. Two attempts were wrong:
    /// the ﬁ ligature DOES expand to `fi` under ICU (caught by
    /// `LineScannerDifferentialTests`), and a probe that tested only single-character ASCII
    /// needles missed ß→`ss` entirely and reported Latin-1 as safe. A 5% gain does not justify a
    /// hand-maintained table whose failure mode is a search silently missing hits.
    @inline(__always)
    static func leadByteNeedsICU(_ byte: UInt8) -> Bool {
        byte >= 0x80
    }

    /// Byte spans of each line, with the separator EXCLUDED from the span.
    ///
    /// Parallel arrays rather than an array of structs: this is built for every scanned file and
    /// the fields are consumed independently.
    nonisolated struct LineIndex {
        /// Byte offset of each line's first byte.
        var starts: [Int32] = []
        /// Byte offset one past each line's last content byte.
        var ends: [Int32] = []
        /// Per line: true when a byte scan decides this line correctly — i.e. it contains no
        /// scalar that could fold or decompose into ASCII. See `leadByteNeedsICU`.
        var byteAuthoritative: [Bool] = []
        /// True when EVERY line is byte-authoritative, so a whole-file prefilter miss proves the
        /// file cannot match at all.
        var fileIsByteAuthoritative = true
        /// False when the buffer is not well-formed UTF-8 — the caller treats that as binary.
        ///
        /// Validated here rather than by `String(data:encoding:.utf8)` because that call copies
        /// and validates the whole file just to produce a `String` the scanner never needs: line
        /// text is decoded lazily, per reported line, straight from the byte spans.
        var isValidUTF8 = true

        var count: Int { starts.count }
    }

    /// Length in bytes of the UTF-8 scalar starting at `c`, or 0 when `c` cannot start one.
    @inline(__always)
    private static func utf8SequenceLength(_ byte: UInt8) -> Int {
        if byte < 0x80 { return 1 }
        if byte >= 0xC2 && byte <= 0xDF { return 2 }
        if byte >= 0xE0 && byte <= 0xEF { return 3 }
        if byte >= 0xF0 && byte <= 0xF4 { return 4 }
        return 0  // continuation byte in lead position, or 0xC0/0xC1/0xF5+ (overlong / out of range)
    }

    /// Validates the continuation bytes of one scalar, including the range restrictions that
    /// reject overlong encodings and surrogates.
    @inline(__always)
    private static func utf8SequenceIsValid(
        _ base: UnsafePointer<UInt8>, at index: Int, length: Int
    ) -> Bool {
        let lead = base[index]
        let second = base[index + 1]
        switch length {
        case 2:
            return isContinuationByte(second)
        case 3:
            return isValid3ByteUTF8(lead: lead, second: second, third: base[index + 2])
        default:
            return isValid4ByteUTF8(
                lead: lead, second: second, third: base[index + 2], fourth: base[index + 3])
        }
    }

    @inline(__always)
    private static func isContinuationByte(_ byte: UInt8) -> Bool {
        byte >= 0x80 && byte <= 0xBF
    }

    @inline(__always)
    private static func isValid3ByteUTF8(lead: UInt8, second: UInt8, third: UInt8) -> Bool {
        let lower: UInt8 = (lead == 0xE0) ? 0xA0 : 0x80
        let upper: UInt8 = (lead == 0xED) ? 0x9F : 0xBF   // 0xED: reject UTF-16 surrogates
        return second >= lower && second <= upper && isContinuationByte(third)
    }

    @inline(__always)
    private static func isValid4ByteUTF8(
        lead: UInt8, second: UInt8, third: UInt8, fourth: UInt8
    ) -> Bool {
        let lower: UInt8 = (lead == 0xF0) ? 0x90 : 0x80
        let upper: UInt8 = (lead == 0xF4) ? 0x8F : 0xBF   // 0xF4: cap at U+10FFFF
        return second >= lower && second <= upper
            && isContinuationByte(third) && isContinuationByte(fourth)
    }

    /// Splits `[base, base+count)` into lines using the exact line model of `TextLines`
    /// (`Character.isNewline`):
    ///
    ///   U+000A LF, U+000B VT, U+000C FF, U+000D CR, CR+LF (`\r\n` as ONE separator),
    ///   U+0085 NEL, U+2028 LS, U+2029 PS
    ///
    /// A trailing separator ends its line rather than opening a phantom empty line, and empty input
    /// yields 0 lines — matching `TextLines.split` / `TextLines.count` so `SearchMatch.line` feeds
    /// straight into `read_lines` even on CRLF files.
    ///
    /// Multi-byte separators can only begin at 0xC2 / 0xE2, and 0x0A–0x0D never appear as a UTF-8
    /// continuation byte, so no split can land mid-scalar: every span is independently valid UTF-8.
    static func buildIndex(_ base: UnsafePointer<UInt8>, count: Int) -> LineIndex {
        var builder = LineIndexBuilder(base: base, count: count)
        builder.scan()
        return builder.index
    }

    private struct LineIndexBuilder {
        let base: UnsafePointer<UInt8>
        let count: Int
        var index = LineIndex()
        var lineStart = 0
        var lineByteAuthoritative = true
        var cursor = 0

        init(base: UnsafePointer<UInt8>, count: Int) {
            self.base = base
            self.count = count
            let reserve = max(8, count / 32)
            index.starts.reserveCapacity(reserve)
            index.ends.reserveCapacity(reserve)
            index.byteAuthoritative.reserveCapacity(reserve)
        }

        mutating func scan() {
            while cursor < count {
                let byte = base[cursor]
                if byte < 0x80 {
                    consumeASCII(byte)
                    continue
                }
                if !consumeMultibyte(byte) { return }
            }
            if lineStart < count {
                closeLine(contentEnd: count)
            }
        }

        @inline(__always)
        private mutating func closeLine(contentEnd: Int) {
            index.starts.append(Int32(lineStart))
            index.ends.append(Int32(contentEnd))
            index.byteAuthoritative.append(lineByteAuthoritative)
            if !lineByteAuthoritative { index.fileIsByteAuthoritative = false }
            lineByteAuthoritative = true
        }

        @inline(__always)
        private mutating func consumeASCII(_ byte: UInt8) {
            guard byte >= 0x0A && byte <= 0x0D else {
                cursor += 1
                return
            }
            closeLine(contentEnd: cursor)
            if byte == 0x0D, cursor + 1 < count, base[cursor + 1] == 0x0A {
                cursor += 2
            } else {
                cursor += 1
            }
            lineStart = cursor
        }

        @inline(__always)
        private mutating func consumeMultibyte(_ byte: UInt8) -> Bool {
            let length = utf8SequenceLength(byte)
            guard length >= 2, cursor + length <= count,
                  utf8SequenceIsValid(base, at: cursor, length: length) else {
                index.isValidUTF8 = false
                return false
            }
            if isUnicodeLineSeparator(lead: byte, at: cursor, length: length) {
                closeLine(contentEnd: cursor)
                cursor += length
                lineStart = cursor
                return true
            }
            if leadByteNeedsICU(byte) { lineByteAuthoritative = false }
            cursor += length
            return true
        }

        @inline(__always)
        private func isUnicodeLineSeparator(lead: UInt8, at offset: Int, length: Int) -> Bool {
            if length == 2, lead == 0xC2, base[offset + 1] == 0x85 { return true }
            return length == 3 && lead == 0xE2 && base[offset + 1] == 0x80
                && (base[offset + 2] == 0xA8 || base[offset + 2] == 0xA9)
        }
    }

    /// Case-insensitive ASCII substring search over raw bytes, returning the first matching byte
    /// offset or `nil`.
    ///
    /// `needle` must already be folded (see `CompiledNeedle.foldedBytes`); the haystack is folded
    /// on the fly. Uses pointer arithmetic rather than `UnsafeBufferPointer` subscripting because
    /// Debug builds compile at `-Onone` (`SWIFT_OPTIMIZATION_LEVEL` in the project), where bounds
    /// checks on the inner loop are not optimised away.
    @inline(__always)
    static func asciiFirstMatchOffset(
        haystack: UnsafePointer<UInt8>, count: Int,
        needle: UnsafePointer<UInt8>, needleCount: Int
    ) -> Int? {
        if needleCount == 0 { return nil }
        if count < needleCount { return nil }
        let first = needle[0]
        var i = 0
        let last = count - needleCount
        while i <= last {
            if fold(haystack[i]) == first {
                var k = 1
                while k < needleCount, fold(haystack[i + k]) == needle[k] { k += 1 }
                if k == needleCount { return i }
            }
            i += 1
        }
        return nil
    }

    /// Case-insensitive ASCII substring search over raw bytes.
    @inline(__always)
    static func asciiContains(
        haystack: UnsafePointer<UInt8>, count: Int,
        needle: UnsafePointer<UInt8>, needleCount: Int
    ) -> Bool {
        asciiFirstMatchOffset(
            haystack: haystack, count: count, needle: needle, needleCount: needleCount) != nil
    }

    /// Exact-case ASCII substring search over raw bytes, returning the first matching byte offset
    /// or `nil`. `needle` carries exact ASCII bytes (`CompiledNeedle.rawBytes`).
    @inline(__always)
    static func asciiFirstMatchOffsetExact(
        haystack: UnsafePointer<UInt8>, count: Int,
        needle: UnsafePointer<UInt8>, needleCount: Int
    ) -> Int? {
        if needleCount == 0 { return nil }
        if count < needleCount { return nil }
        let first = needle[0]
        var i = 0
        let last = count - needleCount
        while i <= last {
            if haystack[i] == first {
                var k = 1
                while k < needleCount, haystack[i + k] == needle[k] { k += 1 }
                if k == needleCount { return i }
            }
            i += 1
        }
        return nil
    }

    /// Exact-case ASCII substring search over raw bytes.
    @inline(__always)
    static func asciiContainsExact(
        haystack: UnsafePointer<UInt8>, count: Int,
        needle: UnsafePointer<UInt8>, needleCount: Int
    ) -> Bool {
        asciiFirstMatchOffsetExact(
            haystack: haystack, count: count, needle: needle, needleCount: needleCount) != nil
    }

    /// True when `Locale.current` folds ASCII the same way a plain `A-Z -> a-z` table does.
    ///
    /// `localizedCaseInsensitiveContains` passes `Locale.current`, and Turkish/Azerbaijani apply
    /// the dotless-i rule, under which `I` and `i` are NOT case variants. Rather than model that,
    /// the byte fast path is disabled wholesale in those locales.
    static var asciiFoldMatchesLocale: Bool {
        let code = Locale.current.language.languageCode?.identifier.lowercased() ?? ""
        return code != "tr" && code != "az"
    }
}
