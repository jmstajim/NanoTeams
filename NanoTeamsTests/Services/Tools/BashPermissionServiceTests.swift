import XCTest

@testable import NanoTeams

/// Pure rule-engine tests for `BashPermissionService` — deny > ask > allow,
/// read-only bypass, word-boundary program matching, compound-command splitting,
/// glob/literal rules, and wrapper stripping.
final class BashPermissionServiceTests: XCTestCase {

    /// Defaults to `.semiAutomatic` — the rule-driven mode (deny > ask > allow >
    /// read-only bypass > default-ask) that most of these cases exercise. The
    /// stricter `.manual` (always confirm) mode is covered in its own section.
    private func policy(
        mode: BashExecutionMode = .semiAutomatic,
        judgeEnabled: Bool = BashConstants.defaultJudgeEnabled,
        restriction: BashRestrictionLevel = BashConstants.defaultRestrictionLevel,
        sandboxEnabled: Bool = BashConstants.defaultSandboxEnabled,
        allow: [String] = [],
        ask: [String] = [],
        deny: [String] = []
    ) -> BashPolicy {
        var p = BashPolicy(
            mode: mode,
            restrictionLevel: restriction,
            allowRules: allow,
            askRules: ask,
            denyRules: deny,
            sandboxEnabled: sandboxEnabled)
        p.judgeEnabled = judgeEnabled
        return p
    }

    private func isAllow(_ d: BashPermissionDecision) -> Bool { d == .allow }
    private func isDeny(_ d: BashPermissionDecision) -> Bool {
        if case .deny = d { return true }; return false
    }
    private func isAsk(_ d: BashPermissionDecision) -> Bool {
        if case .ask = d { return true }; return false
    }

    /// Every reason this evaluator produces is MODEL-read: the approval card carries no reason,
    /// and the only consumer is the gate's no-human arm, which interpolates it into "This command
    /// needs human approval (<reason>), but no human is available to review it." Second person
    /// there addresses the model — which is not the party being described.
    ///
    /// Swept across every decision rather than pinned per string: the manual arm is the one that
    /// carried "needs your approval", and a per-string test would have said nothing about the
    /// next reason someone adds.
    func testEveryReason_isWrittenInTheThirdPerson() {
        let cases: [(String, BashPermissionDecision)] = [
            ("mode off", BashPermissionService.evaluate(command: "ls", policy: policy(mode: .off))),
            ("empty", BashPermissionService.evaluate(command: "   ", policy: policy())),
            ("deny rule", BashPermissionService.evaluate(command: "rm -rf /", policy: policy(deny: ["rm"]))),
            ("manual", BashPermissionService.evaluate(command: "ls -la", policy: policy(mode: .manual))),
            ("ask rule", BashPermissionService.evaluate(
                command: "git push", policy: policy(mode: .semiAutomatic, ask: ["git"]))),
            ("in-place writer", BashPermissionService.evaluate(
                command: "sed -i s/a/b/ f.txt", policy: policy(mode: .semiAutomatic))),
            ("command substitution", BashPermissionService.evaluate(
                command: "echo $(whoami)", policy: policy(mode: .semiAutomatic))),
            ("output redirect", BashPermissionService.evaluate(
                command: "echo hi > out.txt", policy: policy(mode: .semiAutomatic))),
            ("env assignment", BashPermissionService.evaluate(
                command: "FOO=bar ls", policy: policy(mode: .semiAutomatic))),
            ("subshell", BashPermissionService.evaluate(
                command: "(ls -la)", policy: policy(mode: .semiAutomatic))),
            ("for loop", BashPermissionService.evaluate(
                command: "for f in *.js; do node --check \"$f\"; done", policy: policy(mode: .semiAutomatic))),
            ("node script", BashPermissionService.evaluate(
                command: "node app.js", policy: policy(mode: .semiAutomatic))),
            ("python script", BashPermissionService.evaluate(
                command: "python3 -c 'print(1)'", policy: policy(mode: .semiAutomatic))),
            ("rg unknown flag", BashPermissionService.evaluate(
                command: "rg --pre=sh foo", policy: policy(mode: .semiAutomatic))),
            ("multi uncovered", BashPermissionService.evaluate(
                command: "npm test && rm -rf build", policy: policy(mode: .semiAutomatic))),
            ("default review", BashPermissionService.evaluate(
                command: "make install", policy: policy(mode: .semiAutomatic))),
        ]
        var reasonsSeen = 0
        for (label, decision) in cases {
            guard let text = reason(decision) else {
                return XCTFail("\(label): expected a reason-bearing decision")
            }
            reasonsSeen += 1
            let words = text.lowercased().split(whereSeparator: { !$0.isLetter && $0 != "\'" })
            XCTAssertFalse(
                words.contains(where: { ["you", "your", "yours", "yourself"].contains(String($0)) }),
                "\(label): the reader is the model, so the human's part is third person — got: \(text)")
        }
        XCTAssertEqual(reasonsSeen, cases.count, "anti-vacuity: every case must yield a reason")
    }

    private func reason(_ d: BashPermissionDecision) -> String? {
        switch d {
        case .deny(let r), .ask(let r): return r
        case .allow: return nil
        }
    }

    // MARK: - Mode

    func testModeOff_deniesEverything() {
        XCTAssertTrue(isDeny(BashPermissionService.evaluate(command: "ls", policy: policy(mode: .off))))
    }

    func testEmptyCommand_denied() {
        XCTAssertTrue(isDeny(BashPermissionService.evaluate(command: "   ", policy: policy())))
    }

    // MARK: - Manual (always confirm)

    func testManualMode_readOnlyCommand_asksInsteadOfAllow() {
        // The read-only auto-allow is intentionally skipped in always-confirm mode —
        // even `ls` must be approved each time.
        XCTAssertTrue(isAsk(BashPermissionService.evaluate(command: "ls -la", policy: policy(mode: .manual))))
        XCTAssertTrue(isAsk(BashPermissionService.evaluate(command: "cat file.txt", policy: policy(mode: .manual))))
    }

    func testManualMode_allowRule_stillAsks() {
        // An explicit allow rule does NOT short-circuit in always-confirm mode.
        XCTAssertTrue(isAsk(BashPermissionService.evaluate(
            command: "make build", policy: policy(mode: .manual, allow: ["make"]))))
    }

    func testManualMode_unknownCommand_asks() {
        XCTAssertTrue(isAsk(BashPermissionService.evaluate(command: "make install", policy: policy(mode: .manual))))
    }

    func testManualMode_denyRuleStillWins() {
        // Deny rules are the ONLY thing that acts silently in always-confirm mode.
        XCTAssertTrue(isDeny(BashPermissionService.evaluate(
            command: "rm -rf /", policy: policy(mode: .manual, deny: ["rm"]))))
        // …and a denied read-only command (deny > the always-confirm ask) denies, not asks.
        XCTAssertTrue(isDeny(BashPermissionService.evaluate(
            command: "ls -la", policy: policy(mode: .manual, deny: ["ls"]))))
    }

