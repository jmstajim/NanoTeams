import XCTest
@testable import NanoTeams

final class JSONCoderFactoryTests: XCTestCase {

    // MARK: - Persistence Encoder

    func testPersistenceEncoderHasExpectedFormatting() {
        let encoder = JSONCoderFactory.makePersistenceEncoder()
        XCTAssertTrue(encoder.outputFormatting.contains(.prettyPrinted))
        XCTAssertTrue(encoder.outputFormatting.contains(.sortedKeys))
        XCTAssertTrue(encoder.outputFormatting.contains(.withoutEscapingSlashes))
    }

    func testPersistenceEncoderEncodesDateAsISO8601() throws {
        let encoder = JSONCoderFactory.makePersistenceEncoder()
        let wrapper = DateWrapper(date: Date(timeIntervalSince1970: 0))
        let data = try encoder.encode(wrapper)
        let json = String(data: data, encoding: .utf8)!
        // Fractional-seconds precision preserves MonotonicClock's ms ordering through roundtrip.
        XCTAssertTrue(json.contains("1970-01-01T00:00:00.000Z"), "Expected ISO 8601 date with fractional seconds, got: \(json)")
    }

    // MARK: - Export Encoder

    func testExportEncoderHasExpectedFormatting() {
        let encoder = JSONCoderFactory.makeExportEncoder()
        XCTAssertTrue(encoder.outputFormatting.contains(.prettyPrinted))
        XCTAssertTrue(encoder.outputFormatting.contains(.sortedKeys))
        XCTAssertFalse(encoder.outputFormatting.contains(.withoutEscapingSlashes))
    }

    func testExportEncoderEncodesDateAsISO8601() throws {
        let encoder = JSONCoderFactory.makeExportEncoder()
        let wrapper = DateWrapper(date: Date(timeIntervalSince1970: 0))
        let data = try encoder.encode(wrapper)
        let json = String(data: data, encoding: .utf8)!
        XCTAssertTrue(json.contains("1970-01-01T00:00:00.000Z"), "Expected ISO 8601 date with fractional seconds, got: \(json)")
    }

    // MARK: - JSONL Encoder

    func testJSONLEncoderIsCompact() {
        let encoder = JSONCoderFactory.makeJSONLEncoder()
        XCTAssertFalse(encoder.outputFormatting.contains(.prettyPrinted))
        XCTAssertTrue(encoder.outputFormatting.contains(.withoutEscapingSlashes))
    }

    func testJSONLEncoderEncodesDateAsISO8601() throws {
        let encoder = JSONCoderFactory.makeJSONLEncoder()
        let wrapper = DateWrapper(date: Date(timeIntervalSince1970: 0))
        let data = try encoder.encode(wrapper)
        let json = String(data: data, encoding: .utf8)!
        XCTAssertTrue(json.contains("1970-01-01T00:00:00.000Z"), "Expected ISO 8601 date with fractional seconds, got: \(json)")
    }

    // MARK: - Wire Encoder

    func testWireEncoderHasExpectedFormatting() {
        let encoder = JSONCoderFactory.makeWireEncoder()
        XCTAssertTrue(encoder.outputFormatting.contains(.sortedKeys))
        // Forward slashes must stay literal so small models don't mis-transcribe
        // `\/` into backslashes in their edit_file anchors.
        XCTAssertTrue(encoder.outputFormatting.contains(.withoutEscapingSlashes))
    }

    func testWireEncoderKeepsForwardSlashesLiteral() throws {
        let encoder = JSONCoderFactory.makeWireEncoder()
        let data = try encoder.encode("../systems/Foo.js")
        let json = String(data: data, encoding: .utf8)!
        XCTAssertEqual(json, "\"../systems/Foo.js\"", "Forward slash must not be escaped to \\/, got: \(json)")
    }

