import XCTest
@testable import NanoTeams

final class FilenameMatcherTests: XCTestCase {

    // MARK: - Basic match semantics

    func testSubstring_matchesBasename() {
        let matches = FilenameMatcher.match(
            candidates: ["Services/Search/SearchExecutor.swift", "Domain/Role.swift"],
            queries: ["Executor"],
            limit: 10
        )
        XCTAssertEqual(matches.count, 1)
        XCTAssertEqual(matches[0].path, "Services/Search/SearchExecutor.swift")
        XCTAssertEqual(matches[0].matched_on, .basename)
    }

    func testSubstring_matchesPathOnly_whenBasenameDoesNot() {
        let matches = FilenameMatcher.match(
            candidates: ["Services/Search/Foo.swift", "Domain/Bar.swift"],
            queries: ["Search"],
            limit: 10
        )
        XCTAssertEqual(matches.count, 1)
        XCTAssertEqual(matches[0].path, "Services/Search/Foo.swift")
        XCTAssertEqual(matches[0].matched_on, .path,
                       "Query hit a parent directory in the path, not the basename")
    }

    func testSubstring_caseInsensitive() {
        let matches = FilenameMatcher.match(
            candidates: ["Services/Team/TeamEngine.swift"],
            queries: ["TEAMENGINE"],
            limit: 10
        )
        XCTAssertEqual(matches.count, 1)
    }

    func testEmptyQueries_returnNoMatches() {
        let matches = FilenameMatcher.match(
            candidates: ["a.swift", "b.swift"],
            queries: [],
            limit: 10
        )
        XCTAssertTrue(matches.isEmpty)
    }

    func testWhitespaceOnlyQueries_returnNoMatches() {
        // A naive substring matcher would treat "   " as a match against
        // every path. The cleaner trims and skips so the LLM can pass the
        // raw literal query alongside its tokens (some are blank) without
        // accidentally matching the entire tree.
        let matches = FilenameMatcher.match(
            candidates: ["a.swift", "b.swift"],
            queries: ["   ", "\n\t"],
            limit: 10
        )
        XCTAssertTrue(matches.isEmpty)
    }

    func testZeroLimit_returnsEmpty() {
        let matches = FilenameMatcher.match(
            candidates: ["foo.swift"],
            queries: ["foo"],
            limit: 0
        )
        XCTAssertTrue(matches.isEmpty)
    }

    func testNegativeLimit_returnsEmpty() {
        let matches = FilenameMatcher.match(
            candidates: ["foo.swift"],
            queries: ["foo"],
            limit: -5
        )
        XCTAssertTrue(matches.isEmpty)
    }

    // MARK: - Sort order

    func testBasenameMatches_sortBeforePathMatches() {
        // "Search" appears as both a basename token (in `Search.swift`)
        // and as a parent directory (in `Services/Search/Foo.swift`).
        // Basename hits MUST come first regardless of input order.
        let matches = FilenameMatcher.match(
            candidates: [
                "Services/Search/Foo.swift",   // path match
                "Domain/Search.swift",         // basename match
                "Services/Search/Bar.swift",   // path match
            ],
            queries: ["Search"],
            limit: 10
        )
        XCTAssertEqual(matches.map(\.path), [
            "Domain/Search.swift",        // basename, alpha-sorted within bucket
            "Services/Search/Bar.swift",  // path, alpha-sorted within bucket
            "Services/Search/Foo.swift",
        ])
    }

    func testTiesWithinBucket_sortLexicographically() {
        let matches = FilenameMatcher.match(
            candidates: [
                "z/zebra.swift",
                "a/alpha.swift",
                "m/middle.swift",
            ],
            queries: [".swift"],  // matches all three basenames
            limit: 10
        )
        XCTAssertEqual(matches.map(\.path), [
            "a/alpha.swift",
            "m/middle.swift",
            "z/zebra.swift",
        ])
    }

    // MARK: - Dedup

    func testDuplicateCandidatePath_appearsOnce() {
        let matches = FilenameMatcher.match(
            candidates: ["foo.swift", "foo.swift", "foo.swift"],
            queries: ["foo"],
            limit: 10
        )
        XCTAssertEqual(matches.count, 1)
    }

