import XCTest

@testable import NanoTeams

/// Pure decision-logic pins for the computer-use permission evaluator.
final class ComputerUsePermissionServiceTests: XCTestCase {

    private func policy(
        mode: ComputerUseMode = .manual,
        judgeEnabled: Bool = true,
        restriction: ComputerUseRestrictionLevel = .standard,
        allowlist: [String] = [],
        typing: [String] = [],
        keys: [String] = [],
        gateFirstCaptureOnly: Bool = true
    ) -> ComputerUsePolicy {
        ComputerUsePolicy(
            mode: mode, judgeEnabled: judgeEnabled, restrictionLevel: restriction,
            targetAppAllowlist: allowlist, blockedTypingPatterns: typing, blockedKeyCombos: keys,
            gateFirstCaptureOnly: gateFirstCaptureOnly)
    }

    private func input(
        _ action: ComputerUseAction,
        isSelf: Bool = false, allowed: Bool = true, session: Bool = false,
        bounds: Bool? = nil, captured: Bool = false
    ) -> ComputerUseEvalInput {
        ComputerUseEvalInput(
            action: action, isSelfTarget: isSelf, targetAllowedByAllowlist: allowed,
            sessionPreApproved: session, clickInBounds: bounds, captureAlreadyOccurredThisRun: captured)
    }

    private func isDeny(_ d: ComputerUsePermissionDecision) -> Bool { if case .deny = d { return true }; return false }
    private func isAsk(_ d: ComputerUsePermissionDecision) -> Bool { if case .ask = d { return true }; return false }
    private func isAllow(_ d: ComputerUsePermissionDecision) -> Bool { if case .allow = d { return true }; return false }

    func testSelfGuard_deniesInEveryMode() {
        let click = ComputerUseAction.click(x: 1, y: 1, button: "left", double: false, target: "NanoTeams")
        for mode: ComputerUseMode in [.off, .manual, .auto] {
            let d = ComputerUsePermissionService.evaluate(input(click, isSelf: true), policy: policy(mode: mode))
            XCTAssertTrue(isDeny(d), "self-target must deny in mode \(mode)")
        }
    }

    func testOutOfBounds_denies() {
        let click = ComputerUseAction.click(x: 9999, y: 9999, button: "left", double: false, target: nil)
        XCTAssertTrue(isDeny(ComputerUsePermissionService.evaluate(input(click, bounds: false), policy: policy())))
    }

    func testOff_deniesAll() {
        let click = ComputerUseAction.click(x: 1, y: 1, button: "left", double: false, target: nil)
        XCTAssertTrue(isDeny(ComputerUsePermissionService.evaluate(input(click, bounds: true), policy: policy(mode: .off))))
    }

    func testBlockedTypingPattern_denies() {
        let type = ComputerUseAction.typeText(text: "my password is hunter2", target: nil)
        let d = ComputerUsePermissionService.evaluate(input(type), policy: policy(typing: ["password"]))
        XCTAssertTrue(isDeny(d))
    }

    func testBlockedKeyCombo_denies() {
        let key = ComputerUseAction.pressKey(keys: "cmd+q", target: nil)
        let d = ComputerUsePermissionService.evaluate(input(key), policy: policy(keys: ["cmd\\+q"]))
        XCTAssertTrue(isDeny(d))
    }

    func testAllowlistViolation_denies() {
        let click = ComputerUseAction.click(x: 1, y: 1, button: "left", double: false, target: "SomeApp")
        let d = ComputerUsePermissionService.evaluate(input(click, allowed: false, bounds: true), policy: policy(allowlist: ["Safari"]))
        XCTAssertTrue(isDeny(d))
    }

    func testSessionPreApproved_allows() {
        let click = ComputerUseAction.click(x: 1, y: 1, button: "left", double: false, target: "Safari")
        let d = ComputerUsePermissionService.evaluate(input(click, session: true, bounds: true), policy: policy())
        XCTAssertTrue(isAllow(d))
    }

