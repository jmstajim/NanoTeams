import XCTest
@testable import NanoTeams

/// The sentence a zero-hit content search carries in `meta.warnings` (playbook R1.8.7 — an empty
/// result must be STATED). Pinned as a pure function because the branches it distinguishes are
/// exactly the ones the envelope renders identically: an empty `matches: []` is the same array
/// whether the glob admitted no file, every candidate was unreadable, or the tree genuinely holds
/// no such line — and the three have three different repairs.
///
/// Behaviour through the real envelope (which searches carry it, which do not) is pinned by
/// `SearchToolPlainParityTests`; this file pins the WORDING.
final class SearchEmptyResultNoticeTests: XCTestCase {

    private func notice(
        fileGlob: String? = nil,
        scopedPaths: [String]? = nil,
        filesRead: Int = 0,
        candidates: Int = 0,
        skippedCount: Int = 0,
        binaryCount: Int = 0,
        filenameMatchCount: Int = 0,
        query: String? = nil,
        mode: SearchMode = .substring
    ) -> String {
        SearchExecutor.emptyContentNotice(
            fileGlob: fileGlob,
            scopedPaths: scopedPaths,
            filesRead: filesRead,
            candidates: candidates,
            skippedCount: skippedCount,
            binaryCount: binaryCount,
            filenameMatchCount: filenameMatchCount,
            query: query,
            mode: mode
        )
    }

    // MARK: - The three shapes of "nothing"

    func testNotice_filesWereRead_saysHowMany() {
        XCTAssertEqual(notice(filesRead: 37, candidates: 37),
                       "no line matched in 37 files searched")
    }

    /// Singular, because "1 files" reads as a formatting bug and a model that distrusts the
    /// sentence stops acting on it.
    func testNotice_oneFile_isSingular() {
        XCTAssertEqual(notice(filesRead: 1, candidates: 1),
                       "no line matched in 1 file searched")
    }

    /// A glob that admitted nothing is not a statement about the corpus. Naming the glob back is
    /// what lets the model repair the call instead of re-spelling the query.
    func testNotice_globAdmittedNothing_namesTheGlob() {
        XCTAssertEqual(notice(fileGlob: "*.kt"),
                       "no file was searched: nothing matching file_glob '*.kt'")
    }

    func testNotice_pathsScopeHeldNothing_namesThePaths() {
        XCTAssertEqual(notice(scopedPaths: ["Sources", "Docs"]),
                       "no file was searched: nothing under Sources, Docs")
    }

    func testNotice_wholeFolderHeldNothingReadable_saysSo() {
        XCTAssertEqual(notice(), "no file was searched: the work folder holds no readable file")
    }

    /// Candidates existed but none could be read — distinct from "the glob matched nothing",
    /// because here the file names are right and the CONTENT was unavailable.
    func testNotice_everyCandidateSkipped_separatesScopeFromReadability() {
        XCTAssertEqual(
            notice(fileGlob: "*.png", candidates: 12, binaryCount: 12),
            "no file could be searched matching file_glob '*.png'; 12 files skipped as binary"
        )
    }

    // MARK: - Clauses that point back into the same envelope

    /// The skipped files are listed one field over. A model told only "no match" re-runs the
    /// search; told "2 could not be read", it opens them.
    func testNotice_unreadableFiles_pointAtSkippedFiles() {
        XCTAssertEqual(
            notice(filesRead: 5, candidates: 7, skippedCount: 2),
            "no line matched in 5 files searched; 2 files could not be read — see skipped_files"
        )
    }

    /// Content empty, names matched: the answer is already in the envelope.
    func testNotice_nameHits_pointAtFilenameMatches() {
        XCTAssertEqual(
            notice(filesRead: 9, candidates: 9, filenameMatchCount: 1),
            "no line matched in 9 files searched; 1 file matched by name instead — see filename_matches"
        )
    }

    /// Every clause is conditional — a plain empty search pays for one sentence, not a form with
    /// blank fields.
    func testNotice_quietFactsAreOmitted() {
        let plain = notice(filesRead: 4, candidates: 4)

        XCTAssertFalse(plain.contains("skipped_files"))
        XCTAssertFalse(plain.contains("binary"))
        XCTAssertFalse(plain.contains("filename_matches"))
        XCTAssertFalse(plain.contains("file_glob"))
    }

    /// Both scope levers at once, in the order the caller passed them.
    func testNotice_globAndPaths_appearTogether() {
        XCTAssertEqual(
            notice(fileGlob: "*.swift", scopedPaths: ["Sources"], filesRead: 3, candidates: 3),
            "no line matched in 3 files searched matching file_glob '*.swift' under Sources"
        )
    }

    /// An empty `paths` array is not a scope — it is the absence of one, and claiming otherwise
    /// would print a dangling "under ".
    func testNotice_emptyPathsArray_isNotAScope() {
        XCTAssertEqual(notice(scopedPaths: []),
                       "no file was searched: the work folder holds no readable file")
    }

    // MARK: - Query-shape diagnostics (5-tier priority, Playbook-safe wording)

    func testNotice_tier1_multilineRegexPattern() {
        for q in ["foo\\nbar", "foo\nbar", "(?s)foo.*bar"] {
            let text = notice(filesRead: 5, candidates: 5, query: q, mode: .regex)
            XCTAssertTrue(
                text.hasSuffix("search scans one line at a time so multi-line patterns with \\n never match — split into single-line queries"),
                "expected tier 1 hint for \(q), got: \(text)")
        }
        // Normal single-line regex gets no extra hint.
        XCTAssertEqual(
            notice(filesRead: 5, candidates: 5, query: "foo|bar", mode: .regex),
            "no line matched in 5 files searched")
    }