    func testMatchedByMultipleQueryTerms_appearsOnce() {
        let matches = FilenameMatcher.match(
            candidates: ["TeamEngine.swift"],
            queries: ["Team", "Engine", "TeamEngine"],
            limit: 10
        )
        XCTAssertEqual(matches.count, 1)
    }

    // MARK: - Limit

    func testLimit_capsBasenameThenPath() {
        let matches = FilenameMatcher.match(
            candidates: [
                "a/foo.swift",     // basename
                "b/foo.swift",     // basename
                "foo/bar.swift",   // path-only ("foo" is the parent, basename is bar)
            ],
            queries: ["foo"],
            limit: 2
        )
        XCTAssertEqual(matches.count, 2)
        XCTAssertTrue(matches.allSatisfy { $0.matched_on == .basename },
                      "Basename matches must fill the budget before path matches")
    }

    // MARK: - Glob match

    func testGlob_starWildcard_matchesByExtension() {
        let matches = FilenameMatcher.match(
            candidates: [
                "a/foo.swift",
                "a/bar.m",
                "Sources/baz.swift",
            ],
            queries: ["*.swift"],
            limit: 10
        )
        XCTAssertEqual(matches.count, 2)
        XCTAssertEqual(Set(matches.map(\.path)),
                       ["a/foo.swift", "Sources/baz.swift"])
    }

    func testGlob_caseInsensitiveByDefault() {
        // Filename glob should be case-insensitive — users and LLMs query
        // *.Swift, FOO*, etc. expecting case-folded behavior.
        let matches = FilenameMatcher.match(
            candidates: ["foo.swift", "Bar.SWIFT"],
            queries: ["*.SWIFT"],
            limit: 10
        )
        XCTAssertEqual(matches.count, 2)
    }

    /// What this discriminates, precisely: a glob the compiler REFUSES must not widen to
    /// match-all. It cannot discriminate "the guard threw" from "the glob compiled and
    /// matched nothing" — both end in an empty result — so the sentinel's job is only to
    /// force `PreparedQuery.init` down the `try?` arm at all.
    ///
    /// Until the sentinel carried a `*` it did not even do that: `PreparedQuery.init`
    /// compiles a glob only when the term `contains("*")`, so this test traversed the
    /// substring-needle path and passed because a NUL-bearing needle matches nothing.
    ///
    /// RED: change `glob = query.contains("*") ? try? CompiledGlob(…) : nil` to fall back
    /// to a match-everything glob on failure → both candidates match and this reds.
    func testGlob_uncompilablePattern_failsClosed() {
        XCTAssertTrue(CompiledGlob._testUncompilableGlobSentinel.contains("*"),
                      "the sentinel must contain a wildcard or FilenameMatcher never compiles it, "
                          + "and this test silently degrades to exercising the substring path")
        let matches = FilenameMatcher.match(
            candidates: ["foo.swift", "bar.swift"],
            queries: [CompiledGlob._testUncompilableGlobSentinel],
            limit: 10
        )
        XCTAssertTrue(matches.isEmpty,
                      "An uncompilable glob query must match nothing, never the entire tree.")
    }

    // MARK: - Multi-language / cross-script (relevant to expand pipeline)

    func testCyrillicQuery_matchesCyrillicPath() {
        let matches = FilenameMatcher.match(
            candidates: ["docs/руководство.md", "docs/Guide.md"],
            queries: ["руководство"],
            limit: 10
        )
        XCTAssertEqual(matches.count, 1)
        XCTAssertEqual(matches[0].path, "docs/руководство.md")
    }

    func testCyrillicBasename_caseInsensitiveAcrossScript() {
        // Russian text uses different lowercase rules than ASCII; ensure
        // `localizedCaseInsensitiveContains` folds Cyrillic case correctly.
        let matches = FilenameMatcher.match(
            candidates: ["docs/Прокрутка.md"],
            queries: ["прокрутка"],
            limit: 10
        )
        XCTAssertEqual(matches.count, 1)
        XCTAssertEqual(matches[0].matched_on, .basename)
    }

    // MARK: - Special characters in paths