    func testManualMode_emptyCommandStillDenied() {
        // The empty-command guard precedes the always-confirm short-circuit.
        XCTAssertTrue(isDeny(BashPermissionService.evaluate(command: "   ", policy: policy(mode: .manual))))
    }

    func testManualMode_compoundCommand_denySegmentStillWins() {
        // Deny is evaluated per-segment BEFORE the always-confirm short-circuit, so a
        // denied program smuggled into a later segment still denies (not just asks).
        XCTAssertTrue(isDeny(BashPermissionService.evaluate(
            command: "cat x && rm -rf /", policy: policy(mode: .manual, deny: ["rm"]))))
    }

    func testManualMode_allReadOnlyCompound_asks() {
        // Every segment read-only, but always-confirm still asks (no read-only bypass).
        XCTAssertTrue(isAsk(BashPermissionService.evaluate(
            command: "cat x && grep y z", policy: policy(mode: .manual))))
    }

    func testManualMode_askRule_asks() {
        // An ask rule and the always-confirm default agree — still asks.
        XCTAssertTrue(isAsk(BashPermissionService.evaluate(
            command: "npm test", policy: policy(mode: .manual, ask: ["npm"]))))
    }

    // MARK: - LLM Judge disabled (`judgeEnabled == false`)

    func testJudgeOff_autoMode_unknownCommand_allows() {
        // Judge disabled: in Auto mode an unknown command that survives the
        // deny rules runs without review instead of routing to the (disabled) judge.
        // Holds regardless of restrictionLevel or sandboxEnabled.
        XCTAssertTrue(isAllow(BashPermissionService.evaluate(
            command: "make install",
            policy: policy(mode: .auto, judgeEnabled: false, restriction: .strict, sandboxEnabled: true))))
        XCTAssertTrue(isAllow(BashPermissionService.evaluate(
            command: "make install",
            policy: policy(mode: .auto, judgeEnabled: false, restriction: .strict, sandboxEnabled: false))))
    }

    func testJudgeOff_autoMode_denyRuleStillDenies() {
        // Deny rules are ABOVE the judge-disabled short-circuit — disabling the judge never bypasses them.
        XCTAssertTrue(isDeny(BashPermissionService.evaluate(
            command: "rm -rf /", policy: policy(mode: .auto, judgeEnabled: false, deny: ["rm"]))))
        // …including a denied program smuggled into a later segment.
        XCTAssertTrue(isDeny(BashPermissionService.evaluate(
            command: "cat x && rm -rf /", policy: policy(mode: .auto, judgeEnabled: false, deny: ["rm"]))))
    }

    func testJudgeOff_autoMode_askRuleBypassed() {
        // Decision pin: judgeEnabled == false means NO review at all in Auto — a custom
        // ask rule is moot (it exists to route a command to review; with the judge off
        // there is no reviewer). Only deny rules act.
        XCTAssertTrue(isAllow(BashPermissionService.evaluate(
            command: "npm publish", policy: policy(mode: .auto, judgeEnabled: false, ask: ["npm"]))))
    }

    func testJudgeOff_manualMode_stillAsks() {
        // The judge switch is meaningful only for Auto verdicts — `judgeEnabled == false`
        // must never bypass the human approval Manual mode promises.
        XCTAssertTrue(isAsk(BashPermissionService.evaluate(
            command: "make install", policy: policy(mode: .manual, judgeEnabled: false))))
        XCTAssertTrue(isAsk(BashPermissionService.evaluate(
            command: "ls -la", policy: policy(mode: .manual, judgeEnabled: false))))
    }

    func testJudgeOff_semiAutomaticMode_unknownCommand_stillAsks() {
        // Semi-automatic routes "ask" outcomes to the human, not the judge — disabling
        // the judge must not swallow that ask.
        XCTAssertTrue(isAsk(BashPermissionService.evaluate(
            command: "make install", policy: policy(mode: .semiAutomatic, judgeEnabled: false))))
    }

    func testJudgeOff_modeOff_stillDeniesEverything() {
        // The mode master switch outranks `judgeEnabled`.
        XCTAssertTrue(isDeny(BashPermissionService.evaluate(
            command: "ls", policy: policy(mode: .off, judgeEnabled: false))))
    }

    func testJudgeOff_autoMode_emptyCommand_stillDenied() {
        // The empty-command guard precedes the judge-disabled short-circuit.
        XCTAssertTrue(isDeny(BashPermissionService.evaluate(
            command: "   ", policy: policy(mode: .auto, judgeEnabled: false))))
    }

    func testSandboxToggle_doesNotAffectPermissionEvaluation() {
        // Toggling sandboxEnabled must never change BashPermissionService.evaluate decisions
        // across any mode or judgeEnabled state.
        let commands = ["ls -la", "make install", "rm -rf /", "npm publish", "echo ok"]
        for mode in BashExecutionMode.allCases {
            for judgeEnabled in [true, false] {
                let sandboxOn = policy(
                    mode: mode, judgeEnabled: judgeEnabled, sandboxEnabled: true,
                    allow: ["echo"], ask: ["npm"], deny: ["rm"])
                let sandboxOff = policy(
                    mode: mode, judgeEnabled: judgeEnabled, sandboxEnabled: false,
                    allow: ["echo"], ask: ["npm"], deny: ["rm"])
                for command in commands {
                    XCTAssertEqual(
                        BashPermissionService.evaluate(command: command, policy: sandboxOn),
                        BashPermissionService.evaluate(command: command, policy: sandboxOff),
                        "sandboxEnabled must not alter evaluate(\(command)) in \(mode) judge=\(judgeEnabled)")
                }
            }
        }
        // Specific non-vacuity pin: Auto + judgeEnabled == true + sandboxEnabled == false STILL asks.
        XCTAssertTrue(isAsk(BashPermissionService.evaluate(
            command: "make install",
            policy: policy(mode: .auto, judgeEnabled: true, sandboxEnabled: false))))
    }

    // MARK: - Precedence: deny > ask > allow

    func testDenyBeatsAllowAndReadOnly() {
        // "ls" is read-only and allow-listed, but a deny rule wins.
        let d = BashPermissionService.evaluate(
            command: "ls -la", policy: policy(allow: ["ls"], deny: ["ls"]))
        XCTAssertTrue(isDeny(d))
    }

    func testAskBeatsAllow() {
        let d = BashPermissionService.evaluate(
            command: "npm test", policy: policy(allow: ["npm"], ask: ["npm"]))
        XCTAssertTrue(isAsk(d))
    }