    func testNotice_tier2_regexSyntaxInSubstringMode() {
        let triggers = ["foo|bar", "^func", "end$", "foo.*bar", "line\\d+", "\\bword", "\\w+", "a\\s+b", "[a-z]+", "[0-9]", "[^a]"]
        for q in triggers {
            let text = notice(filesRead: 4, candidates: 4, query: q, mode: .substring)
            XCTAssertTrue(
                text.hasSuffix("query ran as a literal substring — pass mode: \"regex\" to interpret regex syntax"),
                "expected tier 2 hint for '\(q)', got: \(text)")
        }
    }

    func testNotice_tier2_doesNotFalsePositiveOnOrdinaryCodeSyntax() {
        // Bare `(`, `[`, CSS `[data-id]`, dots, and `$0` must NOT trigger regex hint.
        for q in ["fetch(", "arr[0]", "[data-id]", "foo.bar", "$0", "user_id"] {
            XCTAssertEqual(
                notice(filesRead: 4, candidates: 4, query: q, mode: .substring),
                "no line matched in 4 files searched",
                "unexpected hint for '\(q)'")
        }
    }

    func testNotice_tier3_booleanOperatorsInSubstringMode() {
        for q in ["auth AND token", "login OR session"] {
            let text = notice(filesRead: 3, candidates: 3, query: q, mode: .substring)
            XCTAssertTrue(
                text.hasSuffix("query ran as a literal substring (AND/OR are not boolean operators) — search one keyword per call or pass mode: \"regex\" with |"),
                "expected tier 3 hint for '\(q)', got: \(text)")
        }
    }

    func testNotice_tier4_doubleQuotedLiteralQuery() {
        for q in ["\"exact\"", "\"a\""] {
            let text = notice(filesRead: 2, candidates: 2, query: q, mode: .substring)
            XCTAssertTrue(
                text.hasSuffix("query ran as a literal substring including the quotes — omit quotes unless matching them literally"),
                "expected tier 4 hint for '\(q)', got: \(text)")
        }
        // Empty quotes (`""`, length 2 < 3) and single-quoted single token stay quiet.
        XCTAssertEqual(
            notice(filesRead: 2, candidates: 2, query: "\"\"", mode: .substring),
            "no line matched in 2 files searched")
        XCTAssertEqual(
            notice(filesRead: 2, candidates: 2, query: "'phrase'", mode: .substring),
            "no line matched in 2 files searched")
    }

    func testNotice_tier5_multiWordQuery() {
        for q in ["how to configure auth", "func foo"] {
            let text = notice(filesRead: 6, candidates: 6, query: q, mode: .substring)
            XCTAssertTrue(
                text.hasSuffix("query ran as a single literal phrase — try a shorter single keyword"),
                "expected tier 5 hint for '\(q)', got: \(text)")
        }
        // Single keyword stays quiet.
        XCTAssertEqual(
            notice(filesRead: 6, candidates: 6, query: "configure", mode: .substring),
            "no line matched in 6 files searched")
    }

    func testNotice_queryShapePriority_andFilesReadZeroGuard() {
        // Tier 2 beats Tier 3/5 when both apply.
        let tier2Over3 = notice(filesRead: 5, candidates: 5, query: "alpha|beta AND gamma", mode: .substring)
        XCTAssertTrue(tier2Over3.contains("interpret regex syntax"), "tier 2 must outrank tier 3: \(tier2Over3)")

        // Tier 3 beats Tier 4/5.
        let tier3Over4 = notice(filesRead: 5, candidates: 5, query: "\"foo AND bar\"", mode: .substring)
        XCTAssertTrue(tier3Over4.contains("AND/OR are not boolean operators"), "tier 3 must outrank tier 4: \(tier3Over4)")

        // Tier 4 beats Tier 5.
        let tier4Over5 = notice(filesRead: 5, candidates: 5, query: "\"hello world\"", mode: .substring)
        XCTAssertTrue(tier4Over5.contains("including the quotes"), "tier 4 must outrank tier 5: \(tier4Over5)")

        // When no files were read, NEVER emit a query-shape diagnosis.
        let noFiles = notice(fileGlob: "*.kt", filesRead: 0, candidates: 0, query: "foo|bar", mode: .substring)
        XCTAssertEqual(noFiles, "no file was searched: nothing matching file_glob '*.kt'")
    }

    func testNotice_allTiersRespectPlaybookWordingConstraints() {
        let samples = [
            notice(filesRead: 2, candidates: 2, query: "a\\nb", mode: .regex),
            notice(filesRead: 2, candidates: 2, query: "a|b", mode: .substring),
            notice(filesRead: 2, candidates: 2, query: "a AND b", mode: .substring),
            notice(filesRead: 2, candidates: 2, query: "\"hello\"", mode: .substring),
            notice(filesRead: 2, candidates: 2, query: "one two three", mode: .substring),
        ]
        for text in samples {
            let lower = text.lowercased()
            XCTAssertFalse(lower.contains("please"), "no 'please': \(text)")
            XCTAssertFalse(lower.contains("exploratory"), "never name exploratory: \(text)")
            XCTAssertFalse(lower.contains("defaulted"), "no 'defaulted': \(text)")
            for sibling in ["read_file", "read_lines", "list_files", "bash"] {
                XCTAssertFalse(lower.contains(sibling), "never name sibling \(sibling): \(text)")
            }
        }
    }
}