    func testPathWithSpaces_matchesByBasename() {
        let matches = FilenameMatcher.match(
            candidates: ["docs/My Notes.md", "docs/other.md"],
            queries: ["notes"],
            limit: 10
        )
        XCTAssertEqual(matches.count, 1)
        XCTAssertEqual(matches[0].path, "docs/My Notes.md")
        XCTAssertEqual(matches[0].matched_on, .basename)
    }

    func testPathWithDotsAndDashes_treatedAsLiterals() {
        // Substring path: the dots and dashes in the candidate are not
        // treated as wildcards because the query has no `*`.
        let matches = FilenameMatcher.match(
            candidates: ["src/foo-bar.test.swift"],
            queries: ["foo-bar.test"],
            limit: 10
        )
        XCTAssertEqual(matches.count, 1)
    }

    func testPathWithParentheses_substringMatch() {
        let matches = FilenameMatcher.match(
            candidates: ["build/app (copy).log"],
            queries: ["(copy)"],
            limit: 10
        )
        XCTAssertEqual(matches.count, 1)
    }

    func testHiddenDotfile_matchesAsBasename() {
        // .gitignore is a legitimate file the LLM may want to find.
        let matches = FilenameMatcher.match(
            candidates: [".gitignore", "Sources/foo.swift"],
            queries: ["gitignore"],
            limit: 10
        )
        XCTAssertEqual(matches.count, 1)
        XCTAssertEqual(matches[0].path, ".gitignore")
        XCTAssertEqual(matches[0].matched_on, .basename)
    }

    // MARK: - Root-level files (basename == path)

    func testRootLevelFile_basenameIsPath() {
        let matches = FilenameMatcher.match(
            candidates: ["Package.swift"],
            queries: ["Package"],
            limit: 10
        )
        XCTAssertEqual(matches.count, 1)
        XCTAssertEqual(matches[0].matched_on, .basename,
                       "A file at the root has basename == path; the basename branch must win.")
    }

    // MARK: - Glob: literal-only patterns and edge cases

    func testGlob_starOnly_matchesEverything() {
        let matches = FilenameMatcher.match(
            candidates: ["a.swift", "b.md", "deep/nested/c.txt"],
            queries: ["*"],
            limit: 10
        )
        XCTAssertEqual(matches.count, 3,
                       "A bare `*` glob matches every basename.")
    }

    func testGlob_multipleWildcards_anchored() {
        let matches = FilenameMatcher.match(
            candidates: [
                "src/AuthHelper.swift",
                "src/AuthHelperTests.swift",
                "src/Helper.swift",
                "src/AuthGuard.swift",
            ],
            queries: ["*Helper*.swift"],
            limit: 10
        )
        XCTAssertEqual(Set(matches.map(\.path)),
                       ["src/AuthHelper.swift", "src/AuthHelperTests.swift", "src/Helper.swift"],
                       "`*Helper*.swift` matches anything containing `Helper` and ending in `.swift`.")
    }

    func testGlob_questionMarkIsNotWildcard() {
        // `FilenameMatcher.PreparedQuery` only auto-globs on `*`, so queries with `?` or `[`
        // (such as `"isReady?"` or `"items[0]"`) stay literal substring searches.
        let matches = FilenameMatcher.match(
            candidates: ["readme?.md", "readmeA.md"],
            queries: ["readme?.md"],
            limit: 10
        )
        XCTAssertEqual(matches.count, 1)
        XCTAssertEqual(matches[0].path, "readme?.md")
    }

    func testGlob_anchoredFullMatch_notSubstring() {
        // Globs are anchored — `*.swift` matches the whole basename, not a
        // substring of the path. So `Other.swift.bak` is NOT matched.
        let matches = FilenameMatcher.match(
            candidates: ["a.swift", "Other.swift.bak"],
            queries: ["*.swift"],
            limit: 10
        )
        XCTAssertEqual(matches.count, 1)
        XCTAssertEqual(matches[0].path, "a.swift")
    }

    func testGlob_matchesPath_whenBasenameDoesNot() {
        // The matcher tries basename first, then full path. A glob that
        // requires a path separator can only match against the path.
        let matches = FilenameMatcher.match(
            candidates: ["Sources/Search/Foo.swift", "Sources/Other.swift"],
            queries: ["*Search*"],
            limit: 10
        )
        XCTAssertEqual(matches.count, 1)
        XCTAssertEqual(matches[0].path, "Sources/Search/Foo.swift")
        XCTAssertEqual(matches[0].matched_on, .path,
                       "Glob hit only the parent directory in the full path.")
    }