    func testFirstCapture_asksInManual_thenAllows() {
        let capture = ComputerUseAction.capture(target: "screen", windowTitle: nil)
        XCTAssertTrue(isAsk(ComputerUsePermissionService.evaluate(input(capture, captured: false), policy: policy())))
        XCTAssertTrue(isAllow(ComputerUsePermissionService.evaluate(input(capture, captured: true), policy: policy())))
    }

    func testCaptureInAuto_allowsWithoutJudge() {
        let capture = ComputerUseAction.capture(target: "screen", windowTitle: nil)
        XCTAssertTrue(isAllow(ComputerUsePermissionService.evaluate(input(capture), policy: policy(mode: .auto))))
    }

    func testAction_asksForHumanOrJudge() {
        let click = ComputerUseAction.click(x: 10, y: 10, button: "left", double: false, target: nil)
        XCTAssertTrue(isAsk(ComputerUsePermissionService.evaluate(input(click, bounds: true), policy: policy(mode: .manual))))
        XCTAssertTrue(isAsk(ComputerUsePermissionService.evaluate(input(click, bounds: true), policy: policy(mode: .auto))))
    }

    // MARK: - Semi-automatic (read-only auto-allowed, mutating asks human)

    func testSemiAutomatic_capture_allowsWithoutPrompt() {
        // "Only reading is allowed" — every capture auto-allows in Semi (no
        // first-capture privacy prompt; the user opted into auto reads), unlike
        // Manual which confirms the first screen-share.
        let capture = ComputerUseAction.capture(target: "screen", windowTitle: nil)
        XCTAssertTrue(isAllow(ComputerUsePermissionService.evaluate(
            input(capture, captured: false), policy: policy(mode: .semiAutomatic))))
        XCTAssertTrue(isAllow(ComputerUsePermissionService.evaluate(
            input(capture, captured: true), policy: policy(mode: .semiAutomatic))))
        // Even with per-capture gating off, Semi never prompts for a read.
        XCTAssertTrue(isAllow(ComputerUsePermissionService.evaluate(
            input(capture, captured: false), policy: policy(mode: .semiAutomatic, gateFirstCaptureOnly: false))))
    }

    func testSemiAutomatic_scroll_allows() {
        let scroll = ComputerUseAction.scroll(x: 5, y: 5, dx: 0, dy: -3, target: nil)
        XCTAssertTrue(isAllow(ComputerUsePermissionService.evaluate(
            input(scroll, bounds: true), policy: policy(mode: .semiAutomatic))))
    }

    func testSemiAutomatic_mutatingActions_ask() {
        // click / type / key are NOT read-only → review (the gate routes these to
        // the human in Semi-automatic, exactly like Manual).
        let mutating: [ComputerUseAction] = [
            .click(x: 10, y: 10, button: "left", double: false, target: nil),
            .typeText(text: "hello", target: nil),
            .pressKey(keys: "cmd+s", target: nil),
        ]
        for action in mutating {
            XCTAssertTrue(isAsk(ComputerUsePermissionService.evaluate(
                input(action, bounds: true), policy: policy(mode: .semiAutomatic))),
            "\(action) must ask in Semi-automatic (not read-only)")
        }
    }

