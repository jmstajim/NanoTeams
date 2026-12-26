import XCTest

@testable import NanoTeams

/// Direct corner-case coverage for the pure helpers extracted into
/// `TeamConfigParser` that had **no dedicated unit tests** before the
/// extraction: `describeDecodingError`, `extractInnerTeamConfig`, and
/// `reUnescapeInnerJSON`.
///
/// The rest of the parser's surface — `decodeTeamConfig` / `extractJSONObject`
/// / the repair chain / `mergeMisplacedSiblings` / the sibling-merge counter —
/// is already exercised by `TeamGenerationServiceTests`, which was repointed to
/// `TeamConfigParser` when the parser was split out of `TeamGenerationService`.
final class TeamConfigParserTests: XCTestCase {

    /// Minimal `CodingKey` for hand-building `DecodingError.Context` values.
    private struct TestKey: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    // MARK: - describeDecodingError

    func testDescribeDecodingError_typeMismatch_namesTypePathAndDebugDescription() {
        let context = DecodingError.Context(
            codingPath: [TestKey(stringValue: "roles")!],
            debugDescription: "expected an array"
        )
        let message = TeamConfigParser.describeDecodingError(DecodingError.typeMismatch([String].self, context))
        XCTAssertTrue(message.contains("Type mismatch"), message)
        XCTAssertTrue(message.contains("roles"), "must name the coding path: \(message)")
        XCTAssertTrue(message.contains("expected an array"), "must carry debugDescription: \(message)")
    }

    func testDescribeDecodingError_keyNotFound_namesMissingKey() {
        let context = DecodingError.Context(codingPath: [], debugDescription: "no value associated")
        let message = TeamConfigParser.describeDecodingError(
            DecodingError.keyNotFound(TestKey(stringValue: "name")!, context))
        XCTAssertTrue(message.contains("Key not found: name"), message)
    }

    func testDescribeDecodingError_valueNotFound_namesTypeAndPath() {
        let context = DecodingError.Context(
            codingPath: [TestKey(stringValue: "supervisor_requires")!],
            debugDescription: "null where String expected"
        )
        let message = TeamConfigParser.describeDecodingError(DecodingError.valueNotFound(String.self, context))
        XCTAssertTrue(message.contains("Value not found"), message)
        XCTAssertTrue(message.contains("supervisor_requires"), message)
    }

    func testDescribeDecodingError_dataCorrupted_emptyPath_omitsPathSegment() {
        let context = DecodingError.Context(codingPath: [], debugDescription: "bad enum value")
        let message = TeamConfigParser.describeDecodingError(DecodingError.dataCorrupted(context))
        XCTAssertTrue(message.contains("Data corrupted"), message)
        XCTAssertTrue(message.contains("bad enum value"), message)
        XCTAssertFalse(message.contains(" at `"),
                       "empty codingPath must omit the ` at path` segment: \(message)")
    }

    func testDescribeDecodingError_nestedPath_joinsSegmentsWithDots() {
        let context = DecodingError.Context(
            codingPath: [TestKey(stringValue: "roles")!, TestKey(stringValue: "tools")!],
            debugDescription: "x"
        )
        let message = TeamConfigParser.describeDecodingError(DecodingError.dataCorrupted(context))
        XCTAssertTrue(message.contains("roles.tools"), "nested path must join with dots: \(message)")
    }

    func testDescribeDecodingError_nonDecodingError_fallsBackToLocalizedDescription() {
        struct Boom: LocalizedError { var errorDescription: String? { "kaboom" } }
        XCTAssertEqual(TeamConfigParser.describeDecodingError(Boom()), "kaboom")
    }

    // MARK: - extractInnerTeamConfig

    func testExtractInnerTeamConfig_objectForm_returnsInnerVerbatim() {
        let input = #"{"team_config":{"name":"X","roles":[]}}"#
        XCTAssertEqual(
            TeamConfigParser.extractInnerTeamConfig(from: input),
            #"{"name":"X","roles":[]}"#
        )
    }