    // MARK: - Mixed glob + non-glob queries in one call

    func testMixedQueries_globAndSubstring_bothApply() {
        let matches = FilenameMatcher.match(
            candidates: ["a.swift", "README.md", "Helpers.swift"],
            queries: ["*.md", "Help"],
            limit: 10
        )
        XCTAssertEqual(Set(matches.map(\.path)),
                       ["README.md", "Helpers.swift"],
                       "Glob and substring queries can both contribute matches in one call.")
    }

    // MARK: - Boundary: limit edges

    func testLimitOne_singleResult() {
        let matches = FilenameMatcher.match(
            candidates: ["alpha.swift", "beta.swift", "gamma.swift"],
            queries: [".swift"],
            limit: 1
        )
        XCTAssertEqual(matches.count, 1)
        XCTAssertEqual(matches[0].path, "alpha.swift",
                       "Limit 1 must take the first basename hit lexicographically.")
    }

    func testLimitLargerThanMatchCount_returnsAll() {
        let matches = FilenameMatcher.match(
            candidates: ["a.swift", "b.swift"],
            queries: [".swift"],
            limit: 1000
        )
        XCTAssertEqual(matches.count, 2,
                       "When limit exceeds available matches, return all of them.")
    }

    // MARK: - Empty / invalid input shapes

    func testEmptyCandidates_returnEmpty() {
        let matches = FilenameMatcher.match(
            candidates: [],
            queries: ["anything"],
            limit: 10
        )
        XCTAssertTrue(matches.isEmpty)
    }

    func testCandidateWithEmptyPath_doesNotCrash() {
        // Defensive: an empty-string candidate must not crash the basename
        // extraction or the substring check.
        let matches = FilenameMatcher.match(
            candidates: ["", "real.swift"],
            queries: ["real"],
            limit: 10
        )
        XCTAssertEqual(matches.count, 1)
        XCTAssertEqual(matches[0].path, "real.swift")
    }

    func testQueryEqualsBasename_basenameMatch() {
        // Exact basename equality is still a substring containment.
        let matches = FilenameMatcher.match(
            candidates: ["Package.swift"],
            queries: ["Package.swift"],
            limit: 10
        )
        XCTAssertEqual(matches.count, 1)
        XCTAssertEqual(matches[0].matched_on, .basename)
    }

    // MARK: - Query order priority

    func testMultipleBasenameMatches_dedupedAcrossQueries() {
        // Same file matches via two different query terms (one literal,
        // one expanded). It must appear exactly once.
        let matches = FilenameMatcher.match(
            candidates: ["UserManager.swift"],
            queries: ["user", "manager"],
            limit: 10
        )
        XCTAssertEqual(matches.count, 1)
    }

    func testFirstQueryWins_whenBothMatchBasename() {
        // Both "Auth" and "Helper" hit `AuthHelper.swift`'s basename.
        // Either order produces one match (deduped) — the matcher doesn't
        // expose query attribution, only the matched_on tag.
        let matches = FilenameMatcher.match(
            candidates: ["AuthHelper.swift"],
            queries: ["Auth", "Helper"],
            limit: 10
        )
        XCTAssertEqual(matches.count, 1)
        XCTAssertEqual(matches[0].matched_on, .basename)
    }

    // MARK: - Path-only attribution

    func testPathHitNotPromotedByLaterBasenameQuery() {
        // The matcher iterates queries per candidate and breaks on the
        // first basename hit. If an earlier query hit only the path but a
        // later query hits the basename, the basename hit wins.
        let matches = FilenameMatcher.match(
            candidates: ["Services/Search/Foo.swift"],
            queries: ["Services", "Foo"],
            limit: 10
        )
        XCTAssertEqual(matches.count, 1)
        XCTAssertEqual(matches[0].matched_on, .basename,
                       "Even though `Services` hit only the path first, `Foo` hits the basename and wins.")
    }

    // MARK: - Candidate-list dedup within a single call