    func testAllowRule_allows() {
        let d = BashPermissionService.evaluate(command: "make build", policy: policy(allow: ["make"]))
        XCTAssertTrue(isAllow(d))
    }

    // MARK: - Read-only set membership — the class invariant
    //
    // These pin the CLASS, not the four instances found on 2026-08-25 (`command`,
    // `arch`, `rg`/`ripgrep`, `yq`). A wrapper added to `readOnlyPrograms` next year
    // is caught without anyone editing a test, which is the difference between
    // closing a defect class and closing four bugs.

    /// RED: re-add `"command"` to `BashConstants.readOnlyPrograms` → the disjointness
    /// assertion fails naming it.
    func testReadOnlySet_containsNoCommandWrapper() {
        // Anti-vacuum first: a disjointness assertion against an EMPTY wrapper set is
        // trivially true, so the pin would be green on nothing.
        XCTAssertGreaterThan(BashConstants.commandWrappers.count, 10,
                             "anti-vacuum: the wrapper set must actually enumerate the class")
        for w in ["command", "sudo", "env", "arch", "xargs", "timeout"] {
            XCTAssertTrue(BashConstants.commandWrappers.contains(w),
                          "\(w) runs whatever is in its argv tail — it belongs to the class")
        }

        let overlap = BashConstants.readOnlyPrograms
            .intersection(BashConstants.commandWrappers)
        XCTAssertTrue(
            overlap.isEmpty,
            "these command wrappers are classified read-only, so `<wrapper> rm -rf x` "
                + "auto-allows with neither judge nor human: \(overlap.sorted())"
        )
    }

    /// RED: re-add `"yq"` to `readOnlyPrograms` → this fails.
    ///
    /// Deliberately a SEPARATE test from the wrapper row above: one property defended
    /// by two lists stays green under either single mutation (CLAUDE.md #60), so a
    /// combined assertion would let a re-added writer hide behind a healthy wrapper set.
    func testReadOnlySet_containsNoInPlaceWriter() {
        XCTAssertGreaterThan(BashConstants.writesWithoutRedirection.count, 4,
                             "anti-vacuum: the writer set must actually enumerate the class")
        for w in ["yq", "sed", "tee"] {
            XCTAssertTrue(BashConstants.writesWithoutRedirection.contains(w),
                          "\(w) mutates with no `>` on the line — it belongs to the class")
        }

        let overlap = BashConstants.readOnlyPrograms
            .intersection(BashConstants.writesWithoutRedirection)
        XCTAssertTrue(
            overlap.isEmpty,
            "these in-place writers are classified read-only, and the redirection check "
                + "cannot see them because there is no `>`: \(overlap.sorted())"
        )
    }

    /// RED: pass the unwidened `programs` to the deny lookup in `evaluate` → every row
    /// of this loop fails, because a deny rule matches the leading program and the
    /// leading program of `sudo rm -rf x` is `sudo`.
    ///
    /// Driven off the production set rather than a hand-written list, so a wrapper
    /// added later is covered by this pin the day it is added.
    func testEveryCommandWrapper_isDeniedThroughItsWrappedProgram() {
        for wrapper in BashConstants.commandWrappers.sorted() {
            let decision = BashPermissionService.evaluate(
                command: "\(wrapper) rm -rf /tmp/x", policy: policy(deny: ["rm"])
            )
            XCTAssertTrue(
                isDeny(decision),
                "`\(wrapper) rm -rf /tmp/x` must be blocked by the user's `rm` deny rule; got \(decision)"
            )
        }
    }

    /// RED: drop the tail expansion from `denySegments` and pass raw segments → the
    /// `^`-anchored glob misses the wrapped program.
    func testCommandWrapper_globDenyMatchesTheWrappedTail() {
        XCTAssertTrue(isDeny(BashPermissionService.evaluate(
            command: "command rm -rf x", policy: policy(deny: ["rm *"])
        )))
        XCTAssertTrue(isDeny(BashPermissionService.evaluate(
            command: "timeout 5 rm -rf x", policy: policy(deny: ["rm *"])
        )), "a wrapper with an operand must still expose its tail")
    }

    /// RED: leave `"command"` in `readOnlyPrograms` → the `.semiAutomatic` and `.auto`
    /// rows return `.allow`, i.e. `command rm -rf x` runs with no review at all.
    func testCommandWrapper_isNeverAutoAllowedInAnyMode() {
        for mode in BashExecutionMode.allCases {
            let decision = BashPermissionService.evaluate(
                command: "command ls", policy: policy(mode: mode)
            )
            XCTAssertFalse(
                isAllow(decision),
                "mode \(mode.rawValue): a wrapper must never reach the read-only bypass; got \(decision)"
            )
        }
    }

    /// RED: drop the wrapper check from `segmentIsCovered`'s bare-rule carve-out → the `sudo` assertion
    /// fails while the `echo` control below stays green, which is what distinguishes
    /// "does not vouch for wrappers" from "stopped honouring allow rules".
    func testBareAllowRule_doesNotVouchForAWrappedProgram() {
        XCTAssertFalse(isAllow(BashPermissionService.evaluate(
            command: "sudo rm -rf x", policy: policy(allow: ["sudo"])
        )), "a bare `sudo` allow rule names the outer program, not what runs")

        XCTAssertTrue(isAllow(BashPermissionService.evaluate(
            command: "echo hi", policy: policy(allow: ["echo"])
        )), "control: a bare allow rule for a non-wrapper still short-circuits")
    }

    /// The control (CLAUDE.md #56) that catches a carve-out over-fitted to today's wrapper
    /// list: `git` does not run its argv tail as a command line, so a bare `git` allow rule
    /// must keep working.
    ///
    /// RED: add `"git"` to `BashConstants.commandWrappers` → this fails while every wrapper
    /// test above stays green. (An earlier draft used the no-mutation escape hatch here and
    /// `RedMarkerPinTests` refused it, correctly: the edit is nameable, and naming it is what
    /// makes this a control rather than a decoration.)
    func testNonWrapperAllowRuleUnaffected() {
        XCTAssertTrue(isAllow(BashPermissionService.evaluate(
            command: "git status", policy: policy(allow: ["git"])
        )))
    }

    // MARK: - Flag-gated read-only programs

    /// RED: delete the `flagGatedReadOnlyPrograms` check from `isReadOnly` → `--pre`
    /// auto-allows and `rg` becomes a command wrapper with no review.
    func testFlagGated_unknownFlagFallsBackToReview() {
        XCTAssertTrue(isAllow(BashPermissionService.evaluate(
            command: "rg foo src/", policy: policy()
        )), "the common case must stay fast — that is why rg is gated rather than removed")
        XCTAssertTrue(isAllow(BashPermissionService.evaluate(
            command: "rg -n -i foo src/", policy: policy()
        )), "recognised flags, bundled or not, stay read-only")

        XCTAssertFalse(isAllow(BashPermissionService.evaluate(
            command: "rg --pre=sh foo", policy: policy()
        )), "--pre spawns a process per file — ripgrep's own help says so")
    }

