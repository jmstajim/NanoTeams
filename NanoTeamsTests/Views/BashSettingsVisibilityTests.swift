import XCTest

@testable import NanoTeams

/// Pins the relevance-gating of `BashSettingsView` sections per execution mode and
/// independent LLM judge / Seatbelt sandbox toggles.
/// `Off` hides every policy section (LLM judge, sandbox, rules); they are shown for
/// `Manual`, `Semi-automatic`, and `Auto`. Within those active modes, judge details
/// and sandbox details are gated independently by `judgeEnabled` and `sandboxEnabled`.
final class BashSettingsVisibilityTests: XCTestCase {

    func testPolicySections_shownForActiveModes_hiddenForOff() {
        XCTAssertFalse(BashSettingsVisibility.showsPolicySections(mode: .off))
        XCTAssertTrue(BashSettingsVisibility.showsPolicySections(mode: .manual))
        XCTAssertTrue(BashSettingsVisibility.showsPolicySections(mode: .semiAutomatic))
        XCTAssertTrue(BashSettingsVisibility.showsPolicySections(mode: .auto))
    }

    func testJudgeDetails_shownOnlyWhenModeIsNotOffAndJudgeEnabled() {
        XCTAssertFalse(BashSettingsVisibility.showsJudgeDetails(mode: .off, judgeEnabled: false))
        XCTAssertFalse(BashSettingsVisibility.showsJudgeDetails(mode: .off, judgeEnabled: true))

        for mode in [BashExecutionMode.manual, .semiAutomatic, .auto] {
            XCTAssertFalse(BashSettingsVisibility.showsJudgeDetails(mode: mode, judgeEnabled: false), "\(mode)")
            XCTAssertTrue(BashSettingsVisibility.showsJudgeDetails(mode: mode, judgeEnabled: true), "\(mode)")
        }
    }

    func testSandboxDetails_shownOnlyWhenModeIsNotOffAndSandboxEnabled() {
        XCTAssertFalse(BashSettingsVisibility.showsSandboxDetails(mode: .off, sandboxEnabled: false))
        XCTAssertFalse(BashSettingsVisibility.showsSandboxDetails(mode: .off, sandboxEnabled: true))

        for mode in [BashExecutionMode.manual, .semiAutomatic, .auto] {
            XCTAssertFalse(BashSettingsVisibility.showsSandboxDetails(mode: mode, sandboxEnabled: false), "\(mode)")
            XCTAssertTrue(BashSettingsVisibility.showsSandboxDetails(mode: mode, sandboxEnabled: true), "\(mode)")
        }
    }

    func testJudgeAndSandboxVisibility_areIndependentAcrossAllFourCombinations() {
        let combinations: [(judge: Bool, sandbox: Bool)] = [
            (true, true),
            (false, false),
            (true, false),
            (false, true),
        ]
        for mode in [BashExecutionMode.manual, .semiAutomatic, .auto] {
            for combo in combinations {
                XCTAssertEqual(
                    BashSettingsVisibility.showsJudgeDetails(mode: mode, judgeEnabled: combo.judge),
                    combo.judge,
                    "Judge details must depend only on judgeEnabled for \(mode)")
                XCTAssertEqual(
                    BashSettingsVisibility.showsSandboxDetails(mode: mode, sandboxEnabled: combo.sandbox),
                    combo.sandbox,
                    "Sandbox details must depend only on sandboxEnabled for \(mode)")
            }
        }
    }

    func testBashSettingsView_rulesHelpText_explainsPrefixMatchingAndFullPath() {
        let text = BashSettingsView.rulesHelpText
        XCTAssertTrue(text.contains("prefix"), "Rules copy must mention prefix matching: \(text)")
        XCTAssertTrue(text.contains("PATH"), "Rules copy must mention commands outside PATH: \(text)")
        XCTAssertTrue(text.contains("jsc"), "Rules copy must mention jsc example: \(text)")
    }

    /// F6 L3 (2026-11-12): an allow rule covers only the part of a compound command it
    /// matches, and the person writing rules has to know that, or `touch probe/*` reads as
    /// permission for `touch probe/a; touch elsewhere`.
    func testBashSettingsView_rulesHelpText_saysAllowMustCoverEveryPart() {
        let text = BashSettingsView.rulesHelpText
        XCTAssertTrue(text.contains("every part"), "Rules copy must say allow covers every part: \(text)")
        XCTAssertTrue(text.contains("any part"), "Rules copy must say deny and ask fire on any part: \(text)")
    }

    func testBashSettingsView_judgeModelOverrideHelpText_distinguishesRoleModelFallback() {
        let text = BashSettingsView.judgeModelOverrideHelpText
        XCTAssertTrue(text.contains("role"), "Must clarify fallback to role model: \(text)")
        XCTAssertFalse(text.contains("global LLM configuration"), "Must not claim global LLM fallback for role gate: \(text)")
    }

    /// The help the card is built from, `rulesHelp`, parses its Markdown — code spans and the
    /// strong precedence, no backtick or asterisk left in the text. Red if the property stops
    /// parsing (`AttributedString(rulesHelpText)`, F6 T12). It does NOT see what the card draws:
    /// a card that went back to `Text(Self.rulesHelpText)` keeps this green, and
    /// `BashSettingsRulesCardRenderTests` reads the rendered card for that (E1 review R6).
    func testRulesHelp_isShownWithItsMarkdownRendered() {
        let shown = BashSettingsView.rulesHelp
        let plain = String(shown.characters)
        XCTAssertFalse(plain.contains("`"), plain)
        XCTAssertFalse(plain.contains("**"), plain)
        func spans(_ intent: InlinePresentationIntent) -> [String] {
            shown.runs.filter { $0.inlinePresentationIntent?.contains(intent) == true }
                .map { String(shown[$0.range].characters) }
        }
        XCTAssertEqual(Array(spans(.code).prefix(4)), ["rm", "rm -rf x", "rmdir", "*"])
        XCTAssertTrue(spans(.code).contains("jsc"), "\(spans(.code))")
        XCTAssertEqual(spans(.stronglyEmphasized), ["deny → ask → allow"])
    }
}