    func testRepeatedCandidates_dedupedByPath() {
        let matches = FilenameMatcher.match(
            candidates: ["a.swift", "b.swift", "a.swift", "a.swift"],
            queries: [".swift"],
            limit: 10
        )
        XCTAssertEqual(matches.count, 2)
        XCTAssertEqual(Set(matches.map(\.path)), ["a.swift", "b.swift"])
    }

    // MARK: - Preserves input path verbatim

    func testForwardSlashPathsPreserved() {
        // Inputs use forward-slash relative paths (the project's wire
        // convention). The matcher must not normalize or alter them.
        let matches = FilenameMatcher.match(
            candidates: ["NanoTeams/Services/Search/SearchExecutor.swift"],
            queries: ["SearchExecutor"],
            limit: 10
        )
        XCTAssertEqual(matches.first?.path,
                       "NanoTeams/Services/Search/SearchExecutor.swift")
    }

    // MARK: - Glob edge cases

    func testGlob_doubleStar_collapsesToSingleAnyPath() {
        // `**` is not a path-segment-aware wildcard here — both `*`s collapse
        // to `.*`, which is equivalent to a single `*`. Pinning this so a
        // future shell-style `**` implementation can't silently change
        // behavior for queries that already contain `**`.
        let matches = FilenameMatcher.match(
            candidates: [
                "src/foo.swift",
                "src/sub/bar.swift",
                "main.swift",
            ],
            queries: ["**.swift"],
            limit: 10
        )
        XCTAssertEqual(matches.count, 3,
                       "`**.swift` matches all .swift files because each `*` is `.*`")
    }

    func testGlob_starSpansSlash_matchesAcrossDirectories() {
        // The anchored `*` in `CompiledGlob` is `.*`, which DOES match `/`.
        // Pin this behavior so a future change to "segment-bounded glob"
        // can't silently regress this contract.
        let matches = FilenameMatcher.match(
            candidates: [
                "src/sub/Deep.swift",
                "Deep.swift",
            ],
            queries: ["src/*.swift"],
            limit: 10
        )
        // Both candidates can match: `src/*.swift` against the basename
        // `Deep.swift` fails (no leading `src/`), so the matcher falls
        // through to the full path. `src/.*\.swift` matches `src/sub/Deep.swift`
        // because `*` spans `/`. The flat candidate `Deep.swift` does not start
        // with `src/`.
        let paths = matches.map(\.path)
        XCTAssertTrue(paths.contains("src/sub/Deep.swift"),
                      "`src/*.swift` must span `/` to match nested files; got \(paths)")
        XCTAssertFalse(paths.contains("Deep.swift"),
                       "Top-level `Deep.swift` does not match `src/*.swift`")
    }

    // MARK: - CompiledGlob compilation

    func testGlobValidate_compileablePattern_doesNotThrow() {
        // Sanity check the validator doesn't reject ordinary patterns.
        XCTAssertNoThrow(try CompiledGlob(glob: "*.swift", caseInsensitive: false))
        XCTAssertNoThrow(try CompiledGlob(glob: "Foo*Bar.txt", caseInsensitive: false))
    }

    func testGlobValidate_uncompilable_throwsTypedInvalidFileGlob() {
        XCTAssertThrowsError(
            _ = try CompiledGlob(glob: CompiledGlob._testUncompilableGlobSentinel, caseInsensitive: false)
        ) { err in
            guard let searchError = err as? SearchExecutorError,
                  case .invalidFileGlob(let pattern, _) = searchError
            else {
                XCTFail("expected SearchExecutorError.invalidFileGlob, got \(err)")
                return
            }
            XCTAssertEqual(pattern, CompiledGlob._testUncompilableGlobSentinel)
        }
    }

    // MARK: - matchAll (roster / empty-query list mode)

    func testMatchAll_returnsEveryCandidateAsBasename() {
        // Roster mode: the walk already glob-filtered candidates, so every one
        // is a hit — tagged `.basename` (the glob is basename-oriented).
        let matches = FilenameMatcher.matchAll(
            candidates: ["scenes/Player.gd", "enemies/Slime.gd"],
            limit: 10
        )
        XCTAssertEqual(matches.map(\.path), ["enemies/Slime.gd", "scenes/Player.gd"])
        XCTAssertTrue(matches.allSatisfy { $0.matched_on == .basename })
    }

