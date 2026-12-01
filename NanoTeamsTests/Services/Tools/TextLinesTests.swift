import XCTest
@testable import NanoTeams

/// The line model every file tool numbers by (`TextLines`): a newline ENDS its line, CR-LF is one
/// terminator, empty text has no lines.
nonisolated final class TextLinesTests: XCTestCase {

    /// RED: count separators plus one (the pre-2026-11-30 `components(separatedBy: .newlines)`
    /// model) → `count("a\nb\nc\n")` is 4 and this fails.
    func testAFinalNewline_endsTheLastLine_ratherThanOpeningOne() {
        XCTAssertEqual(TextLines.count("a\nb\nc\n"), 3)
        XCTAssertEqual(TextLines.split("a\nb\nc\n"), ["a", "b", "c"])
    }

    func testNoFinalNewline_countsTheSame() {
        XCTAssertEqual(TextLines.count("a\nb\nc"), 3)
        XCTAssertEqual(TextLines.split("a\nb\nc"), ["a", "b", "c"])
    }

    /// RED: split per UTF-16 unit (`components(separatedBy: .newlines)`) → CR-LF is two
    /// separators, `"a\r\nb\r\nc\r\n"` reads as seven lines, and this fails.
    func testCRLF_isOneTerminator() {
        XCTAssertEqual(TextLines.count("a\r\nb\r\nc\r\n"), 3)
        XCTAssertEqual(TextLines.split("a\r\nb\r\nc\r\n"), ["a", "b", "c"])
        XCTAssertEqual(TextLines.split("a\r\nb"), ["a", "b"])
    }

    /// RED: drop the `guard !text.isEmpty` in `split` → `[""]`, one phantom line.
    func testEmptyText_hasNoLines() {
        XCTAssertEqual(TextLines.count(""), 0)
        XCTAssertEqual(TextLines.split(""), [])
    }

    /// A file holding one newline is one EMPTY line, not none and not two.
    func testALoneNewline_isOneEmptyLine() {
        XCTAssertEqual(TextLines.count("\n"), 1)
        XCTAssertEqual(TextLines.split("\n"), [""])
        XCTAssertEqual(TextLines.count("\n\n"), 2)
        XCTAssertEqual(TextLines.split("\n\n"), ["", ""])
    }

    /// Blank lines in the middle and at the end are lines.
    func testBlankLines_areLines() {
        XCTAssertEqual(TextLines.split("a\n\nb\n\n"), ["a", "", "b", ""])
        XCTAssertEqual(TextLines.count("a\n\nb\n\n"), 4)
    }

    /// Every separator `CharacterSet.newlines` names is a terminator — bare CR, VT, FF, NEL,
    /// U+2028, U+2029.
    func testEveryNewlineCharacter_isATerminator() {
        for separator in ["\r", "\u{0B}", "\u{0C}", "\u{85}", "\u{2028}", "\u{2029}"] {
            XCTAssertEqual(TextLines.split("a\(separator)b"), ["a", "b"], separator.debugDescription)
            XCTAssertEqual(TextLines.count("a\(separator)b\(separator)"), 2, separator.debugDescription)
        }
    }

    /// `count` and `split` are one model: they agree on every shape above and on text with
    /// grapheme clusters that are not newlines.
    func testCountAgreesWithSplit() {
        let fixtures = [
            "", "\n", "x", "x\n", "\r\n", "a\r\n\r\nb", "🎉\nnext\n", "e\u{301}\nf", "a\rb\r\nc\n",
        ]
        for text in fixtures {
            XCTAssertEqual(TextLines.count(text), TextLines.split(text).count, text.debugDescription)
        }
    }

    func testTerminators_inARegion() {
        XCTAssertEqual(TextLines.terminators(in: "a\r\nb\n"[...]).count, 2)
        XCTAssertTrue(TextLines.terminators(in: "a\r\nb\n"[...]).endsWithTerminator)
        XCTAssertFalse(TextLines.terminators(in: "a\nb"[...]).endsWithTerminator)
        XCTAssertEqual(TextLines.terminators(in: ""[...]).count, 0)
    }
}