    func testJSONUtilitiesToolArgs_keepsForwardSlashesLiteral() {
        let json = JSONUtilities.jsonStringForToolArgs(["path": "a/b/c.swift"])
        XCTAssertEqual(json, #"{"path":"a/b/c.swift"}"#, "Forward slash must stay literal: \(json)")
        XCTAssertFalse(json.contains(#"\/"#), json)
    }

    func testWireEncoderStillEscapesLiteralBackslash() throws {
        let encoder = JSONCoderFactory.makeWireEncoder()
        // A path that genuinely contains a backslash must round-trip intact.
        let data = try encoder.encode("../systems\\Foo.js")
        let json = String(data: data, encoding: .utf8)!
        XCTAssertEqual(json, "\"../systems\\\\Foo.js\"", "Literal backslash must escape to \\\\, got: \(json)")
    }

    /// Corner: dropping slash escaping must never produce malformed JSON. Every
    /// tricky string must still decode back to its exact value.
    func testWireEncoderRoundTripsTrickyStrings() throws {
        let encoder = JSONCoderFactory.makeWireEncoder()
        let decoder = JSONDecoder()
        let cases = ["", "a/b/c", "a\\b", "q\"q", "n\nl\tt", "Юни/код\\x", "..\\/x"]
        for original in cases {
            let data = try encoder.encode(original)
            let decoded = try decoder.decode(String.self, from: data)
            XCTAssertEqual(decoded, original, "round-trip failed for \(original)")
        }
    }

    // MARK: - Date Decoder

    func testDateDecoderDecodesISO8601() throws {
        let json = #"{"date":"1970-01-01T00:00:00Z"}"#
        let data = json.data(using: .utf8)!
        let decoder = JSONCoderFactory.makeDateDecoder()
        let wrapper = try decoder.decode(DateWrapper.self, from: data)
        XCTAssertEqual(wrapper.date.timeIntervalSince1970, 0, accuracy: 1)
    }

    /// Pins the backward-compatibility fallback: pre-fractional-seconds files
    /// on disk (written before JSONCoderFactory switched to fractional output)
    /// must still decode. If someone removes `plainFormatter` from the custom
    /// decoding strategy, this test fails and task.json loading breaks for
    /// existing installations.
    func testDateDecoderDecodesLegacySecondPrecisionFormat() throws {
        let json = #"{"date":"2020-06-15T22:34:56Z"}"#  // no fractional seconds
        let data = json.data(using: .utf8)!
        let decoder = JSONCoderFactory.makeDateDecoder()
        let wrapper = try decoder.decode(DateWrapper.self, from: data)
        // Expected: 2020-06-15 22:34:56 UTC = 1592260496
        XCTAssertEqual(wrapper.date.timeIntervalSince1970, 1_592_260_496, accuracy: 1)
    }

    func testDateDecoderDecodesFractionalSecondsFormat() throws {
        let json = #"{"date":"2020-06-15T22:34:56.789Z"}"#
        let data = json.data(using: .utf8)!
        let decoder = JSONCoderFactory.makeDateDecoder()
        let wrapper = try decoder.decode(DateWrapper.self, from: data)
        XCTAssertEqual(wrapper.date.timeIntervalSince1970, 1_592_260_496.789, accuracy: 0.01)
    }

    /// Both formatters refusing the string is a REAL outcome — a hand-edited or truncated
    /// `task.json` reaches here — and it must throw rather than fall through to some default. A
    /// silent 1970 would make a corrupt timestamp look like a legitimately ancient record, and
    /// every ordering the activity feed and the monotonic clock depend on would quietly invert.
    ///
    /// This arm was previously covered only BY ACCIDENT, by whichever test happened to feed a bad
    /// date, so it appeared and disappeared between coverage runs. Same treatment as
    /// `createNewRun`'s persist catch: a number that oscillates is a number nobody trusts, and this
    /// one carries a real contract.
    ///
    /// RED: replace the `throw` with `return Date(timeIntervalSince1970: 0)` → no error is raised.
    func testDateDecoder_stringNeitherFormatterAccepts_throwsNamingTheString() throws {
        let data = Data(#"{"date":"yesterday afternoon"}"#.utf8)

        XCTAssertThrowsError(
            try JSONCoderFactory.makeDateDecoder().decode(DateWrapper.self, from: data)
        ) { error in
            guard case DecodingError.dataCorrupted(let context) = error else {
                return XCTFail("expected .dataCorrupted, got \(error)")
            }
            XCTAssertTrue(
                context.debugDescription.contains("yesterday afternoon"),
                "the offending string must be in the message — it is the only clue to which "
                    + "record on disk is corrupt; got: \(context.debugDescription)")
        }
    }

    // MARK: - Roundtrip

    func testPersistenceRoundtrip() throws {
        let original = DateWrapper(date: Date(timeIntervalSince1970: 1_000_000))
        let data = try JSONCoderFactory.makePersistenceEncoder().encode(original)
        let decoded = try JSONCoderFactory.makeDateDecoder().decode(DateWrapper.self, from: data)
        XCTAssertEqual(decoded.date.timeIntervalSince1970, original.date.timeIntervalSince1970, accuracy: 1)
    }

    func testExportRoundtrip() throws {
        let original = DateWrapper(date: Date(timeIntervalSince1970: 2_000_000))
        let data = try JSONCoderFactory.makeExportEncoder().encode(original)
        let decoded = try JSONCoderFactory.makeDateDecoder().decode(DateWrapper.self, from: data)
        XCTAssertEqual(decoded.date.timeIntervalSince1970, original.date.timeIntervalSince1970, accuracy: 1)
    }
}

// MARK: - Test Helper

private struct DateWrapper: Codable {
    let date: Date
}