    func testMatchAll_sortsLexicographically() {
        let matches = FilenameMatcher.matchAll(
            candidates: ["z/zebra.gd", "a/alpha.gd", "m/middle.gd"],
            limit: 10
        )
        XCTAssertEqual(matches.map(\.path), ["a/alpha.gd", "m/middle.gd", "z/zebra.gd"])
    }

    func testMatchAll_dedupesByPath() {
        let matches = FilenameMatcher.matchAll(
            candidates: ["a.gd", "a.gd", "b.gd", "a.gd"],
            limit: 10
        )
        XCTAssertEqual(matches.map(\.path), ["a.gd", "b.gd"])
    }

    func testMatchAll_respectsLimit_afterSort() {
        // Cap applies AFTER the lexicographic sort, so the smallest paths win.
        let matches = FilenameMatcher.matchAll(
            candidates: ["c.gd", "a.gd", "b.gd"],
            limit: 2
        )
        XCTAssertEqual(matches.map(\.path), ["a.gd", "b.gd"])
    }

    func testMatchAll_zeroLimit_returnsEmpty() {
        XCTAssertTrue(FilenameMatcher.matchAll(candidates: ["a.gd"], limit: 0).isEmpty)
    }

    func testMatchAll_negativeLimit_returnsEmpty() {
        XCTAssertTrue(FilenameMatcher.matchAll(candidates: ["a.gd"], limit: -3).isEmpty)
    }

    func testMatchAll_emptyCandidates_returnsEmpty() {
        XCTAssertTrue(FilenameMatcher.matchAll(candidates: [], limit: 10).isEmpty)
    }

    // MARK: - T4: Upgraded CompiledGlob (?, [...], {a,b}, bounds, case-insensitive default)

    func testCompiledGlob_defaultCaseInsensitive_andQuestionMarkAndCharClasses() throws {
        let ci = try CompiledGlob(glob: "*.SWIFT")
        XCTAssertTrue(ci.matches("Main.swift"))
        XCTAssertTrue(ci.matches("Main.SWIFT"))
        XCTAssertFalse(ci.matches("Main.md"))

        let qMark = try CompiledGlob(glob: "file_?.txt")
        XCTAssertTrue(qMark.matches("file_1.txt"))
        XCTAssertTrue(qMark.matches("file_A.txt"))
        XCTAssertFalse(qMark.matches("file_12.txt"))
        XCTAssertFalse(qMark.matches("file_.txt"))

        let charClass = try CompiledGlob(glob: "part[0-9][!a-z].log", caseInsensitive: false)
        XCTAssertTrue(charClass.matches("part3Z.log"))
        XCTAssertFalse(charClass.matches("part3a.log"))
        XCTAssertFalse(charClass.matches("partAZ.log"))

        let caretNegated = try CompiledGlob(glob: "[^0-9]*.md")
        XCTAssertTrue(caretNegated.matches("README.md"))
        XCTAssertFalse(caretNegated.matches("123.md"))
    }

    func testCompiledGlob_braceExpansion_andNestedBraces() throws {
        let ext = try CompiledGlob(glob: "*.{ts,tsx,swift}")
        XCTAssertTrue(ext.matches("App.ts"))
        XCTAssertTrue(ext.matches("App.TSX"))
        XCTAssertTrue(ext.matches("App.swift"))
        XCTAssertFalse(ext.matches("App.js"))

        let nested = try CompiledGlob(glob: "{foo,{bar,baz}}.md")
        XCTAssertTrue(nested.matches("foo.md"))
        XCTAssertTrue(nested.matches("bar.md"))
        XCTAssertTrue(nested.matches("baz.md"))
        XCTAssertFalse(nested.matches("qux.md"))
    }