    /// RED: match long flags including their `=` payload → `--pre=sh` is tested as the
    /// literal `--pre=sh`, which is not in the allowlist either, so this passes for the
    /// WRONG reason; the mutation is visible only on a recognised flag with a payload.
    func testFlagGated_longFlagMatchesUpToEquals() {
        XCTAssertTrue(isAllow(BashPermissionService.evaluate(
            command: "rg --max-count=3 foo", policy: policy()
        )), "`--max-count=3` is the recognised flag `--max-count`")
    }

    /// RED: stop splitting bundled shorts and test `-nZ` as one token → it is not in the
    /// allowlist, so this still refuses, but `-ni` would ALSO refuse; the pair is what
    /// separates the two behaviours.
    func testFlagGated_bundledShortsAreSplitPerCharacter() {
        XCTAssertTrue(isAllow(BashPermissionService.evaluate(
            command: "rg -ni foo", policy: policy()
        )), "-ni is -n plus -i, both recognised")
        XCTAssertFalse(isAllow(BashPermissionService.evaluate(
            command: "rg -nZ foo", policy: policy()
        )), "one unrecognised character disqualifies the bundle")
    }

    /// RED: make an unknown flag fall through to `.allow` (the fails-OPEN denylist shape
    /// the user's decision explicitly rejected) → this fails.
    func testFlagGated_failsClosedOnAFlagThatDoesNotExistYet() {
        XCTAssertFalse(isAllow(BashPermissionService.evaluate(
            command: "rg --some-flag-ripgrep-adds-in-2027 foo", policy: policy()
        )), "an unknown flag must go to review, not be assumed harmless")
    }

    /// RED: drop the `writesWithoutRedirection` lookup from step 5 → the reason reverts
    /// to the generic one and the human on the approval card is not told why a
    /// harmless-looking command stopped short-circuiting.
    func testAskReason_namesTheInPlaceWriter() {
        let decision = BashPermissionService.evaluate(command: "yq -i x.yaml", policy: policy())
        guard case .ask(let reason) = decision else {
            return XCTFail("expected .ask, got \(decision)")
        }
        XCTAssertTrue(reason.contains("yq"), "the reason must name the offender; got \(reason)")
    }

    // MARK: - Read-only bypass

    func testReadOnlyCommand_allowed() {
        XCTAssertTrue(isAllow(BashPermissionService.evaluate(command: "ls -la", policy: policy())))
        XCTAssertTrue(isAllow(BashPermissionService.evaluate(command: "cat file.txt", policy: policy())))
        XCTAssertTrue(isAllow(BashPermissionService.evaluate(command: "grep foo src | head", policy: policy())))
    }

    func testReadOnlyWithRedirection_notBypassed() {
        // `echo` is read-only but `> file` writes — must NOT bypass.
        XCTAssertTrue(isAsk(BashPermissionService.evaluate(command: "echo hi > out.txt", policy: policy())))
    }

    func testReadOnlyWithCommandSubstitution_notBypassed() {
        XCTAssertTrue(isAsk(BashPermissionService.evaluate(command: "cat $(whoami).txt", policy: policy())))
        XCTAssertTrue(isAsk(BashPermissionService.evaluate(command: "echo `rm -rf x`", policy: policy())))
    }

    func testUnknownCommand_defaultsToAsk() {
        XCTAssertTrue(isAsk(BashPermissionService.evaluate(command: "make install", policy: policy())))
    }

    func testSudoIsNotReadOnly() {
        // `sudo ls` resolves to program `sudo`, not `ls` → not read-only → ask.
        XCTAssertTrue(isAsk(BashPermissionService.evaluate(command: "sudo ls", policy: policy())))
    }

    // MARK: - Word-boundary program matching

    func testBareRule_matchesProgramNotPrefix() {
        // deny "ls" must match `ls -la` but NOT `lsof`.
        XCTAssertTrue(isDeny(BashPermissionService.evaluate(command: "ls -la", policy: policy(deny: ["ls"]))))
        let lsof = BashPermissionService.evaluate(command: "lsof -i", policy: policy(deny: ["ls"]))
        XCTAssertFalse(isDeny(lsof), "deny rule 'ls' must not match program 'lsof'")
    }

    func testBareRule_matchesBasenameOfAbsolutePath() {
        XCTAssertTrue(isDeny(BashPermissionService.evaluate(command: "/bin/rm -rf x", policy: policy(deny: ["rm"]))))
    }

    // MARK: - Glob & literal rules

    func testGlobRule_prefixMatch() {
        XCTAssertTrue(isDeny(BashPermissionService.evaluate(command: "rm -rf /tmp/x", policy: policy(deny: ["rm -rf *"]))))
        XCTAssertTrue(isDeny(BashPermissionService.evaluate(command: "git push origin main", policy: policy(deny: ["git push*"]))))
    }

    func testGlob_ls_doesNotMatch_lsof() {
        // The documented `ls *` ≠ `lsof` corner.
        let lsof = BashPermissionService.evaluate(command: "lsof", policy: policy(deny: ["ls *"]))
        XCTAssertFalse(isDeny(lsof))
        XCTAssertTrue(isDeny(BashPermissionService.evaluate(command: "ls -la", policy: policy(deny: ["ls *"]))))
    }

    func testLiteralPhraseRule_wordBoundary() {
        // Use a DENY rule: an unmatched ASK rule would be indistinguishable from
        // the default `.ask` for an unknown command, so deny is the clean probe.
        XCTAssertTrue(isDeny(BashPermissionService.evaluate(command: "git push origin", policy: policy(deny: ["git push"]))))
        // "git pushx" must NOT match the literal "git push".
        let pushx = BashPermissionService.evaluate(command: "git pushx", policy: policy(deny: ["git push"]))
        XCTAssertFalse(isDeny(pushx))
    }

    // MARK: - Compound splitting & wrapper stripping

    func testCompoundCommand_denyMatchesAnySegment() {
        XCTAssertTrue(isDeny(BashPermissionService.evaluate(command: "cat x && rm -rf /", policy: policy(deny: ["rm"]))))
        XCTAssertTrue(isDeny(BashPermissionService.evaluate(command: "echo hi; sudo reboot", policy: policy(deny: ["sudo"]))))
        XCTAssertTrue(isDeny(BashPermissionService.evaluate(command: "ls | xargs rm", policy: policy(deny: ["xargs"]))))
    }