    func testExtractInnerTeamConfig_stringForm_unescapesInner() {
        // Inner JSON is string-encoded with escaped quotes (`\"`); the extractor
        // brace-walks past the escapes, then JSON-string-unescapes the captured span.
        let input = #"{"team_config":"{\"name\":\"X\"}"}"#
        XCTAssertEqual(TeamConfigParser.extractInnerTeamConfig(from: input), #"{"name":"X"}"#)
    }

    func testExtractInnerTeamConfig_nestedBraces_capturesWholeObject() {
        let input = #"{"team_config":{"a":{"b":1},"c":2}}"#
        XCTAssertEqual(
            TeamConfigParser.extractInnerTeamConfig(from: input),
            #"{"a":{"b":1},"c":2}"#
        )
    }

    func testExtractInnerTeamConfig_noTeamConfigKey_returnsNil() {
        XCTAssertNil(TeamConfigParser.extractInnerTeamConfig(from: #"{"name":"X","roles":[]}"#))
    }

    func testExtractInnerTeamConfig_unbalancedBraces_returnsNil() {
        // Opening `{` with no matching close — the brace walk runs off the end.
        XCTAssertNil(TeamConfigParser.extractInnerTeamConfig(from: #"{"team_config":{"name":"X""#))
    }

    // MARK: - reUnescapeInnerJSON

    func testReUnescape_unescapesEscapedQuotes() {
        // input:  \"x\"   →   "x"
        XCTAssertEqual(TeamConfigParser.reUnescapeInnerJSON("\\\"x\\\""), "\"x\"")
    }

    func testReUnescape_unescapesWhitespaceAndSlashEscapes() {
        XCTAssertEqual(TeamConfigParser.reUnescapeInnerJSON("a\\nb"), "a\nb")
        XCTAssertEqual(TeamConfigParser.reUnescapeInnerJSON("a\\tb"), "a\tb")
        XCTAssertEqual(TeamConfigParser.reUnescapeInnerJSON("a\\rb"), "a\rb")
        XCTAssertEqual(TeamConfigParser.reUnescapeInnerJSON("path\\/to"), "path/to")
    }

    func testReUnescape_collapsesDoubleBackslash() {
        // input: a\\b (a, backslash, backslash, b)  →  a\b
        XCTAssertEqual(TeamConfigParser.reUnescapeInnerJSON("a\\\\b"), "a\\b")
    }

    func testReUnescape_noEscapes_returnsInputUnchanged() {
        XCTAssertEqual(TeamConfigParser.reUnescapeInnerJSON("plain text 123"), "plain text 123")
        XCTAssertEqual(TeamConfigParser.reUnescapeInnerJSON(""), "")
    }

    // MARK: - extractJSONObject — fenced / raw / trailing junk

    func testExtractJSONObject_fencedJSONBlock_extractsInner() {
        let input = "Here is the team:\n```json\n{\"name\":\"X\"}\n```\nDone."
        XCTAssertEqual(TeamConfigParser.extractJSONObject(from: input), "{\"name\":\"X\"}")
    }

    func testExtractJSONObject_plainFencedBlock_extractsInner() {
        let input = "```\n{\"name\":\"X\"}\n```"
        XCTAssertEqual(TeamConfigParser.extractJSONObject(from: input), "{\"name\":\"X\"}")
    }

    func testExtractJSONObject_rawObjectInProse_extractsFirstBalanced() {
        XCTAssertEqual(
            TeamConfigParser.extractJSONObject(from: "prose {\"a\":1} trailing junk"),
            "{\"a\":1}"
        )
    }

    func testExtractJSONObject_bracesInsideStrings_doNotPerturbDepth() {
        XCTAssertEqual(
            TeamConfigParser.extractJSONObject(from: #"{"a":"}{ braces in string","b":1}"#),
            #"{"a":"}{ braces in string","b":1}"#
        )
    }

    func testExtractJSONObject_noObject_returnsNil() {
        XCTAssertNil(TeamConfigParser.extractJSONObject(from: ""))
        XCTAssertNil(TeamConfigParser.extractJSONObject(from: "no json here at all"))
    }

    // MARK: - extractJSONObject — truncation salvage (depth boundary ≤ 3)

    func testExtractJSONObject_truncatedDepth1_salvagedWithOneCloser() {
        XCTAssertEqual(TeamConfigParser.extractJSONObject(from: "{\"a\":1"), "{\"a\":1}")
    }

    func testExtractJSONObject_truncatedDepth2_salvaged() {
        XCTAssertEqual(
            TeamConfigParser.extractJSONObject(from: "{\"a\":{\"b\":1"),
            "{\"a\":{\"b\":1}}"
        )
    }

    func testExtractJSONObject_truncatedDepth3_salvaged_atBoundary() {
        XCTAssertEqual(
            TeamConfigParser.extractJSONObject(from: "{\"a\":{\"b\":{\"c\":1"),
            "{\"a\":{\"b\":{\"c\":1}}}"
        )
    }

    func testExtractJSONObject_truncatedDepth4_exceedsSalvageCap_returnsNil() {
        // depth 4 > maxSalvageDepth (3) → too garbled to safely synthesize closers.
        XCTAssertNil(TeamConfigParser.extractJSONObject(from: "{\"a\":{\"b\":{\"c\":{\"d\":1"))
    }

    func testExtractJSONObject_truncatedAfterLastClose_dropsTrailingJunk() {
        // Stream ended mid-envelope after a complete inner object — salvage truncates
        // at the last observed `}` and pads, dropping the partial tail.
        XCTAssertEqual(
            TeamConfigParser.extractJSONObject(from: "{\"a\":{\"b\":1} garb"),
            "{\"a\":{\"b\":1}}"
        )
    }

    // MARK: - repairMissingArrayClose

    func testRepairMissingArrayClose_droppedInnerArrayClose_isRepaired() {
        // `["x"}]` should have been `["x"]}]` — the inner array's `]` was dropped.
        let buggy = #"{"items":[{"tags":["x"}]}"#
        XCTAssertEqual(
            TeamConfigParser.repairMissingArrayClose(buggy),
            #"{"items":[{"tags":["x"]}]}"#
        )
    }

    func testRepairMissingArrayClose_noPattern_returnsNil() {
        XCTAssertNil(TeamConfigParser.repairMissingArrayClose(#"{"a":1}"#))
    }

    func testRepairMissingArrayClose_legitimateArrayOfObjects_returnsNil() {
        // `[{"a":"b"}]` is valid; injecting `]` would BREAK it, so no candidate
        // parses → nil (the repair must not corrupt already-valid JSON).
        XCTAssertNil(TeamConfigParser.repairMissingArrayClose(#"{"k":[{"a":"b"}]}"#))
    }

    // MARK: - repairStructuralCloserDrop (qwen3.5-35b-a3b single-dropped-closer)

    func testRepairStructuralCloserDrop_typeA_droppedObjectClose_isRepaired() {
        // The last array element's `}` was dropped (`]]` where `]}]` expected),
        // with a compensating extra `}` at the very end (count balances, position
        // is wrong). Verbatim shape from qwen3.5-35b-a3b `chat-only`.
        let buggy = #"{"roles":[{"t":["x"]],"s":[]}}"#
        XCTAssertEqual(
            TeamConfigParser.repairStructuralCloserDrop(buggy),
            #"{"roles":[{"t":["x"]}],"s":[]}"#
        )
    }

    func testRepairStructuralCloserDrop_typeB_droppedArrayClose_beforeStrayKey_isRepaired() {
        // The `roles` array's `]` was dropped: a sibling key sits inside the
        // still-open array (`},"s":` where `}],"s":` expected), plus a
        // compensating trailing `}`. Verbatim shape from `build-claude-5`.
        let buggy = #"{"roles":[{"a":1},"s":2}}"#
        XCTAssertEqual(
            TeamConfigParser.repairStructuralCloserDrop(buggy),
            #"{"roles":[{"a":1}],"s":2}"#
        )
    }

    func testRepairStructuralCloserDrop_subsumesMissingArrayClose() {
        // The R4 `"}]` case (`}` while an array is open) is ALSO covered by the
        // general repair → insert `]`. (repairMissingArrayClose still runs first
        // in the chain; this documents the generalization.)
        let buggy = #"{"items":[{"tags":["x"}]}"#
        XCTAssertEqual(
            TeamConfigParser.repairStructuralCloserDrop(buggy),
            #"{"items":[{"tags":["x"]}]}"#
        )
    }

    func testRepairStructuralCloserDrop_validObject_returnsNil() {
        XCTAssertNil(TeamConfigParser.repairStructuralCloserDrop(#"{"a":1,"b":[1,2]}"#))
    }

    func testRepairStructuralCloserDrop_validNestedArrays_returnsNil() {
        // `]]` closing genuinely-nested arrays must NOT read as a dropped `}`.
        XCTAssertNil(TeamConfigParser.repairStructuralCloserDrop(#"{"k":[["a"],["b"]]}"#))
    }

    func testRepairStructuralCloserDrop_validArrayOfObjects_returnsNil() {
        XCTAssertNil(TeamConfigParser.repairStructuralCloserDrop(#"{"k":[{"a":"b"}]}"#))
    }

    func testRepairStructuralCloserDrop_legitObjectThenSiblingKey_returnsNil() {
        // `]},"b"` is valid when a nested object holding an array closes before a
        // sibling key — the repair must not fire on it.
        XCTAssertNil(TeamConfigParser.repairStructuralCloserDrop(#"{"outer":{"a":[1]},"b":2}"#))
    }

    func testRepairStructuralCloserDrop_structuralCharsInsideStrings_returnsNil() {
        // Brackets/braces/colons/commas inside string values must not perturb the stack.
        XCTAssertNil(TeamConfigParser.repairStructuralCloserDrop(#"{"p":"a[b]{c}:d,e","q":[1]}"#))
    }

    // MARK: - repairStructuralCloserDrop — degenerate & boundary inputs

    func testRepairStructuralCloserDrop_emptyString_returnsNil() {
        XCTAssertNil(TeamConfigParser.repairStructuralCloserDrop(""))
    }

    func testRepairStructuralCloserDrop_nonJSONText_returnsNil() {
        XCTAssertNil(TeamConfigParser.repairStructuralCloserDrop("not json at all"))
    }

    func testRepairStructuralCloserDrop_truncatedOpen_returnsNil() {
        // Pure EOF truncation (unclosed, no mid-string mismatch) is
        // scanBalancedObject's salvage job — this repair must decline, not guess.
        XCTAssertNil(TeamConfigParser.repairStructuralCloserDrop(#"{"a":[1"#))
    }

    func testRepairStructuralCloserDrop_loneCloser_returnsNil() {
        XCTAssertNil(TeamConfigParser.repairStructuralCloserDrop("}"))
        XCTAssertNil(TeamConfigParser.repairStructuralCloserDrop("]"))
    }

    func testRepairStructuralCloserDrop_typeA_noCompensatingBrace_isRepaired() {
        // Dropped role `}` with NO extra trailing brace (brace count already off
        // by one) — scanBalancedObject closes cleanly after the single insertion.
        let buggy = #"{"roles":[{"t":1]}"#
        XCTAssertEqual(
            TeamConfigParser.repairStructuralCloserDrop(buggy),
            #"{"roles":[{"t":1}]}"#
        )
    }

    func testRepairStructuralCloserDrop_twoDrops_failsClosed_returnsNil() {
        // Two independent dropped closers can't be fixed by a single insertion, so
        // the candidate still fails to parse → nil (never a half-repaired result).
        XCTAssertNil(TeamConfigParser.repairStructuralCloserDrop(#"{"roles":[{"a":[1]],"b":[{"c":2]]}}"#))
    }

    func testRepairStructuralCloserDrop_escapedQuoteWithStructuralChars_returnsNil() {
        // Escaped quote inside a string value that itself contains `]}:,` must not
        // desync the stack — guards the isEscaped branch.
        XCTAssertNil(TeamConfigParser.repairStructuralCloserDrop(#"{"a":"x\"]}:,y","b":[1]}"#))
    }

    func testRepairStructuralCloserDrop_deeplyNestedValid_returnsNil() {
        XCTAssertNil(TeamConfigParser.repairStructuralCloserDrop(#"{"a":[[[1]]],"b":{"c":[{"d":2}]}}"#))
    }

    func testRepairStructuralCloserDrop_colonInObjectInsideArray_returnsNil() {
        // The `:` in `{"k":"v"}` sits while top-of-stack is the object, NOT the
        // array — must not trip the Type-B `:`-while-array rule.
        XCTAssertNil(TeamConfigParser.repairStructuralCloserDrop(#"{"list":[{"k":"v"},{"k2":"v2"}]}"#))
    }

    // MARK: - repairUnescapedInteriorQuotes

    func testRepairUnescapedInteriorQuotes_escapesInteriorQuotes() {
        let buggy = #"{"a":"he said "hi" ok"}"#
        XCTAssertEqual(
            TeamConfigParser.repairUnescapedInteriorQuotes(buggy),
            #"{"a":"he said \"hi\" ok"}"#
        )
    }

    func testRepairUnescapedInteriorQuotes_validInput_unchanged() {
        let valid = #"{"a":"b","c":1}"#
        XCTAssertEqual(TeamConfigParser.repairUnescapedInteriorQuotes(valid), valid)
    }

    func testRepairUnescapedInteriorQuotes_alreadyEscaped_preserved() {
        // Backslash before the quote → treated as escaped, not a close.
        let already = #"{"a":"x \" y"}"#
        XCTAssertEqual(TeamConfigParser.repairUnescapedInteriorQuotes(already), already)
    }

    // MARK: - Why there is no trailing-comma repair

    /// A trailing comma is the single most common LLM JSON defect, and this parser has NO
    /// repair for it — deliberately. `JSONSerialization` accepts them, and
    /// `decodeFromConfigDict` re-serialises the dictionary before the strict `JSONDecoder`
    /// ever sees the model's bytes, so such a repair could not fire; it would only add two
    /// full-string passes to a path that has already failed six repairs for some OTHER
    /// reason. That immunity is undocumented and incidental, which is exactly why it is
    /// pinned rather than assumed.
    ///
    /// When this goes red, Foundation has tightened and the repair becomes load-bearing.
    /// Add it back composed with the STRUCTURAL repairs (`repairMissingArrayClose`,
    /// `repairStructuralCloserDrop`), not only with `s`/`repaired` — a payload carrying a
    /// dropped closer AND a trailing comma is a shape gemma-4-e4b actually emits.
    func testJSONSerialization_toleratesTrailingCommas() throws {
        for text in [#"{"a":1,}"#, #"[1,2,]"#, #"{"a":[1,],"b":2,}"#, #"{"a":1,   }"#] {
            let data = try XCTUnwrap(text.data(using: .utf8))
            XCTAssertNoThrow(try JSONSerialization.jsonObject(with: data), text)
        }
    }

    /// End-to-end form of the same assumption, through the parser's own entry point.
    func testParse_trailingCommaConfig_decodesWithoutAnyRepair() throws {
        let config = """
        {"name":"T","description":"d","roles":[{"name":"Eng","prompt":"p",\
        "produces_artifacts":["Code"],"requires_artifacts":["Supervisor Task"],"tools":[],}],\
        "artifacts":[{"name":"Code","description":"c"},],"supervisor_requires":["Code"],}
        """
        let build = try TeamConfigParser.decodeTeamConfig(from: config)
        XCTAssertEqual(build.team.name, "T")
    }

    // MARK: - Empty role prompt, end to end

    /// The DTO's non-empty `prompt` guard is only worth having if the message
    /// REACHES the model, and the hop that decides it is not the one the unit
    /// test exercises: `decodeFromConfigDict` calls `describeDecodingError` at
    /// the throw site and stuffs the result into
    /// `GenerationError.invalidResponse`, and the corrective retry in
    /// `TeamGenerationService.generate` then calls `describeDecodingError` AGAIN
    /// on that wrapper — where it falls through to `localizedDescription`. So the
    /// coding path survives only because the FIRST describe ran. Pin the string
    /// the model actually receives, not the intermediate.
    ///
    /// RED: remove the DTO guard → no error at all; `decodeTeamConfig` returns a
    /// team whose second role ships with empty `{roleGuidance}`. (It is still named
    /// "Beta" — this fixture declares the name. The literal "Role" fallback needs
    /// the name ABSENT too, which is the incident shape pinned separately by
    /// `testDecodeTeamConfig_emptyPromptAndNoName_isTheReportedIncidentShape`.)
    /// RED: throw a bare `dataCorrupted` with an empty `codingPath` → the field
    /// assertion still passes (the debugDescription itself begins "`prompt`"), and
    /// the INDEX assertion is the one that reds — which is the half the retry
    /// cannot reconstruct.
    func testDecodeTeamConfig_emptyRolePrompt_reportsTheFieldAndIndexToTheModel() {
        let payload = """
        {"team_config":{"name":"T","description":"d",
        "roles":[
          {"name":"Alpha","prompt":"ok","produces_artifacts":["X"],"requires_artifacts":["Supervisor Task"]},
          {"name":"Beta","prompt":"","produces_artifacts":["Y"],"requires_artifacts":["X"]}
        ],
        "artifacts":[{"name":"X","description":"x"},{"name":"Y","description":"y"}],
        "supervisor_requires":["Y"]}}
        """
        XCTAssertThrowsError(try TeamConfigParser.decodeTeamConfig(from: payload)) { error in
            // This is the string the retry hands back: `describeDecodingError` on
            // the WRAPPER falls through to `localizedDescription`.
            let asRetrySeesIt = TeamConfigParser.describeDecodingError(error)
            XCTAssertTrue(asRetrySeesIt.contains("prompt"), "got \(asRetrySeesIt)")
            XCTAssertTrue(asRetrySeesIt.contains("1"), "must name role index 1 — got \(asRetrySeesIt)")
            XCTAssertTrue(
                asRetrySeesIt.contains("must not be empty"),
                "must carry the DTO's own debugDescription — got \(asRetrySeesIt)")
        }
    }

    /// The reported incident shape: `name` ABSENT and `prompt` empty together.
    /// The name fallback reads the prompt, so before the guard this decoded into a
    /// role literally called "Role" carrying no guidance — which then ran. Nothing
    /// in the change covered both halves at once until the review pointed out that
    /// the fixture above declares its names.
    ///
    /// RED: remove the DTO guard → this decodes, and the assertion below shows the
    /// team that used to ship.
    func testDecodeTeamConfig_emptyPromptAndNoName_isTheReportedIncidentShape() {
        let payload = """
        {"team_config":{"name":"T","description":"d",
        "roles":[{"prompt":"","produces_artifacts":["X"],"requires_artifacts":["Supervisor Task"]}],
        "artifacts":[{"name":"X","description":"x"}],
        "supervisor_requires":["X"]}}
        """
        XCTAssertThrowsError(try TeamConfigParser.decodeTeamConfig(from: payload)) { error in
            let described = TeamConfigParser.describeDecodingError(error)
            XCTAssertTrue(described.contains("prompt"), "got \(described)")
            XCTAssertFalse(
                described.contains("Role"),
                "the failure must name the FIELD, not the synthesized placeholder name — got \(described)")
        }
    }

    /// Control: the surrounding payload is well-formed, so the throw above is
    /// attributable to the empty prompt and nothing else.
    func testDecodeTeamConfig_sameShapeWithARealPrompt_decodes() throws {
        let payload = """
        {"team_config":{"name":"T","description":"d",
        "roles":[
          {"name":"Alpha","prompt":"ok","produces_artifacts":["X"],"requires_artifacts":["Supervisor Task"]},
          {"name":"Beta","prompt":"also ok","produces_artifacts":["Y"],"requires_artifacts":["X"]}
        ],
        "artifacts":[{"name":"X","description":"x"},{"name":"Y","description":"y"}],
        "supervisor_requires":["Y"]}}
        """
        let build = try TeamConfigParser.decodeTeamConfig(from: payload)
        XCTAssertEqual(build.team.roles.count, 3, "Supervisor + Alpha + Beta")
    }

    // MARK: - repairUnclosedTopLevel (the config's own final bracket)

    /// The brace-only EOF salvage in `scanBalancedObject` truncates at the last `}` it saw
    /// and pads braces, so a document whose ARRAY is the last thing closed comes back as
    /// `{"roles":[{"n":"A"}}` and fails. Reading what was actually opened fixes it.
    ///
    /// RED: build the candidate with `insertingDroppedCloser` instead → that scan looks for a
    /// contradiction INSIDE the document, finds none here, and returns nil.
    func testRepairUnclosedTopLevel_aConfigMissingOnlyItsOwnBrace_isRepaired() {
        XCTAssertEqual(
            TeamConfigParser.repairUnclosedTopLevel(#"{"roles":[{"n":"A"}]"#),
            #"{"roles":[{"n":"A"}]}"#)
    }

    /// More than the frame open is an emission the model abandoned, not a bracket it
    /// miscounted: padding it would build a team out of the roles that happened to arrive.
    func testRepairUnclosedTopLevel_aConfigAbandonedMidArray_isRefused() {
        XCTAssertNil(TeamConfigParser.repairUnclosedTopLevel(#"{"roles":[{"n":"A"}"#))
        XCTAssertNil(TeamConfigParser.repairUnclosedTopLevel(#"{"roles":[{"n":"#))
    }

    /// A balanced document is never touched, and neither is one this repair cannot make parse
    /// — the adoption test is the parse, here as at every other rung.
    func testRepairUnclosedTopLevel_leavesBalancedAndUnparsableInputAlone() {
        XCTAssertNil(TeamConfigParser.repairUnclosedTopLevel(#"{"roles":[{"n":"A"}]}"#))
        XCTAssertNil(TeamConfigParser.repairUnclosedTopLevel(#"{"n":tru"#))
        XCTAssertNil(TeamConfigParser.repairUnclosedTopLevel(""))
    }

    /// End to end, on the shape the brace-only salvage cannot reach: the last thing the model
    /// closed is an ARRAY, so `scanBalancedObject` truncates at the `}` before it and pads a
    /// candidate that does not parse. A config whose final field is a list — which is the
    /// usual shape, `supervisor_requires` last — has exactly this tail.
    ///
    /// RED: delete both `repairUnclosedTopLevel` rungs from `parseDictionaryStripping` → the
    /// chain runs out and the config is refused.
    func testAConfigEndingOnAnArray_missingOnlyItsOwnBrace_decodesThroughTheChain() throws {
        let payload = """
        {"name":"T","description":"d","roles":[{"name":"Alpha","prompt":"ok","produces_artifacts":["X"],"requires_artifacts":["Supervisor Task"]}],"artifacts":[{"name":"X","description":"x"}],"supervisor_requires":["X"]
        """
        let build = try TeamConfigParser.decodeTeamConfig(from: payload)
        XCTAssertEqual(build.team.roles.count, 2, "Supervisor + Alpha")
    }
}
