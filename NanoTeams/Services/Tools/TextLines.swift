import Foundation

/// The one line model every file tool numbers by: `read_file`'s and `read_lines`'
/// `total_lines` and line gutter, `write_file`'s `lines` (`MemoryTagStore.processWrite`), and
/// the span `edit_file` reports (`EditedLineRange`).
///
/// **A newline ENDS its line; it does not open another one.** `"a\nb\nc\n"` is three lines, as
/// `wc -l` and every editor count it. Each tool used to count separators plus one —
/// `components(separatedBy: .newlines)` on the read side, a byte scan for `0x0A` on the write side
/// — so a file with a final newline read as one line longer than it is, with an empty last line
/// the file does not have. Measured on Splash, 2026-11-30 (run pt1): `write_file` of
/// `"alpha\nbeta\ngamma\n"` answered `"lines":4`, the model concluded the file had four lines,
/// wrote `4` into `count.txt`, and rewrote `notes.txt` without its final newline to "fix" it.
///
/// **`"\r\n"` is ONE terminator.** The separators are Swift's `Character.isNewline` — LF, CR,
/// CR-LF, VT, FF, NEL, U+2028, U+2029, the set `CharacterSet.newlines` names — taken per
/// CHARACTER, and CR-LF is a single character. `components(separatedBy: .newlines)` splits per
/// UTF-16 unit, so it reads CR and LF as two separators with an empty line between them:
/// `"a\r\nb\r\nc\r\n"` came back as seven lines, and every line of a CRLF file after the first
/// was numbered twice its place (measured 2026-11-30 on macOS 27).
///
/// Empty text has no lines.
nonisolated enum TextLines {

    /// The lines of `text`, without their terminators.
    static func split(_ text: String) -> [Substring] {
        guard !text.isEmpty else { return [] }
        var lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        // The terminator of the last line opens nothing after it.
        if text.last?.isNewline == true { lines.removeLast() }
        return lines
    }

    /// How many lines `text` has — `split(text).count`, without building the lines.
    static func count(_ text: String) -> Int {
        var terminators = 0
        var endsWithTerminator = false
        for character in text {
            endsWithTerminator = character.isNewline
            if endsWithTerminator { terminators += 1 }
        }
        guard !text.isEmpty else { return 0 }
        return endsWithTerminator ? terminators : terminators + 1
    }

    /// How many terminators `text` holds, and whether it ends on one — the measure
    /// `EditedLineRange` takes of a region of a file, which is not itself a file.
    static func terminators(in text: Substring) -> (count: Int, endsWithTerminator: Bool) {
        var count = 0
        var endsWithTerminator = false
        for character in text {
            endsWithTerminator = character.isNewline
            if endsWithTerminator { count += 1 }
        }
        return (count, endsWithTerminator)
    }
}