    func testEnvAssignmentStripped_forProgramMatch() {
        XCTAssertTrue(isDeny(BashPermissionService.evaluate(command: "FOO=bar npm publish", policy: policy(deny: ["npm"]))))
    }

    func testQuotedSeparatorNotSplit() {
        // `;` inside quotes must not split the command.
        let d = BashPermissionService.evaluate(command: "echo 'a ; b'", policy: policy(deny: ["b"]))
        XCTAssertFalse(isDeny(d), "a separator inside quotes must not create a phantom 'b' segment")
    }

    // MARK: - Allow rules vs command substitution

    func testBareAllowRule_doesNotVouchForCommandSubstitution() {
        // allow "echo" must NOT let `echo $(rm -rf x)` smuggle `rm` — the bare
        // program rule only speaks for `echo`, not the nested command.
        XCTAssertTrue(isAsk(BashPermissionService.evaluate(
            command: "echo $(rm -rf x)", policy: policy(allow: ["echo"]))))
        // Backtick substitution is treated the same.
        XCTAssertTrue(isAsk(BashPermissionService.evaluate(
            command: "echo `whoami`", policy: policy(allow: ["echo"]))))
    }

    func testBareAllowRule_plainCommandStillAllows() {
        XCTAssertTrue(isAllow(BashPermissionService.evaluate(
            command: "echo hello", policy: policy(allow: ["echo"]))))
    }

    func testDenyStillWinsOverSubstitution() {
        // The substitution carve-out only suppresses ALLOW; a deny on the outer
        // program still denies.
        XCTAssertTrue(isDeny(BashPermissionService.evaluate(
            command: "echo $(date)", policy: policy(deny: ["echo"]))))
    }

    func testPhraseAllowRule_vouchesForSubstitution() {
        // A multi-word literal allow rule is specific intent (this is also the
        // shape an "always allow <command>" approval persists), so it still allows
        // even with substitution present.
        XCTAssertTrue(isAllow(BashPermissionService.evaluate(
            command: "echo hi $(date)", policy: policy(allow: ["echo hi"]))))
    }

    // MARK: - Allow rules for COMPOUND commands ("always allow" of a multi-segment command)

    func testCompoundAllowRule_exactWholeCommand_allows() {
        // "Always allow" of a compound command persists the verbatim command as a
        // multi-word rule. None of its segments (`cd app`, `npm test`) equal the
        // whole rule, so only a WHOLE-COMMAND exact match can re-approve it —
        // without that the command re-prompts on EVERY emission despite "always".
        let p = policy(mode: .semiAutomatic, allow: ["cd app && npm test"])
        XCTAssertTrue(isAllow(BashPermissionService.evaluate(command: "cd app && npm test", policy: p)))
    }

    func testCompoundAllowRule_pipeline_exactWholeCommand_allows() {
        let p = policy(mode: .semiAutomatic, allow: ["grep foo src | sort | uniq -c"])
        XCTAssertTrue(isAllow(BashPermissionService.evaluate(
            command: "grep foo src | sort | uniq -c", policy: p)))
    }

    func testCompoundAllowRule_caseInsensitiveExact_allows() {
        // Whole-command exact match is case-insensitive, like the rest of the layer.
        let p = policy(mode: .semiAutomatic, allow: ["cd App && NPM Test"])
        XCTAssertTrue(isAllow(BashPermissionService.evaluate(command: "cd app && npm test", policy: p)))
    }

    func testCompoundAllowRule_appendedSegment_doesNotSmuggle() {
        // The whole-command match must be EXACT, never a prefix — otherwise
        // `<allowed compound> && rm -rf ~` would ride in on the allow.
        let p = policy(mode: .semiAutomatic, allow: ["cd app && npm test"])
        let d = BashPermissionService.evaluate(command: "cd app && npm test && rm -rf ~", policy: p)
        XCTAssertFalse(isAllow(d), "an appended segment must not be allowed by the exact compound rule")
    }

    func testCompoundAllowRule_denySegmentStillWins() {
        // Deny precedence is unaffected: a deny-matched segment in an otherwise
        // exactly-allowed compound still denies (deny is evaluated before allow).
        let p = policy(mode: .semiAutomatic, allow: ["cd app && rm -rf build"], deny: ["rm"])
        XCTAssertTrue(isDeny(BashPermissionService.evaluate(command: "cd app && rm -rf build", policy: p)))
    }

    func testSingleSegmentPrefixAllowRule_stillMatches() {
        // Regression: the whole-command exact addition must not break the existing
        // per-segment prefix match for a single-segment multi-word rule.
        let p = policy(mode: .semiAutomatic, allow: ["git push"])
        XCTAssertTrue(isAllow(BashPermissionService.evaluate(command: "git push origin main", policy: p)))
    }

    func testCompoundAllowRule_internalWhitespaceVariation_stillAllows() {
        // "Always allow" persists the verbatim command; a re-emission with different
        // internal whitespace (extra spaces, a newline) must still match — the
        // whole-command compare normalizes whitespace (same as decisionKey), so an
        // always-allowed compound command doesn't re-prompt over cosmetic spacing.
        let p = policy(mode: .semiAutomatic, allow: ["cd app && npm test"])
        XCTAssertTrue(isAllow(BashPermissionService.evaluate(command: "cd  app  &&  npm  test", policy: p)))
        XCTAssertTrue(isAllow(BashPermissionService.evaluate(command: "cd app &&\nnpm test", policy: p)))
        // The normalization must NOT defeat the no-smuggling guard.
        XCTAssertFalse(isAllow(BashPermissionService.evaluate(
            command: "cd  app  &&  npm  test  &&  rm -rf ~", policy: p)))
    }

    // MARK: - decisionKey

    func testDecisionKey_normalizesWhitespace() {
        XCTAssertEqual(
            BashPermissionService.decisionKey(for: "  ls   -la \n"),
            BashPermissionService.decisionKey(for: "ls -la"))
    }

    func testDecisionKey_isCaseInsensitive() {
        // Case-folded so a recorded one-shot decision is consumed when the model
        // re-emits the same command with different casing (consistent with the
        // case-insensitive rule layer).
        XCTAssertEqual(
            BashPermissionService.decisionKey(for: "RM -rf Foo"),
            BashPermissionService.decisionKey(for: "rm -rf foo"))
    }

    // MARK: - Rule list hygiene

    func testRuleWhitespaceTrimmed_blankSkipped() {
        // `firstMatch` trims each rule then skips blank ones. A whitespace-PADDED rule
        // must still match (trimmed to `rm`) — discriminating, since an untrimmed
        // "  rm  " would match no program. A truly blank rule blocks nothing.
        XCTAssertTrue(isDeny(BashPermissionService.evaluate(
            command: "rm -rf /", policy: policy(deny: ["  rm  "]))),
        "a padded deny rule must be trimmed and still match")
        XCTAssertFalse(isDeny(BashPermissionService.evaluate(
            command: "rm -rf /", policy: policy(deny: ["", "   ", "\n"]))),
        "blank deny rules must not block a command")
    }