    /// `ToolHandlerRegistry.computerUseMutatingTools` is a NAME list, and the evaluator is the
    /// thing it claims to describe: under Semi-automatic exactly those three tools' actions
    /// reach the review tier, and the other two (capture, scroll) are auto-allowed. The
    /// resolver withholds the trio with no human on the strength of this pin.
    func testSemiAutomatic_theMutatingTrioIsExactlyWhatAsks() {
        XCTAssertTrue(ToolHandlerRegistry.computerUseMutatingTools.isSubset(of: ToolHandlerRegistry.computerUseTools))
        XCTAssertEqual(ToolHandlerRegistry.computerUseMutatingTools, [ToolNames.uiClick, ToolNames.uiType, ToolNames.uiKey])
        let byTool: [(String, ComputerUseAction)] = [
            (ToolNames.uiClick, .click(x: 10, y: 10, button: "left", double: false, target: nil)),
            (ToolNames.uiType, .typeText(text: "hello", target: nil)),
            (ToolNames.uiKey, .pressKey(keys: "cmd+s", target: nil)),
            (ToolNames.uiScroll, .scroll(x: 5, y: 5, dx: 0, dy: -3, target: nil)),
            (ToolNames.screenCapture, .capture(target: "screen", windowTitle: nil)),
        ]
        XCTAssertEqual(Set(byTool.map(\.0)), ToolHandlerRegistry.computerUseTools, "every tool of the family has a row")
        for (tool, action) in byTool {
            let decision = ComputerUsePermissionService.evaluate(
                input(action, bounds: true, captured: false), policy: policy(mode: .semiAutomatic))
            if ToolHandlerRegistry.computerUseMutatingTools.contains(tool) {
                XCTAssertTrue(isAsk(decision), "\(tool) must ask under Semi-automatic")
            } else {
                XCTAssertTrue(isAllow(decision), "\(tool) is the read-only tier and must auto-allow")
            }
        }
    }

    func testSemiAutomatic_hardDenyRulesStillApply() {
        // The read-only auto-allow sits BELOW every deny tier.
        let p = policy(mode: .semiAutomatic, typing: ["password"], keys: ["cmd\\+q"], gateFirstCaptureOnly: false)
        // Self-guard.
        let selfClick = ComputerUseAction.click(x: 1, y: 1, button: "left", double: false, target: "NanoTeams")
        XCTAssertTrue(isDeny(ComputerUsePermissionService.evaluate(input(selfClick, isSelf: true), policy: p)))
        // Blocked typing.
        let type = ComputerUseAction.typeText(text: "my password", target: nil)
        XCTAssertTrue(isDeny(ComputerUsePermissionService.evaluate(input(type), policy: p)))
        // Blocked key combo.
        let key = ComputerUseAction.pressKey(keys: "cmd+q", target: nil)
        XCTAssertTrue(isDeny(ComputerUsePermissionService.evaluate(input(key), policy: p)))
        // Off master switch (mode off) — N/A here, but allowlist violation must deny.
        let click = ComputerUseAction.click(x: 1, y: 1, button: "left", double: false, target: "SomeApp")
        XCTAssertTrue(isDeny(ComputerUsePermissionService.evaluate(
            input(click, allowed: false, bounds: true), policy: policy(mode: .semiAutomatic, allowlist: ["Safari"]))))
    }

    // MARK: - Precedence & ordering corners

    private func reason(_ d: ComputerUsePermissionDecision) -> String? {
        switch d {
        case .deny(let r), .ask(let r): return r
        case .allow: return nil
        }
    }

