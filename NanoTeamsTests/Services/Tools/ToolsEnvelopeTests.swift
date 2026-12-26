import XCTest

@testable import NanoTeams

final class ToolsEnvelopeTests: XCTestCase {

    // MARK: - ToolErrorCode Tests

    func testToolErrorCodeCodableRoundTrip() throws {
        let codes: [ToolErrorCode] = [
            .invalidArgs, .fileNotFound, .notAFile, .notADirectory,
            .permissionDenied, .rangeOutOfBounds, .anchorNotFound,
            .patchApplyFailed, .conflict, .commandFailed
        ]

        for code in codes {
            let encoded = try JSONEncoder().encode(code)
            let decoded = try JSONDecoder().decode(ToolErrorCode.self, from: encoded)
            XCTAssertEqual(decoded, code)
        }
    }

    func testToolErrorCodeRawValues() {
        XCTAssertEqual(ToolErrorCode.invalidArgs.rawValue, "INVALID_ARGS")
        XCTAssertEqual(ToolErrorCode.fileNotFound.rawValue, "FILE_NOT_FOUND")
        XCTAssertEqual(ToolErrorCode.notAFile.rawValue, "NOT_A_FILE")
        XCTAssertEqual(ToolErrorCode.notADirectory.rawValue, "NOT_A_DIRECTORY")
        XCTAssertEqual(ToolErrorCode.permissionDenied.rawValue, "PERMISSION_DENIED")
        XCTAssertEqual(ToolErrorCode.rangeOutOfBounds.rawValue, "RANGE_OUT_OF_BOUNDS")
        XCTAssertEqual(ToolErrorCode.anchorNotFound.rawValue, "ANCHOR_NOT_FOUND")
        XCTAssertEqual(ToolErrorCode.patchApplyFailed.rawValue, "PATCH_APPLY_FAILED")
        XCTAssertEqual(ToolErrorCode.conflict.rawValue, "CONFLICT")
        XCTAssertEqual(ToolErrorCode.commandFailed.rawValue, "COMMAND_FAILED")
    }

    // MARK: - ToolError Tests

    func testToolErrorCodableRoundTrip() throws {
        let error = ToolError(
            code: "FILE_NOT_FOUND",
            message: "The file does not exist",
            details: ["path": "/missing/file.txt"]
        )

        let encoded = try JSONEncoder().encode(error)
        let decoded = try JSONDecoder().decode(ToolError.self, from: encoded)

        XCTAssertEqual(decoded.code, error.code)
        XCTAssertEqual(decoded.message, error.message)
        XCTAssertEqual(decoded.details?["path"], "/missing/file.txt")
    }

    func testToolErrorWithoutDetails() throws {
        let error = ToolError(code: "INVALID_ARGS", message: "Missing required field", details: nil)

        let encoded = try JSONEncoder().encode(error)
        let decoded = try JSONDecoder().decode(ToolError.self, from: encoded)

        XCTAssertEqual(decoded.code, "INVALID_ARGS")
        XCTAssertEqual(decoded.message, "Missing required field")
        XCTAssertNil(decoded.details)
    }

    // MARK: - NextHint Tests

    func testNextHintCodableRoundTrip() throws {
        let hint = NextHint(
            suggested_cmd: "read_file",
            suggested_args: ["path": "config.json"],
            reason: "Check the configuration file"
        )

        let encoded = try JSONEncoder().encode(hint)
        let decoded = try JSONDecoder().decode(NextHint.self, from: encoded)

        XCTAssertEqual(decoded.suggested_cmd, "read_file")
        XCTAssertEqual(decoded.suggested_args?["path"], "config.json")
        XCTAssertEqual(decoded.reason, "Check the configuration file")
    }

    func testNextHintWithNilFields() throws {
        let hint = NextHint(suggested_cmd: nil, suggested_args: nil, reason: nil)

        let encoded = try JSONEncoder().encode(hint)
        let decoded = try JSONDecoder().decode(NextHint.self, from: encoded)

        XCTAssertNil(decoded.suggested_cmd)
        XCTAssertNil(decoded.suggested_args)
        XCTAssertNil(decoded.reason)
    }