    func testCompiledGlob_rejectsMalformedAndOutOfBoundsPatterns() {
        let invalidPatterns = [
            "*.{swift,md",         // unclosed brace
            "*.{swift,md}}",       // stray closing brace
            "file[0-9.txt",        // unclosed bracket
            "file[].txt",          // empty char class
            "file[!].txt",         // empty negated char class
            "{a,{b,{c,d}}}",       // nesting depth 3 > 2
            "{1,2,3,4,5,6}{a,b,c,d,e,f}", // 36 alternatives > 32
        ]
        for pattern in invalidPatterns {
            XCTAssertThrowsError(try CompiledGlob(glob: pattern), "expected failure for '\(pattern)'") { err in
                guard let searchError = err as? SearchExecutorError,
                      case .invalidFileGlob(let bad, _) = searchError
                else {
                    XCTFail("expected SearchExecutorError.invalidFileGlob for '\(pattern)', got \(err)")
                    return
                }
                XCTAssertEqual(bad, pattern)
            }
        }
    }

    // MARK: - T11: FilenameMatcher regex mode

    func testRegexMode_matchesBasenameAndPath_andRespectsNilFallbackSlot() throws {
        let regex = try NSRegularExpression(pattern: "Auth|Session", options: [.caseInsensitive])
        let matches = FilenameMatcher.match(
            candidates: [
                "Sources/AuthService.swift",
                "Sources/Session/Store.swift",
                "Sources/Plain.swift",
                "Sources/LiteralHelper.swift",
            ],
            queries: ["Auth|Session", "LiteralHelper"],
            limit: 10,
            mode: .regex,
            regexes: [regex, nil]
        )
        XCTAssertEqual(
            Set(matches.map(\.path)),
            ["Sources/AuthService.swift", "Sources/Session/Store.swift", "Sources/LiteralHelper.swift"])
        let session = try XCTUnwrap(matches.first { $0.path == "Sources/Session/Store.swift" })
        XCTAssertEqual(session.matched_on, .path)
        let auth = try XCTUnwrap(matches.first { $0.path == "Sources/AuthService.swift" })
        XCTAssertEqual(auth.matched_on, .basename)
    }

    func testCompiledGlob_characterClassLiteralClosingBracketAndEscapedMetacharacters() throws {
        let leadingBracket = try CompiledGlob(glob: "file[]a].txt", caseInsensitive: false)
        XCTAssertTrue(leadingBracket.matches("file].txt"))
        XCTAssertTrue(leadingBracket.matches("filea.txt"))
        XCTAssertFalse(leadingBracket.matches("fileb.txt"))

        let negatedLeadingBracket = try CompiledGlob(glob: "file[!]a].txt", caseInsensitive: false)
        XCTAssertTrue(negatedLeadingBracket.matches("fileb.txt"))
        XCTAssertFalse(negatedLeadingBracket.matches("file].txt"))
        XCTAssertFalse(negatedLeadingBracket.matches("filea.txt"))

        let escapedMetas = try CompiledGlob(glob: #"file[a&^\[\\].txt"#, caseInsensitive: false)
        for ch in ["a", "&", "^", "[", "\\"] {
            XCTAssertTrue(escapedMetas.matches("file\(ch).txt"), "expected match for '\(ch)'")
        }
        XCTAssertFalse(escapedMetas.matches("fileb.txt"))
    }

    func testCompiledGlob_rejectsDanglingClassBracketsSingleGroupAltOverflowAndRegexCompileFailure() {
        let thirtyThreeBranches = "{" + (0...32).map { "a\($0)" }.joined(separator: ",") + "}.txt"
        let cases: [(pattern: String, expectedFragment: String)] = [
            ("file[", "unclosed character class"),
            ("file[!", "unclosed character class"),
            ("file[^", "unclosed character class"),
            (thirtyThreeBranches, "exceeds \(CompiledGlob.maxExpandedAlternatives) alternatives"),
            ("file[z-a].txt", ""),
        ]
        for item in cases {
            XCTAssertThrowsError(
                try CompiledGlob(glob: item.pattern),
                "expected failure for '\(item.pattern)'"
            ) { err in
                guard let searchError = err as? SearchExecutorError,
                      case .invalidFileGlob(let bad, let message) = searchError
                else {
                    XCTFail("expected SearchExecutorError.invalidFileGlob for '\(item.pattern)', got \(err)")
                    return
                }
                XCTAssertEqual(bad, item.pattern)
                if item.expectedFragment.isEmpty {
                    XCTAssertFalse(message.isEmpty)
                } else {
                    XCTAssertTrue(message.contains(item.expectedFragment), "got: \(message)")
                }
            }
        }
    }
}