    /// Twin of `BashPermissionServiceTests.testEveryReason_isWrittenInTheThirdPerson` — same
    /// route (the gate's no-human arm interpolates these), same defect: the capture reason read
    /// "confirm sharing your screen" and the mutating-action reason was a bare imperative
    /// ("Confirm this action."), both aimed at the one party that cannot act on them.
    func testEveryReason_isWrittenInTheThirdPerson() {
        let click = ComputerUseAction.click(x: 1, y: 1, button: "left", double: false, target: "SomeApp")
        let capture = ComputerUseAction.capture(target: "screen", windowTitle: nil)
        let typing = ComputerUseAction.typeText(text: "hunter2", target: "SomeApp")
        let cases: [(String, ComputerUsePermissionDecision)] = [
            ("self-guard", ComputerUsePermissionService.evaluate(
                input(click, isSelf: true), policy: policy(mode: .manual))),
            ("out of bounds", ComputerUsePermissionService.evaluate(
                input(click, bounds: false), policy: policy(mode: .manual))),
            ("mode off", ComputerUsePermissionService.evaluate(
                input(click), policy: policy(mode: .off))),
            ("blocked typing", ComputerUsePermissionService.evaluate(
                input(typing), policy: policy(mode: .manual, typing: ["hunter2"]))),
            ("allowlist", ComputerUsePermissionService.evaluate(
                input(click, allowed: false), policy: policy(mode: .manual, allowlist: ["Safari"]))),
            ("first capture", ComputerUsePermissionService.evaluate(
                input(capture), policy: policy(mode: .manual))),
            ("mutating action", ComputerUsePermissionService.evaluate(
                input(click), policy: policy(mode: .manual))),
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

    func testSelfGuard_winsOverOffMode() {
        let click = ComputerUseAction.click(x: 1, y: 1, button: "left", double: false, target: "NanoTeams")
        let d = ComputerUsePermissionService.evaluate(input(click, isSelf: true), policy: policy(mode: .off))
        XCTAssertTrue(reason(d)?.contains("NanoTeams") ?? false, "self-guard reason should win over Off")
    }

    func testOutOfBounds_winsOverAutoJudge() {
        let click = ComputerUseAction.click(x: 9999, y: 9999, button: "left", double: false, target: nil)
        let d = ComputerUsePermissionService.evaluate(input(click, bounds: false), policy: policy(mode: .auto))
        XCTAssertTrue(reason(d)?.contains("outside") ?? false, "out-of-bounds should deny before the judge")
    }

    func testSessionPreApproved_beatsCaptureGate() {
        // A capture that would otherwise ask (first this run) is allowed when the app is pre-approved.
        let capture = ComputerUseAction.capture(target: "Safari", windowTitle: nil)
        let d = ComputerUsePermissionService.evaluate(input(capture, session: true, captured: false), policy: policy())
        XCTAssertTrue(isAllow(d))
    }

    func testGateFirstCaptureOnlyFalse_asksEveryCapture() {
        let capture = ComputerUseAction.capture(target: "screen", windowTitle: nil)
        let p = policy(gateFirstCaptureOnly: false)
        XCTAssertTrue(isAsk(ComputerUsePermissionService.evaluate(input(capture, captured: false), policy: p)))
        XCTAssertTrue(isAsk(ComputerUsePermissionService.evaluate(input(capture, captured: true), policy: p)))
    }

    func testBlockedKeyCombo_doesNotBlockTyping() {
        // The key denylist applies to ui_key, not to typing the same text.
        let type = ComputerUseAction.typeText(text: "cmd+q", target: nil)
        let d = ComputerUsePermissionService.evaluate(input(type), policy: policy(keys: ["cmd\\+q"]))
        XCTAssertTrue(isAsk(d))
    }

    func testEmptyAllowlist_allows() {
        let click = ComputerUseAction.click(x: 1, y: 1, button: "left", double: false, target: "AnyApp")
        // allowed:true models an empty allowlist (no restriction).
        XCTAssertFalse(isDeny(ComputerUsePermissionService.evaluate(input(click, allowed: true, bounds: true), policy: policy())))
    }

    // MARK: - LLM Judge decoupling (judgeEnabled × restrictions 4-way matrix)

    func testJudgeOff_auto_allowsActionsWithoutReview() {
        // Every action kind that would otherwise .ask runs without the judge.
        let p = policy(mode: .auto, judgeEnabled: false)
        let actions: [ComputerUseAction] = [
            .click(x: 10, y: 10, button: "left", double: false, target: nil),
            .typeText(text: "hello", target: nil),
            .pressKey(keys: "cmd+s", target: nil),
            .scroll(x: 5, y: 5, dx: 0, dy: -3, target: nil),
        ]
        for action in actions {
            let d = ComputerUsePermissionService.evaluate(input(action, bounds: true), policy: p)
            XCTAssertTrue(isAllow(d), "judgeEnabled=false in Auto must allow \(action) without review")
        }
    }

    func testJudgeOff_manualAndSemiAutomatic_stillAskHuman() {
        // Disabling the Auto judge must never bypass human approval in Manual or Semi-automatic.
        let click = ComputerUseAction.click(x: 10, y: 10, button: "left", double: false, target: nil)
        for mode in [ComputerUseMode.manual, .semiAutomatic] {
            let d = ComputerUsePermissionService.evaluate(
                input(click, bounds: true), policy: policy(mode: mode, judgeEnabled: false))
            XCTAssertTrue(isAsk(d), "\(mode) must still ask even with judgeEnabled=false")
        }
        let capture = ComputerUseAction.capture(target: "screen", windowTitle: nil)
        XCTAssertTrue(isAsk(ComputerUsePermissionService.evaluate(
            input(capture, captured: false), policy: policy(mode: .manual, judgeEnabled: false))))
    }

    func testJudgeOff_modeOff_stillDeniesAll() {
        // Master switch (Approval = Off) outranks judgeEnabled.
        let click = ComputerUseAction.click(x: 10, y: 10, button: "left", double: false, target: nil)
        let d = ComputerUsePermissionService.evaluate(
            input(click, bounds: true), policy: policy(mode: .off, judgeEnabled: false))
        XCTAssertTrue(isDeny(d))
    }

    func testFourWayMatrix_autoJudgeAndRestrictionsAreIndependent() {
        let safeClick = ComputerUseAction.click(x: 10, y: 10, button: "left", double: false, target: "Safari")
        let blockedType = ComputerUseAction.typeText(text: "my password", target: "Safari")
        let blockedKey = ComputerUseAction.pressKey(keys: "cmd+q", target: "Safari")

        // 1. Judge on + empty restrictions: mutating action asks judge.
        XCTAssertTrue(isAsk(ComputerUsePermissionService.evaluate(
            input(safeClick, bounds: true), policy: policy(mode: .auto, judgeEnabled: true))))

        // 2. Judge off + empty restrictions: mutating action allows without judge.
        XCTAssertTrue(isAllow(ComputerUsePermissionService.evaluate(
            input(safeClick, bounds: true), policy: policy(mode: .auto, judgeEnabled: false))))

        // 3. Judge on + restrictions: blocked denies, allowed asks judge.
        let bothOn = policy(mode: .auto, judgeEnabled: true, allowlist: ["Safari"], typing: ["password"], keys: ["cmd\\+q"])
        XCTAssertTrue(isDeny(ComputerUsePermissionService.evaluate(input(blockedType), policy: bothOn)))
        XCTAssertTrue(isDeny(ComputerUsePermissionService.evaluate(input(blockedKey), policy: bothOn)))
        XCTAssertTrue(isDeny(ComputerUsePermissionService.evaluate(input(safeClick, allowed: false, bounds: true), policy: bothOn)))
        XCTAssertTrue(isAsk(ComputerUsePermissionService.evaluate(input(safeClick, allowed: true, bounds: true), policy: bothOn)))

        // 4. Judge off + restrictions: hard deny rules (self, bounds, typing, keys, allowlist) still deny;
        // unblocked actions allow without judge.
        let restrictionsOnly = policy(mode: .auto, judgeEnabled: false, allowlist: ["Safari"], typing: ["password"], keys: ["cmd\\+q"])
        let selfClick = ComputerUseAction.click(x: 1, y: 1, button: "left", double: false, target: "NanoTeams")
        XCTAssertTrue(isDeny(ComputerUsePermissionService.evaluate(input(selfClick, isSelf: true), policy: restrictionsOnly)))
        let oob = ComputerUseAction.click(x: 9999, y: 9999, button: "left", double: false, target: "Safari")
        XCTAssertTrue(isDeny(ComputerUsePermissionService.evaluate(input(oob, bounds: false), policy: restrictionsOnly)))
        XCTAssertTrue(isDeny(ComputerUsePermissionService.evaluate(input(blockedType), policy: restrictionsOnly)))
        XCTAssertTrue(isDeny(ComputerUsePermissionService.evaluate(input(blockedKey), policy: restrictionsOnly)))
        XCTAssertTrue(isDeny(ComputerUsePermissionService.evaluate(input(safeClick, allowed: false, bounds: true), policy: restrictionsOnly)))
        XCTAssertTrue(isAllow(ComputerUsePermissionService.evaluate(input(safeClick, allowed: true, bounds: true), policy: restrictionsOnly)))
    }

    func testJudgeOff_auto_capture_allowsEvenWithPerCaptureGating() {
        let capture = ComputerUseAction.capture(target: "screen", windowTitle: nil)
        for captured in [false, true] {
            let d = ComputerUsePermissionService.evaluate(
                input(capture, captured: captured),
                policy: policy(mode: .auto, judgeEnabled: false, gateFirstCaptureOnly: false))
            XCTAssertTrue(isAllow(d), "auto-mode capture (captured=\(captured)) must allow")
        }
    }

    // MARK: - Scroll (deterministic allow)

    func testScroll_allowsWithoutReview_inEveryEnabledMode() {
        // A scroll is a read-oriented viewport move — reviewing it burned 2–15 s of judge
        // latency per action for rubber-stamp OKs. Deterministic allow in every enabled
        // mode (Manual, Semi-automatic, Auto), at every restriction level and judge toggle.
        let scroll = ComputerUseAction.scroll(x: 5, y: 5, dx: 0, dy: -3, target: nil)
        for mode: ComputerUseMode in [.manual, .semiAutomatic, .auto] {
            for level in ComputerUseRestrictionLevel.allCases {
                for judgeEnabled in [true, false] {
                    let d = ComputerUsePermissionService.evaluate(
                        input(scroll, bounds: true),
                        policy: policy(mode: mode, judgeEnabled: judgeEnabled, restriction: level))
                    XCTAssertTrue(isAllow(d), "scroll must auto-allow in \(mode)/\(level)/judge=\(judgeEnabled)")
                }
            }
        }
    }

    func testScroll_hardDenyRulesStillApply() {
        // The allow sits BELOW every deny tier: self-guard, bounds, master off, allowlist.
        let scroll = ComputerUseAction.scroll(x: 5, y: 5, dx: 0, dy: -3, target: nil)
        XCTAssertTrue(isDeny(ComputerUsePermissionService.evaluate(
            input(scroll, isSelf: true, bounds: true), policy: policy(mode: .auto))))
        XCTAssertTrue(isDeny(ComputerUsePermissionService.evaluate(
            input(scroll, bounds: false), policy: policy(mode: .auto))))
        XCTAssertTrue(isDeny(ComputerUsePermissionService.evaluate(
            input(scroll, bounds: true), policy: policy(mode: .off))))
        XCTAssertTrue(isDeny(ComputerUsePermissionService.evaluate(
            input(scroll, allowed: false, bounds: true), policy: policy(mode: .auto, allowlist: ["Safari"]))))
    }

    func testScroll_clickStillAsks_scrollScopeDoesNotLeak() {
        // The deterministic allow is scroll-ONLY — a click at the same policy must still review.
        let click = ComputerUseAction.click(x: 5, y: 5, button: "left", double: false, target: nil)
        XCTAssertTrue(isAsk(ComputerUsePermissionService.evaluate(
            input(click, bounds: true), policy: policy(mode: .auto, restriction: .permissive))))
    }

    // MARK: - matchesAny

    func testMatchesAny_invalidRegexFallsBackToSubstring() {
        // "[" is not a valid regex — must still match as a literal substring.
        XCTAssertTrue(ComputerUsePermissionService.matchesAny("has a [ bracket", patterns: ["["]))
        XCTAssertFalse(ComputerUsePermissionService.matchesAny("clean text", patterns: ["["]))
    }

    func testMatchesAny_emptyAndWhitespacePatternsSkipped() {
        XCTAssertFalse(ComputerUsePermissionService.matchesAny("anything", patterns: ["", "   "]))
    }

    func testMatchesAny_regexAndCaseInsensitive() {
        XCTAssertTrue(ComputerUsePermissionService.matchesAny("my PASSWORD", patterns: ["pass\\w+"]))
    }
}