    func testNextHintTypedJSONValueArgsRoundTripAndWireNumbers() throws {
        let hint = NextHint(
            suggested_cmd: ToolNames.readLines,
            suggested_args: ["path": .string("src/app.swift"), "start_line": .int(1), "include_line_numbers": .bool(true)],
            reason: "Read the first page"
        )

        let encoded = try JSONCoderFactory.makeWireEncoder().encode(hint)
        let wire = String(decoding: encoded, as: UTF8.self)
        XCTAssertTrue(wire.contains(#""start_line":1"#), "Numeric arg must serialize as JSON number: \(wire)")
        XCTAssertTrue(wire.contains(#""include_line_numbers":true"#), "Bool arg must serialize as JSON bool: \(wire)")
        XCTAssertTrue(wire.contains(#""path":"src/app.swift""#), "Slash must remain unescaped: \(wire)")

        let decoded = try JSONDecoder().decode(NextHint.self, from: encoded)
        XCTAssertEqual(decoded, hint)
    }

    // MARK: - ToolResultMeta Tests

    func testToolResultMetaDefaultInit() {
        let meta = ToolResultMeta()

        XCTAssertFalse(meta.truncated)
        XCTAssertTrue(meta.warnings.isEmpty)
    }

    func testToolResultMetaCustomInit() {
        let meta = ToolResultMeta(truncated: true, warnings: ["Output was truncated", "Large file detected"])

        XCTAssertTrue(meta.truncated)
        XCTAssertEqual(meta.warnings.count, 2)
        XCTAssertEqual(meta.warnings[0], "Output was truncated")
    }

    func testToolResultMetaCodableRoundTrip() throws {
        let meta = ToolResultMeta(truncated: true, warnings: ["Warning 1", "Warning 2"])

        let encoded = try JSONEncoder().encode(meta)
        let decoded = try JSONDecoder().decode(ToolResultMeta.self, from: encoded)

        XCTAssertEqual(decoded.truncated, meta.truncated)
        XCTAssertEqual(decoded.warnings, meta.warnings)
    }

    // Entry-type round-trip tests removed with `struct Entry` itself: `list_files`
    // now emits two flat `[String]` arrays, so there is no per-entry type to pin.
    // Result-shape coverage lives in ToolsFileSystemTests §"list_files Result Shape".

    // MARK: - LineRef Tests

    func testLineRefCodableRoundTrip() throws {
        let lineRef = LineRef(line: 42, text: "let x = 10")

        let encoded = try JSONEncoder().encode(lineRef)
        let decoded = try JSONDecoder().decode(LineRef.self, from: encoded)

        XCTAssertEqual(decoded.line, 42)
        XCTAssertEqual(decoded.text, "let x = 10")
    }

    // MARK: - SearchMatch Tests

    func testSearchMatchCodableRoundTrip() throws {
        let match = SearchMatch(
            path: "/project/main.swift",
            line: 10,
            text: "func main() {",
            context_before: [LineRef(line: 9, text: "import Foundation")],
            context_after: [LineRef(line: 11, text: "    print(\"Hello\")")]
        )

        let encoded = try JSONEncoder().encode(match)
        let decoded = try JSONDecoder().decode(SearchMatch.self, from: encoded)

        XCTAssertEqual(decoded.path, "/project/main.swift")
        XCTAssertEqual(decoded.line, 10)
        XCTAssertEqual(decoded.text, "func main() {")
        XCTAssertEqual(decoded.context_before?.count, 1)
        XCTAssertEqual(decoded.context_after?.count, 1)
    }

    func testSearchMatchWithoutContext() throws {
        let match = SearchMatch(
            path: "/project/file.swift",
            line: 5,
            text: "// TODO: implement",
            context_before: nil,
            context_after: nil
        )

        let encoded = try JSONEncoder().encode(match)
        let decoded = try JSONDecoder().decode(SearchMatch.self, from: encoded)

        XCTAssertNil(decoded.context_before)
        XCTAssertNil(decoded.context_after)
    }

    // MARK: - GitPathStatus Tests

    func testGitPathStatusCodableRoundTrip() throws {
        let status = GitPathStatus(path: "README.md", status: "M")

        let encoded = try JSONEncoder().encode(status)
        let decoded = try JSONDecoder().decode(GitPathStatus.self, from: encoded)

        XCTAssertEqual(decoded.path, "README.md")
        XCTAssertEqual(decoded.status, "M")
    }

    // MARK: - Commit Tests

    func testCommitCodableRoundTrip() throws {
        let commit = Commit(
            hash: "abc123def456",
            message: "Initial commit",
            author: "Developer",
            date: "2024-01-15"
        )

        let encoded = try JSONEncoder().encode(commit)
        let decoded = try JSONDecoder().decode(Commit.self, from: encoded)

        XCTAssertEqual(decoded.hash, "abc123def456")
        XCTAssertEqual(decoded.message, "Initial commit")
        XCTAssertEqual(decoded.author, "Developer")
        XCTAssertEqual(decoded.date, "2024-01-15")
    }

    func testCommitWithOptionalFieldsNil() throws {
        let commit = Commit(hash: "abc123", message: "Fix bug", author: nil, date: nil)

        let encoded = try JSONEncoder().encode(commit)
        let decoded = try JSONDecoder().decode(Commit.self, from: encoded)

        XCTAssertEqual(decoded.hash, "abc123")
        XCTAssertEqual(decoded.message, "Fix bug")
        XCTAssertNil(decoded.author)
        XCTAssertNil(decoded.date)
    }

    // MARK: - BranchInfo Tests

    func testBranchInfoCodableRoundTrip() throws {
        let branch = BranchInfo(
            name: "main",
            current: true,
            upstream: "origin/main",
            is_remote: false
        )

        let encoded = try JSONEncoder().encode(branch)
        let decoded = try JSONDecoder().decode(BranchInfo.self, from: encoded)

        XCTAssertEqual(decoded.name, "main")
        XCTAssertTrue(decoded.current)
        XCTAssertEqual(decoded.upstream, "origin/main")
        XCTAssertEqual(decoded.is_remote, false)
    }

    func testBranchInfoWithOptionalFieldsNil() throws {
        let branch = BranchInfo(name: "feature", current: false, upstream: nil, is_remote: nil)

        let encoded = try JSONEncoder().encode(branch)
        let decoded = try JSONDecoder().decode(BranchInfo.self, from: encoded)

        XCTAssertEqual(decoded.name, "feature")
        XCTAssertFalse(decoded.current)
        XCTAssertNil(decoded.upstream)
        XCTAssertNil(decoded.is_remote)
    }

    // MARK: - XcodeIssue Tests

    func testXcodeIssueCodableRoundTrip() throws {
        let issue = XcodeIssue(
            file: "/project/main.swift",
            line: 25,
            column: 10,
            message: "Use of unresolved identifier 'foo'",
            raw: "error: use of unresolved identifier 'foo'"
        )

        let encoded = try JSONEncoder().encode(issue)
        let decoded = try JSONDecoder().decode(XcodeIssue.self, from: encoded)

        XCTAssertEqual(decoded.file, "/project/main.swift")
        XCTAssertEqual(decoded.line, 25)
        XCTAssertEqual(decoded.column, 10)
        XCTAssertEqual(decoded.message, "Use of unresolved identifier 'foo'")
        XCTAssertEqual(decoded.raw, "error: use of unresolved identifier 'foo'")
    }

    func testXcodeIssueWithOptionalFieldsNil() throws {
        let issue = XcodeIssue(
            file: nil,
            line: nil,
            column: nil,
            message: "Build failed",
            raw: nil
        )

        let encoded = try JSONEncoder().encode(issue)
        let decoded = try JSONDecoder().decode(XcodeIssue.self, from: encoded)

        XCTAssertNil(decoded.file)
        XCTAssertNil(decoded.line)
        XCTAssertNil(decoded.column)
        XCTAssertEqual(decoded.message, "Build failed")
        XCTAssertNil(decoded.raw)
    }

    // MARK: - XcodeProjectRef Tests

    func testXcodeProjectRefCodableRoundTrip() throws {
        let ref = XcodeProjectRef(kind: "workspace", path: "/project/App.xcworkspace")

        let encoded = try JSONEncoder().encode(ref)
        let decoded = try JSONDecoder().decode(XcodeProjectRef.self, from: encoded)

        XCTAssertEqual(decoded.kind, "workspace")
        XCTAssertEqual(decoded.path, "/project/App.xcworkspace")
    }

    func testXcodeProjectRefProject() throws {
        let ref = XcodeProjectRef(kind: "project", path: "/project/App.xcodeproj")

        let encoded = try JSONEncoder().encode(ref)
        let decoded = try JSONDecoder().decode(XcodeProjectRef.self, from: encoded)

        XCTAssertEqual(decoded.kind, "project")
    }

    // MARK: - AskSupervisorData Tests

    func testAskSupervisorDataCodableRoundTrip() throws {
        let data = AskSupervisorData(
            question: "Should we proceed with this approach?",
            status: "pending"
        )

        let encoded = try JSONEncoder().encode(data)
        let decoded = try JSONDecoder().decode(AskSupervisorData.self, from: encoded)

        XCTAssertEqual(decoded.question, "Should we proceed with this approach?")
        XCTAssertEqual(decoded.status, "pending")
    }

    // MARK: - ToolArgumentError Tests

    func testToolArgumentErrorDescription() {
        let error = ToolArgumentError.missingRequired("path")

        XCTAssertEqual(error.errorDescription, "Missing required argument: path")
    }

    func testToolArgumentErrorIsLocalizedError() {
        let error: LocalizedError = ToolArgumentError.missingRequired("content")

        XCTAssertNotNil(error.errorDescription)
        XCTAssertTrue(error.errorDescription!.contains("content"))
    }

    // MARK: - makeSuccessEnvelope Tests

    func testMakeSuccessEnvelopeBasic() {
        let json = makeSuccessEnvelope(data: ["result": "success"])

        XCTAssertTrue(json.contains("\"ok\":true"))
        XCTAssertTrue(json.contains("\"result\""))
        XCTAssertTrue(json.contains("\"success\""))
    }

    func testMakeSuccessEnvelopeWithNextHint() {
        let hint = NextHint(suggested_cmd: "write_file", suggested_args: nil, reason: "Save the result")
        let json = makeSuccessEnvelope(data: ["done": true], next: hint)

        XCTAssertTrue(json.contains("\"ok\":true"))
        XCTAssertTrue(json.contains("\"suggested_cmd\""))
        XCTAssertTrue(json.contains("write_file"))
    }

    func testMakeSuccessEnvelopeWithMeta() {
        let meta = ToolResultMeta(truncated: true, warnings: ["Output truncated"])
        let json = makeSuccessEnvelope(data: ["items": [1, 2, 3]], meta: meta)

        XCTAssertTrue(json.contains("\"truncated\":true"))
        XCTAssertTrue(json.contains("Output truncated"))
    }

    func testMakeSuccessEnvelopeContainsMeta() {
        let json = makeSuccessEnvelope(data: "test")

        XCTAssertTrue(json.contains("meta"))
    }

    // MARK: - makeErrorEnvelope Tests

    func testMakeErrorEnvelopeBasic() {
        let json = makeErrorEnvelope(code: .fileNotFound, message: "File not found: test.txt")

        XCTAssertTrue(json.contains("\"ok\":false"))
        XCTAssertTrue(json.contains("FILE_NOT_FOUND"))
        XCTAssertTrue(json.contains("File not found: test.txt"))
    }

    func testMakeErrorEnvelopeWithDetails() {
        let json = makeErrorEnvelope(
            code: .invalidArgs,
            message: "Invalid argument",
            details: ["argument": "path", "expected": "string"]
        )

        XCTAssertTrue(json.contains("\"ok\":false"))
        XCTAssertTrue(json.contains("INVALID_ARGS"))
        XCTAssertTrue(json.contains("\"argument\""))
        XCTAssertTrue(json.contains("\"path\""))
    }

    func testMakeErrorEnvelopeWithNextHint() {
        let hint = NextHint(suggested_cmd: "list_files", suggested_args: nil, reason: "Check available files")
        let json = makeErrorEnvelope(code: .fileNotFound, message: "Missing file", next: hint)

        XCTAssertTrue(json.contains("list_files"))
        XCTAssertTrue(json.contains("Check available files"))
    }

    func testMakeErrorEnvelopeAllErrorCodes() {
        let codes: [ToolErrorCode] = [
            .invalidArgs, .fileNotFound, .notAFile, .notADirectory,
            .permissionDenied, .rangeOutOfBounds, .anchorNotFound,
            .patchApplyFailed, .conflict, .commandFailed
        ]

        for code in codes {
            let json = makeErrorEnvelope(code: code, message: "Test error")
            XCTAssertTrue(json.contains(code.rawValue), "Expected \(code.rawValue) in JSON")
            XCTAssertTrue(json.contains("\"ok\":false"))
        }
    }

    // MARK: - makeSuccessResult Tests

    func testMakeSuccessResultStructure() {
        let result = makeSuccessResult(
            toolName: "read_file",
            args: ["path": "/test.txt"],
            data: ["content": "Hello, World!"]
        )

        XCTAssertEqual(result.toolName, "read_file")
        XCTAssertFalse(result.isError)
        XCTAssertNil(result.signal)
        XCTAssertTrue(result.outputJSON.contains("\"ok\":true"))
        XCTAssertTrue(result.argumentsJSON.contains("path"))
    }

    func testMakeSuccessResultWithAllParameters() {
        let hint = NextHint(suggested_cmd: "parse_file", suggested_args: nil, reason: "Process content")
        let meta = ToolResultMeta(truncated: false, warnings: [])

        let result = makeSuccessResult(
            toolName: "download",
            args: ["url": "https://example.com"],
            data: ["downloaded": true],
            next: hint,
            meta: meta
        )

        XCTAssertEqual(result.toolName, "download")
        XCTAssertTrue(result.outputJSON.contains("parse_file"))
    }

    // MARK: - makeErrorResult Tests

    func testMakeErrorResultStructure() {
        let result = makeErrorResult(
            toolName: "write_file",
            args: ["path": "/readonly.txt"],
            code: .permissionDenied,
            message: "Cannot write to read-only file"
        )

        XCTAssertEqual(result.toolName, "write_file")
        XCTAssertTrue(result.isError)
        XCTAssertNil(result.signal)
        XCTAssertTrue(result.outputJSON.contains("\"ok\":false"))
        XCTAssertTrue(result.outputJSON.contains("PERMISSION_DENIED"))
    }

    func testMakeErrorResultWithDetails() {
        let result = makeErrorResult(
            toolName: "edit_file",
            args: ["path": "missing.swift"],
            code: .patchApplyFailed,
            message: "Edit failed",
            details: ["line": "5", "expected": "foo", "actual": "bar"]
        )

        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.outputJSON.contains("\"line\""))
        XCTAssertTrue(result.outputJSON.contains("\"expected\""))
    }

    // MARK: - makeSupervisorQuestionResult Tests

    func testMakeSupervisorQuestionResult() {
        let result = makeSupervisorQuestionResult(
            toolName: "ask_supervisor",
            args: ["question": "Approve deployment?"],
            question: "Approve deployment?"
        )

        XCTAssertEqual(result.toolName, "ask_supervisor")
        XCTAssertFalse(result.isError)
        XCTAssertEqual(result.signal, .supervisorQuestion("Approve deployment?"))
        XCTAssertTrue(result.outputJSON.contains("\"ok\":true"))
        XCTAssertTrue(result.outputJSON.contains("pending"))
    }

    // MARK: - encodeArgsToJSON Tests

    func testEncodeArgsToJSONBasic() {
        let args: [String: Any] = ["path": "/test.txt", "content": "Hello"]
        let json = encodeArgsToJSON(args)

        XCTAssertTrue(json.contains("path"))
        XCTAssertTrue(json.contains("/test.txt"))
        XCTAssertTrue(json.contains("content"))
        XCTAssertTrue(json.contains("Hello"))
    }

    func testEncodeArgsToJSONWithNumber() {
        let args: [String: Any] = ["count": 42, "enabled": true]
        let json = encodeArgsToJSON(args)

        XCTAssertTrue(json.contains("42"))
        XCTAssertTrue(json.contains("true"))
    }

    func testEncodeArgsToJSONEmptyArgs() {
        let args: [String: Any] = [:]
        let json = encodeArgsToJSON(args)

        XCTAssertEqual(json, "{}")
    }

    func testEncodeArgsToJSONSortedKeys() {
        let args: [String: Any] = ["z": 1, "a": 2, "m": 3]
        let json = encodeArgsToJSON(args)

        // Keys should be sorted
        let aIndex = json.range(of: "\"a\"")!.lowerBound
        let mIndex = json.range(of: "\"m\"")!.lowerBound
        let zIndex = json.range(of: "\"z\"")!.lowerBound

        XCTAssertLessThan(aIndex, mIndex)
        XCTAssertLessThan(mIndex, zIndex)
    }

    func testEncodeArgsToJSON_doesNotEscapeForwardSlashes() {
        let json = encodeArgsToJSON(["path": "a/b.js"])
        XCTAssertEqual(json, #"{"path":"a/b.js"}"#, "Slashes must stay literal (REC.3 / T21): \(json)")
        XCTAssertFalse(json.contains(#"\/"#), json)
    }

    func testTeamGenerationEnvelopesAndToolCallDataUtils_doNotEscapeForwardSlashes() {
        let genArgs = TeamGenerationEnvelopes.makeGenerationArgsJSON(taskDescription: "Fix a/b/c.swift")
        XCTAssertTrue(genArgs.contains("a/b/c.swift"), genArgs)
        XCTAssertFalse(genArgs.contains(#"\/"#), genArgs)

        let genError = TeamGenerationEnvelopes.makeErrorEnvelope(message: "Bad path a/b.swift")
        XCTAssertTrue(genError.contains("a/b.swift"), genError)
        XCTAssertFalse(genError.contains(#"\/"#), genError)

        let formatted = ToolCallDataUtils.formatJSON(#"{"path":"a/b.js"}"#)
        XCTAssertTrue(formatted.contains("a/b.js"), formatted)
        XCTAssertFalse(formatted.contains(#"\/"#), formatted)
    }

    // MARK: - Argument Extraction Helper Tests

    func testRequiredStringSuccess() throws {
        let args: [String: Any] = ["path": "/test.txt"]
        let value = try requiredString(args, "path")
        XCTAssertEqual(value, "/test.txt")
    }

    func testRequiredStringMissing() {
        let args: [String: Any] = [:]

        XCTAssertThrowsError(try requiredString(args, "path")) { error in
            XCTAssertTrue(error is ToolArgumentError)
            if case ToolArgumentError.missingRequired(let key) = error {
                XCTAssertEqual(key, "path")
            }
        }
    }

    func testRequiredStringWrongType() {
        let args: [String: Any] = ["path": 123]

        XCTAssertThrowsError(try requiredString(args, "path")) { error in
            // Present-but-mistyped must NOT report an omission: "Missing required
            // argument: path" sent the model hunting for a key it had just sent.
            XCTAssertEqual(
                (error as? ToolArgumentError)?.localizedDescription,
                "Argument 'path' must be a string; received a number")
        }
    }

    func testRequiredStringWrongType_namesEachJSONShape() {
        let cases: [(Any, String)] = [
            (123, "a number"),
            (1.5, "a number"),
            (["a"], "an array"),
            (["k": "v"], "an object"),
        ]
        for (value, expected) in cases {
            XCTAssertThrowsError(try requiredString(["x": value], "x")) { error in
                XCTAssertEqual(
                    (error as? ToolArgumentError)?.localizedDescription,
                    "Argument 'x' must be a string; received \(expected)",
                    "value: \(value)")
            }
        }
    }

    func testRequiredStringWrongType_jsonBooleanIsNamedBooleanNotNumber() throws {
        // JSON `true` bridges to an NSNumber that satisfies both `as? Bool` and
        // `as? Int`, so only the CoreFoundation type id separates the two.
        let parsed = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(#"{"x": true}"#.utf8)) as? [String: Any])
        XCTAssertThrowsError(try requiredString(parsed, "x")) { error in
            XCTAssertEqual(
                (error as? ToolArgumentError)?.localizedDescription,
                "Argument 'x' must be a string; received a boolean")
        }
    }

    /// The two arms of `jsonTypeName` no call site reaches: `NSNull` (which `requiredString`
    /// routes to `missingRequired` before ever naming a type) and a value JSON has no name
    /// for at all.
    func testJSONTypeName_coversNullAndTheUnnameable() {
        XCTAssertEqual(ToolArgumentError.jsonTypeName(of: NSNull()), "null")
        XCTAssertEqual(ToolArgumentError.jsonTypeName(of: Date()), "an unsupported value")
    }

    func testRequiredStringJSONNull_reportsMissingNotBadType() {
        // Symmetric with `requiredInt`: a nulled argument is an omission, not a
        // malformed value.
        XCTAssertThrowsError(try requiredString(["x": NSNull()], "x")) { error in
            XCTAssertEqual(
                (error as? ToolArgumentError)?.localizedDescription,
                "Missing required argument: x")
        }
    }

    func testOptionalStringPresent() {
        let args: [String: Any] = ["name": "test"]
        let value = optionalString(args, "name")
        XCTAssertEqual(value, "test")
    }

    func testOptionalStringMissing() {
        let args: [String: Any] = [:]
        let value = optionalString(args, "name")
        XCTAssertNil(value)
    }

    func testOptionalStringWrongType() {
        let args: [String: Any] = ["name": 42]
        let value = optionalString(args, "name")
        XCTAssertNil(value)
    }

    func testOptionalIntFromInt() {
        let args: [String: Any] = ["count": 42]
        let value = optionalInt(args, "count")
        XCTAssertEqual(value, 42)
    }

    func testOptionalIntFromDouble() {
        let args: [String: Any] = ["count": 42.0]
        let value = optionalInt(args, "count")
        XCTAssertEqual(value, 42)
    }

    func testOptionalIntMissing() {
        let args: [String: Any] = [:]
        let value = optionalInt(args, "count")
        XCTAssertNil(value)
    }

    func testRequiredIntFromInt() throws {
        let args: [String: Any] = ["line": 10]
        let value = try requiredInt(args, "line")
        XCTAssertEqual(value, 10)
    }

    func testRequiredIntFromDouble() throws {
        let args: [String: Any] = ["line": 10.5]
        let value = try requiredInt(args, "line")
        XCTAssertEqual(value, 10)
    }

    func testRequiredIntMissing() {
        let args: [String: Any] = [:]

        XCTAssertThrowsError(try requiredInt(args, "line")) { error in
            XCTAssertTrue(error is ToolArgumentError)
        }
    }

    func testOptionalBoolTrue() {
        let args: [String: Any] = ["enabled": true]
        let value = optionalBool(args, "enabled")
        XCTAssertTrue(value)
    }

    func testOptionalBoolFalse() {
        let args: [String: Any] = ["enabled": false]
        let value = optionalBool(args, "enabled")
        XCTAssertFalse(value)
    }

    func testOptionalBoolMissingUsesDefault() {
        let args: [String: Any] = [:]
        let value = optionalBool(args, "enabled", default: true)
        XCTAssertTrue(value)
    }

    func testOptionalBoolMissingDefaultFalse() {
        let args: [String: Any] = [:]
        let value = optionalBool(args, "enabled")
        XCTAssertFalse(value)
    }

    func testOptionalStringArrayPresent() {
        let args: [String: Any] = ["files": ["a.txt", "b.txt"]]
        let value = optionalStringArray(args, "files")
        XCTAssertEqual(value, ["a.txt", "b.txt"])
    }

    func testOptionalStringArrayMissing() {
        let args: [String: Any] = [:]
        let value = optionalStringArray(args, "files")
        XCTAssertNil(value)
    }

    func testRequiredStringArraySuccess() throws {
        let args: [String: Any] = ["paths": ["/a", "/b", "/c"]]
        let value = try requiredStringArray(args, "paths")
        XCTAssertEqual(value, ["/a", "/b", "/c"])
    }

    func testRequiredStringArrayMissing() {
        let args: [String: Any] = [:]

        XCTAssertThrowsError(try requiredStringArray(args, "paths")) { error in
            XCTAssertTrue(error is ToolArgumentError)
        }
    }

    func testRequiredStringArrayBareString_wrapsInArray() throws {
        // A one-element list emitted as a bare string is an emission quirk, not
        // a different intent — rejecting it read as "argument absent".
        let args: [String: Any] = ["paths": "not an array"]

        XCTAssertEqual(try requiredStringArray(args, "paths"), ["not an array"])
    }

    func testRequiredStringArrayWrongType() {
        // A value with no string reading at all still throws.
        let args: [String: Any] = ["paths": 5]

        XCTAssertThrowsError(try requiredStringArray(args, "paths"))
    }

    // MARK: - Edge Cases

    func testEmptyStringInArgs() throws {
        let args: [String: Any] = ["path": ""]
        let value = try requiredString(args, "path")
        XCTAssertEqual(value, "")
    }

    func testUnicodeInArgs() throws {
        let args: [String: Any] = ["message": "Hello 👋 World 🌍"]
        let value = try requiredString(args, "message")
        XCTAssertEqual(value, "Hello 👋 World 🌍")
    }

    func testSpecialCharactersInJSON() {
        let args: [String: Any] = ["content": "Line1\nLine2\tTabbed"]
        let json = encodeArgsToJSON(args)

        XCTAssertTrue(json.contains("\\n") || json.contains("Line1"))
    }

    func testLargeNumberInArgs() throws {
        let args: [String: Any] = ["bigNumber": Int.max]
        let value = try requiredInt(args, "bigNumber")
        XCTAssertEqual(value, Int.max)
    }

    // MARK: - __raw_input__ JSON Extraction

    func testRequiredStringExtractsFromRawInputJSON() throws {
        let args: [String: Any] = ["__raw_input__": "{\"question\":\"What color?\"}"]
        let value = try requiredString(args, "question")
        XCTAssertEqual(value, "What color?")
    }

    func testRequiredStringRawInputFallsBackToRawWhenKeyMissing() throws {
        let args: [String: Any] = ["__raw_input__": "{\"other\":\"value\"}"]
        let value = try requiredString(args, "other")
        XCTAssertEqual(value, "value")
    }

    func testRequiredStringRawInputFallsBackForNonJSON() throws {
        let args: [String: Any] = ["__raw_input__": "plain text question"]
        let value = try requiredString(args, "question")
        XCTAssertEqual(value, "plain text question")
    }

    func testRequiredStringRawInputExtractsNestedJSON() throws {
        let args: [String: Any] = ["__raw_input__": "{\"question\":\"Hello world\",\"extra\":123}"]
        let value = try requiredString(args, "question")
        XCTAssertEqual(value, "Hello world")
    }

    func testMakeExecutorHandlerErrorResult_emitsExpectedDiscriminatorAndToolField() {
        let unauthorized = makeExecutorHandlerErrorResult(
            .toolNotAuthorized, toolName: "create_artifact", args: ["name": "a/b"], message: "No deliverables"
        )
        XCTAssertTrue(unauthorized.isError)
        XCTAssertEqual(unauthorized.toolName, "create_artifact")
        let unauthorizedJSON = JSONUtilities.parseJSONDictionary(unauthorized.outputJSON)
        XCTAssertEqual(unauthorizedJSON?["error"] as? String, "tool_not_authorized")
        XCTAssertEqual(unauthorizedJSON?["tool"] as? String, "create_artifact")
        XCTAssertEqual(unauthorizedJSON?["message"] as? String, "No deliverables")
        XCTAssertFalse(unauthorized.argumentsJSON.contains(#"\/"#))

        let planRequired = makeExecutorHandlerErrorResult(
            .planRequired, toolName: "bash", args: [:], message: "Record plan first"
        )
        XCTAssertTrue(planRequired.isError)
        let planJSON = JSONUtilities.parseJSONDictionary(planRequired.outputJSON)
        XCTAssertEqual(planJSON?["error"] as? String, "plan_required")
        XCTAssertEqual(planJSON?["tool"] as? String, "bash")
        XCTAssertEqual(planJSON?["message"] as? String, "Record plan first")
    }
}