    // MARK: - Segment splitting edges

    func testNewlineSeparator_splitsAndDeniesSegment() {
        // A newline is a segment separator too, so a deny rule must catch a program
        // smuggled onto a second line.
        XCTAssertTrue(isDeny(BashPermissionService.evaluate(
            command: "echo a\nrm -rf /", policy: policy(deny: ["rm"]))))
    }

    func testEscapedSeparator_doesNotSplit() {
        // A backslash-escaped `;` is literal, not a separator — `echo a\; echo b` stays
        // ONE segment, so there is no standalone `echo b` segment. Probe with the
        // multi-word literal deny `echo b` (matches only a standalone `echo b` segment):
        // it must NOT fire. Discriminating — a regression that split on `\;` WOULD
        // create an `echo b` segment and trip this deny.
        let d = BashPermissionService.evaluate(
            command: #"echo a\; echo b"#, policy: policy(deny: ["echo b"]))
        XCTAssertFalse(isDeny(d), "an escaped separator must not create a standalone 'echo b' segment")
    }

    func testConsecutiveSeparators_dropEmptySegments() {
        // `;;` yields an empty middle segment which splitSegments must drop. Assert the
        // split DIRECTLY — an undropped empty segment changes the result (the indirect
        // "rm is denied" check would pass either way, since leadingProgram("") is "").
        XCTAssertEqual(
            BashPermissionService.splitSegments("cat x ;; rm -rf /"),
            ["cat x", "rm -rf /"])
    }

    // MARK: - Glob metacharacter safety

    func testGlobMetacharsAreLiteral() {
        // A `.` in a glob rule must match a literal dot, NOT "any character" — otherwise
        // `cat *.txt` would also match `cat aXtxt`.
        XCTAssertTrue(isDeny(BashPermissionService.evaluate(
            command: "cat a.txt", policy: policy(deny: ["cat *.txt"]))))
        let xtxt = BashPermissionService.evaluate(command: "cat aXtxt", policy: policy(deny: ["cat *.txt"]))
        XCTAssertFalse(isDeny(xtxt), "the '.' in a glob must be literal, not a regex wildcard")
    }

    func testGlobRule_matchesSegmentOfCompound() {
        // A glob is tested against the whole command AND each segment, so it catches a
        // matching program smuggled into a later segment of a compound command — even
        // when the command as a whole doesn't start with the glob's prefix.
        XCTAssertTrue(isDeny(BashPermissionService.evaluate(
            command: "cat x && rm -rf /tmp/y", policy: policy(deny: ["rm -rf *"]))))
        // And a glob that matches NO segment does not fire.
        let safe = BashPermissionService.evaluate(
            command: "cat x && grep y z", policy: policy(deny: ["rm -rf *"]))
        XCTAssertFalse(isDeny(safe), "a glob matching no segment must not deny")
    }

    // MARK: - Program extraction edges

    func testQuotedEnvAssignmentWithSpace_programResolves() {
        // A quoted env value containing a space stays one token, so the leading program
        // after stripping assignments is `rm` — a deny rule must still match.
        XCTAssertTrue(isDeny(BashPermissionService.evaluate(
            command: #"FOO="a b" rm -rf x"#, policy: policy(deny: ["rm"]))))
    }

    func testEnvIsLeadingProgram_notReadOnly() {
        // `env` is NOT stripped (it IS the effective program) and is not in the
        // read-only set, so `env FOO=x rm` falls through to review, not auto-allow.
        XCTAssertTrue(isAsk(BashPermissionService.evaluate(command: "env FOO=x rm", policy: policy())))
        // And a deny rule on `env` matches it.
        XCTAssertTrue(isDeny(BashPermissionService.evaluate(
            command: "env FOO=x rm", policy: policy(deny: ["env"]))))
    }

    func testSudoDenyRule_matchesSudoSegment() {
        XCTAssertTrue(isDeny(BashPermissionService.evaluate(
            command: "sudo rm -rf /", policy: policy(deny: ["sudo"]))))
    }

    func testPureEnvAssignment_noProgram_asks() {
        // A command that is ONLY an env assignment has no program → not read-only,
        // not matched by any rule → default ask.
        XCTAssertTrue(isAsk(BashPermissionService.evaluate(command: "FOO=bar", policy: policy())))
    }

    // MARK: - Read-only classification edges

    func testReadOnlyBypass_isCaseInsensitive() {
        // The read-only auto-allow folds case like the rule layer: `LS`/`CAT` resolve
        // to /bin/ls, /bin/cat on macOS, so they auto-allow just like the lowercase form.
        XCTAssertTrue(isAllow(BashPermissionService.evaluate(command: "LS -la", policy: policy())))
        XCTAssertTrue(isAllow(BashPermissionService.evaluate(command: "CAT file.txt", policy: policy())))
        // …but folding must not OVER-allow: an uppercased NON-read-only program (`MAKE`
        // is not in the read-only set) still requires review.
        XCTAssertTrue(isAsk(BashPermissionService.evaluate(command: "MAKE install", policy: policy())))
    }

    func testInputRedirect_doesNotDisqualifyReadOnly() {
        // Only OUTPUT redirection (`>`) disqualifies the read-only bypass; an input
        // redirect (`<`) is a read and stays allowed. Documents the `<`/`>` asymmetry.
        XCTAssertTrue(isAllow(BashPermissionService.evaluate(command: "cat < file.txt", policy: policy())))
    }

    // MARK: - Case-insensitive rule matching (Finding F1)

    func testRuleMatching_isCaseInsensitive() {
        // macOS's case-insensitive filesystem resolves `RM` → /bin/rm, so a deny rule
        // `rm` MUST still block `RM -rf /` — otherwise the explicit deny is silently
        // downgraded to a review (deny → ask). Program, glob, and multi-word literal
        // rules all match case-insensitively.
        XCTAssertTrue(isDeny(BashPermissionService.evaluate(command: "RM -rf /", policy: policy(deny: ["rm"]))))
        XCTAssertTrue(isDeny(BashPermissionService.evaluate(command: "rm -rf /", policy: policy(deny: ["RM"]))))
        XCTAssertTrue(isDeny(BashPermissionService.evaluate(command: "GIT PUSH origin", policy: policy(deny: ["git push*"]))))
        XCTAssertTrue(isDeny(BashPermissionService.evaluate(command: "GIT PUSH origin", policy: policy(deny: ["git push"]))))
        // The word-boundary guard still holds across cases: deny `ls` ≠ `LSOF`.
        XCTAssertFalse(isDeny(BashPermissionService.evaluate(command: "LSOF -i", policy: policy(deny: ["ls"]))))
    }

    // MARK: - T22b fail-closed read-only gates (env assignments, sort, uniq, node)

    func testReadOnlyBypass_leadingEnvAssignmentFailsClosed() {
        for cmd in [
            "FOO=bar ls",
            "NODE_OPTIONS=--require=./evil.js ls",
            "DYLD_INSERT_LIBRARIES=/tmp/evil.dylib cat file.txt",
            "PATH=/tmp/evil ls -la",
            "< in.txt NODE_OPTIONS=evil cat",
            "LC_ALL=C sort file.txt",
            "NODE_OPTIONS='--require ./evil.js' node --check app.js",
            "DYLD_INSERT_LIBRARIES=evil.dylib node --version",
        ] {
            XCTAssertTrue(
                isAsk(BashPermissionService.evaluate(command: cmd, policy: policy())),
                "leading env assignment must disqualify read-only bypass: \(cmd)")
        }
        // Env-like argument AFTER the program is still a normal argument, not an env assignment.
        XCTAssertTrue(isAllow(BashPermissionService.evaluate(command: "echo FOO=bar", policy: policy())))
        XCTAssertTrue(isAllow(BashPermissionService.evaluate(command: "grep FOO=bar file.txt", policy: policy())))
    }

    func testSortGate_pureReadAllowed_mutatingOrUnknownFailsClosed() {
        XCTAssertFalse(BashConstants.readOnlyPrograms.contains("sort"))
        XCTAssertTrue(BashConstants.writesWithoutRedirection.contains("sort"))

        for safe in [
            "sort file.txt",
            "sort -rn -u file.txt",
            "sort -k2,2 -t, -nr file.txt",
            "sort -k 2,2 -t : file.txt",
            "sort -t - -k1,1 file.txt",
            "sort --numeric-sort --reverse --unique file.txt",
            "sort --key=2,2 --field-separator=, file.txt",
            "sort --check=quiet file.txt",
            "cat a.txt | sort -u",
            "sort -- -o file.txt",
        ] {
            XCTAssertTrue(
                isAllow(BashPermissionService.evaluate(command: safe, policy: policy())),
                "pure-read sort must auto-allow: \(safe)")
        }

        for unsafe in [
            "sort -o out.txt in.txt",
            "sort -oout.txt in.txt",
            "sort -ro out.txt in.txt",
            "sort in.txt -o out.txt",
            "sort --output=out.txt in.txt",
            "sort --output out.txt in.txt",
            "sort -T /tmp in.txt",
            "sort --temporary-directory=/tmp in.txt",
            "sort --compress-program=sh in.txt",
            "sort --files0-from=list.txt",
            "sort --future-unknown-flag in.txt",
            "sort -k -o out.txt",
            "sort -t -o out.txt",
            "sort $FLAGS in.txt",
        ] {
            let decision = BashPermissionService.evaluate(command: unsafe, policy: policy())
            XCTAssertTrue(isAsk(decision), "unsafe sort must fail closed to .ask: \(unsafe) -> \(decision)")
            if case .ask(let reason) = decision {
                XCTAssertTrue(reason.contains("sort"), "reason should name sort: \(reason)")
            }
        }
    }

    func testUniqGate_flagAndPositionalArityGated_twoPositionalArgsFailClosed() {
        XCTAssertFalse(BashConstants.readOnlyPrograms.contains("uniq"))
        XCTAssertTrue(BashConstants.writesWithoutRedirection.contains("uniq"))

        for safe in [
            "sort file.txt | uniq",
            "sort file.txt | uniq -c",
            "uniq -c -i -u file.txt",
            "uniq -ci file.txt",
            "uniq -f 1 -s 2 file.txt",
            "uniq -cf2 -s 1 file.txt",
            "uniq --count --repeated --ignore-case --unique file.txt",
            "uniq --skip-fields=1 --skip-chars 2 file.txt",
            "uniq -",
            "uniq -- -weird.txt",
            "uniq < in.txt",
        ] {
            XCTAssertTrue(
                isAllow(BashPermissionService.evaluate(command: safe, policy: policy())),
                "safe uniq (<=1 positional arg) must auto-allow: \(safe)")
        }

        for unsafe in [
            "uniq in.txt out.txt",
            "uniq -c in.txt out.txt",
            "uniq - out.txt",
            "uniq '' out.txt",
            "uniq \"\" out.txt",
            "uniq -- in.txt out.txt",
            "uniq -- -c out.txt",
            "uniq -f 1 in.txt out.txt",
            "uniq -f in.txt out.txt",
            "uniq -D file.txt",
            "uniq --all-repeated file.txt",
            "uniq --unknown file.txt",
            "uniq *.txt",
            "uniq {a,b}.txt",
            "uniq $FILES",
        ] {
            let decision = BashPermissionService.evaluate(command: unsafe, policy: policy())
            XCTAssertTrue(isAsk(decision), "unsafe uniq must fail closed to .ask: \(unsafe) -> \(decision)")
            if case .ask(let reason) = decision {
                XCTAssertTrue(reason.contains("uniq"), "reason should name uniq: \(reason)")
            }
        }
    }

    func testNodeGate_onlyCheckAndVersionAllowed_executionAndInjectionFailClosed() {
        XCTAssertFalse(BashConstants.readOnlyPrograms.contains("node"))

        for safe in [
            "node --version",
            "node -v",
            "node --check app.js",
            "node -c src/index.mjs",
            "node --check a.js b.js",
            "node --check src/*.js",
            "node --check app.js && node --check b.js",
            "rg foo src | sort -rn | uniq -c",
        ] {
            XCTAssertTrue(
                isAllow(BashPermissionService.evaluate(command: safe, policy: policy())),
                "safe node check/version must auto-allow: \(safe)")
        }

        for unsafe in [
            "node",
            "node app.js",
            "node --check",
            "node -c",
            "node app.js --check",
            "node -ce 'console.log(1)'",
            "node --check -e 'console.log(1)'",
            "node --check -r ./evil.js app.js",
            "node -r ./evil.js --check app.js",
            "node --check --import ./evil.js app.js",
            "node --check --loader ./evil.js app.js",
            "node --check -- -e evil",
            "node --version extra",
            "node -v -e '1'",
            "node --check app.js > out.txt",
            "node --check app.js < /dev/null",
            "node --check $(whoami).js",
            "node --check *",
            "node --check $ARGS",
            "NODE_OPTIONS=--require=./evil.js node --check app.js",
            "python3 -m py_compile app.py",
            "awk '{print}' file.txt",
            "sed -n '1p' file.txt",
        ] {
            XCTAssertTrue(
                isAsk(BashPermissionService.evaluate(command: unsafe, policy: policy())),
                "unsafe node/interpreter invocation must fail closed to .ask: \(unsafe)")
        }
    }

    // MARK: - A-P1.2: python version probe & actionable review reasons

    func testPythonGate_onlyVersionAllowed_executionAndInjectionFailClosed() {
        XCTAssertFalse(BashConstants.readOnlyPrograms.contains("python3"))
        XCTAssertFalse(BashConstants.readOnlyPrograms.contains("python"))

        for safe in [
            "python3 --version",
            "python3 -V",
            "python --version",
            "python -V",
            "PYTHON3 --version",
            "python3 --version && node --version",
        ] {
            XCTAssertTrue(
                isAllow(BashPermissionService.evaluate(command: safe, policy: policy())),
                "single-arg python version probe must auto-allow: \(safe)")
        }

        for unsafe in [
            "python3",
            "python",
            "python3 -v",
            "python -v",
            "python3 -c 'print(1)'",
            "python3 -m py_compile app.py",
            "python3 app.py",
            "python3 --version extra",
            "python3 -V -c 'print(1)'",
            "python3 --version > out.txt",
            "python3 --version < /dev/null",
            "python3 --version $(whoami)",
            "PYTHONPATH=/tmp/evil python3 --version",
            "PYTHONSTARTUP=/tmp/evil.py python3 --version",
            "DYLD_INSERT_LIBRARIES=evil.dylib python3 --version",
            "for f in *.js; do node --check \"$f\"; done",
            "rm -rf build",
            "awk '{print}' file.txt",
            "sed -n '1p' file.txt",
        ] {
            XCTAssertTrue(
                isAsk(BashPermissionService.evaluate(command: unsafe, policy: policy())),
                "unsafe python/shell construct must fail closed to .ask: \(unsafe)")
        }
    }

    func testAskReason_surfacesUncoveredProgramsAndShellConstructs() {
        func askReason(_ command: String) -> String {
            let decision = BashPermissionService.evaluate(command: command, policy: policy())
            guard case .ask(let reason) = decision else {
                XCTFail("expected .ask for \(command), got \(decision)")
                return ""
            }
            return reason
        }

        XCTAssertTrue(askReason("make install").contains("`make`"))
        let compound = askReason("ls && npm test && rm -rf build")
        XCTAssertTrue(compound.contains("`npm`") && compound.contains("`rm`"), compound)
        XCTAssertFalse(compound.contains("`ls`"), compound)
        XCTAssertTrue(askReason("for f in *.js; do node --check \"$f\"; done").contains("`for`"))
        XCTAssertTrue(askReason("echo hi > out.txt").contains("output redirection"))
        XCTAssertTrue(askReason("cat $(whoami).txt").contains("substitution"))
        XCTAssertTrue(askReason("FOO=bar ls").contains("environment variable assignment"))
        XCTAssertTrue(askReason("(ls -la)").contains("subshell"))
        XCTAssertTrue(askReason("node app.js").contains("`node`") && askReason("node app.js").contains("--check"))
        XCTAssertTrue(askReason("python3 -c '1'").contains("`python3`") && askReason("python3 -c '1'").contains("--version"))
        XCTAssertTrue(askReason("rg --pre=sh foo").contains("`rg`") && askReason("rg --pre=sh foo").contains("unrecognised flag"))
    }

    func testStrictTokenizer_escapesAnsiCQuotesAndDoubleQuotedDollarExpansion() {
        for safe in [
            #"sort my\ file.txt"#,
            #"sort "my\"file.txt""#,
            "sort -t $'\\t' data.txt",
            "sort -t $'a\\tb' data.txt",
        ] {
            XCTAssertTrue(
                isAllow(BashPermissionService.evaluate(command: safe, policy: policy())),
                "safe escaped/ANSI-C sort command must auto-allow: \(safe)")
        }

        for unsafe in [
            #"sort "$HOME/data.txt""#,
            "sort \"trailing\\",
            "sort trailing\\",
            "sort $'unclosed",
            "uniq 'unclosed",
        ] {
            XCTAssertTrue(
                isAsk(BashPermissionService.evaluate(command: unsafe, policy: policy())),
                "expanded or malformed gated command must fail closed to .ask: \(unsafe)")
        }
    }

    func testGatedArguments_leadingInputRedirectsAndNumericFD() {
        for safe in [
            "< data.txt sort -u",
            "0< data.txt sort -u",
            "0<data.txt sort -u",
        ] {
            XCTAssertTrue(
                isAllow(BashPermissionService.evaluate(command: safe, policy: policy())),
                "leading simple input redirect on read-only sort must auto-allow: \(safe)")
        }

        for unsafe in [
            "< data.txt node --version",
            "<<EOF sort",
            "<<<hello sort",
            "<&3 sort",
        ] {
            XCTAssertTrue(
                isAsk(BashPermissionService.evaluate(command: unsafe, policy: policy())),
                "disallowed leading redirect on gated command must fail closed to .ask: \(unsafe)")
        }

        XCTAssertFalse(BashPermissionService.isReadOnlySortSegment("<"))
        XCTAssertFalse(BashPermissionService.isReadOnlySortSegment("< data.txt"))
        XCTAssertFalse(BashPermissionService.isReadOnlySortSegment("FOO=1 sort data.txt"))
        XCTAssertFalse(BashPermissionService.isReadOnlySortSegment("sort 'unclosed"))
        XCTAssertFalse(BashPermissionService.isReadOnlyUniqSegment("uniq 'unclosed"))
    }

    func testSortGate_longOperandFlagsWithoutEquals() {
        for safe in [
            "sort --key 2,2 data.txt",
            "sort --field-separator - data.txt",
            "sort --field-separator : data.txt",
        ] {
            XCTAssertTrue(
                isAllow(BashPermissionService.evaluate(command: safe, policy: policy())),
                "pure-read sort long operand flag must auto-allow: \(safe)")
        }

        for unsafe in [
            "sort --key",
            "sort --key '' data.txt",
            #"sort --key "$K" data.txt"#,
            "sort --key -o data.txt",
            "sort --field-separator --output data.txt",
        ] {
            XCTAssertTrue(
                isAsk(BashPermissionService.evaluate(command: unsafe, policy: policy())),
                "invalid or suspicious sort long operand must fail closed to .ask: \(unsafe)")
        }
    }

    func testAskReason_emptyLeadingProgramAndAllSlashProgram() {
        let decision = BashPermissionService.evaluate(command: "< input.txt", policy: policy())
        guard case .ask(let reason) = decision else {
            return XCTFail("expected .ask for redirect-only command, got \(decision)")
        }
        XCTAssertEqual(reason, "Command is not pre-approved and is not read-only — requires review.")
        XCTAssertEqual(BashPermissionService.leadingProgram(of: "///"), "")
    }
}
