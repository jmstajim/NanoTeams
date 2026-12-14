import SwiftUI
import XCTest

@testable import NanoTeams

/// Black-box acceptance tests for the Blush theme's WCAG 2.1 AA contrast compliance,
/// semantic hue separation, default theme invariants, and Swift/CSS palette parity.
final class BlushWCAGContrastTests: XCTestCase {

    private static let wcagAAMinimum = 4.5

    // MARK: - WCAG 2.1 Contrast Tests

    func testBlushTheme_allSmallTextTokensMeetWCAGAA() {
        let p = Theme.blushLight

        let primarySurfaces: [(String, UInt64)] = [
            ("surfaceBackground", p.surfaceBackground),
            ("surfacePrimary", p.surfacePrimary),
            ("surfaceCard", p.surfaceCard),
            ("surfaceElevatedSubtle", p.surfaceElevatedSubtle),
            ("surfaceHover", p.surfaceHover),
            ("surfaceElevated", p.surfaceElevated),
            ("accentTint", p.accentTint)
        ]

        let smallTextTokens: [(String, UInt64)] = [
            ("textPrimary", p.textPrimary),
            ("textSecondary", p.textSecondary),
            ("textTertiary", p.textTertiary)
        ]

        for (inkName, inkHex) in smallTextTokens {
            for (surfaceName, surfaceHex) in primarySurfaces {
                assertWCAGAA(
                    foreground: inkHex,
                    foregroundName: inkName,
                    background: surfaceHex,
                    backgroundName: surfaceName
                )
            }
        }

        for (inkName, inkHex) in [("textPrimary", p.textPrimary), ("textSecondary", p.textSecondary)] {
            assertWCAGAA(
                foreground: inkHex,
                foregroundName: inkName,
                background: p.accentTintStrong,
                backgroundName: "accentTintStrong"
            )
        }

        assertWCAGAA(
            foreground: p.textOnAccent,
            foregroundName: "textOnAccent",
            background: p.accent,
            backgroundName: "accent"
        )
    }

    func testBlushTheme_allAccentAndStatusColorsMeetWCAGAA() {
        let p = Theme.blushLight

        let surfaces: [(String, UInt64)] = [
            ("surfaceBackground", p.surfaceBackground),
            ("surfacePrimary", p.surfacePrimary),
            ("surfaceCard", p.surfaceCard),
            ("surfaceElevatedSubtle", p.surfaceElevatedSubtle),
            ("surfaceHover", p.surfaceHover),
            ("surfaceElevated", p.surfaceElevated)
        ]

        let accentsAndStatuses: [(String, UInt64)] = [
            ("accent", p.accent),
            ("info", p.info),
            ("warning", p.warning),
            ("error", p.error),
            ("success", p.success),
            ("toolSuccess", p.toolSuccess),
            ("toolError", p.toolError),
            ("toolPending", p.toolPending),
            ("artifact", p.artifact),
            ("emerald", p.emerald),
            ("cyan", p.cyan),
            ("teal", p.teal),
            ("indigo", p.indigo),
            ("neutral", p.neutral),
            ("purple", p.purple),
            ("pink", p.pink),
            ("yellow", p.yellow),
            ("gold", p.gold),
            ("brown", p.brown)
        ]

        for (fgName, fgHex) in accentsAndStatuses {
            for (bgName, bgHex) in surfaces {
                assertWCAGAA(
                    foreground: fgHex,
                    foregroundName: fgName,
                    background: bgHex,
                    backgroundName: bgName
                )
            }
        }

        let pairedTints: [(String, UInt64, String, UInt64)] = [
            ("success", p.success, "successTint", p.successTint),
            ("warning", p.warning, "warningTint", p.warningTint),
            ("error", p.error, "errorTint", p.errorTint),
            ("info", p.info, "infoTint", p.infoTint),
            ("purple", p.purple, "purpleTint", p.purpleTint),
            ("cyan", p.cyan, "cyanTint", p.cyanTint),
            ("yellow", p.yellow, "yellowTint", p.yellowTint),
            ("emerald", p.emerald, "emeraldTint", p.emeraldTint),
            ("accent", p.accent, "accentTint", p.accentTint)
        ]

        for (fgName, fgHex, tintName, tintHex) in pairedTints {
            assertWCAGAA(
                foreground: fgHex,
                foregroundName: fgName,
                background: tintHex,
                backgroundName: tintName
            )
        }
    }

    func testBlushTheme_semanticHuesAndTintsAreSeparated() {
        let p = Theme.blushLight
        XCTAssertNotEqual(p.warning, p.info, "Blush warning must be distinct from info")
        XCTAssertNotEqual(p.warning, p.accent, "Blush warning must be distinct from accent")
        XCTAssertNotEqual(p.warningTint, p.infoTint, "Blush warningTint must be distinct from infoTint")
        XCTAssertNotEqual(p.warningTint, p.accentTint, "Blush warningTint must be distinct from accentTint")
    }

    func testDefaultThemeInvariants_unchanged() {
        XCTAssertEqual(Theme.defaultTheme, .system)
        assertSamePalette(Theme.light.palette(isDark: false), Theme.lightPaper, "Theme.light(isDark: false)")
        XCTAssertEqual(Theme.blush.preferredColorScheme, .light)
        XCTAssertEqual(Theme.blushLight.surfaceBackground, 0xF2D9E4)
    }

    func testBlushCSSVariables_stayInSyncWithSwiftBlushPalette() throws {
        let repoRoot = Self.repoRoot()
        let cssURL = repoRoot.appendingPathComponent("DesignSystem/tokens/colors.css")
        let css = try String(contentsOf: cssURL, encoding: .utf8)

        let blushBlock = try extractCSSBlock(selector: "[data-theme=\"blush\"]", in: css)

        let expectedVariables: [(name: String, hex: String)] = [
            ("--nt-signal", "#B32969"),
            ("--nt-text-3", "#7E5469"),
            ("--nt-warning", "#8A5605"),
            ("--nt-warning-tint", "#F2E6C8"),
            ("--nt-revision", "#8A5605"),
            ("--nt-revision-tint", "#F2E6C8"),
            ("--nt-failed", "#B8273B"),
            ("--nt-done", "#256D30"),
            ("--nt-tool-success", "#256D30"),
            ("--nt-tool-error", "#B8273B"),
            ("--nt-tool-pending", "#6A5D64"),
            ("--nt-ready", "#1A6794"),
            ("--nt-meeting", "#8942A1")
        ]

        for (varName, expectedHex) in expectedVariables {
            XCTAssertTrue(
                blushBlock.localizedCaseInsensitiveContains(expectedHex),
                "[data-theme=\"blush\"] block missing expected hex \(expectedHex) for \(varName)"
            )
            let actualHex = try extractCSSVariableHex(varName, in: blushBlock)
            XCTAssertEqual(
                actualHex.uppercased(),
                expectedHex.uppercased(),
                "Blush CSS variable \(varName) drifted from Swift palette"
            )
        }
    }

    func testBlushUsageGuards_noTextQuaternaryNoticePreviewOrAccentOnAccentTintStrong() throws {
        let repoRoot = Self.repoRoot()

        // 1. SystemNoticeRow must not render readable notice.preview in Colors.textQuaternary
        let systemNoticeSource = try stripLineComments(
            String(
                contentsOf: repoRoot.appendingPathComponent(
                    "NanoTeams/Views/TeamBoard/ActivityFeed/SystemNoticeRow.swift"
                ),
                encoding: .utf8
            )
        )
        let previewRange = try XCTUnwrap(
            systemNoticeSource.range(of: "Text(notice.preview)"),
            "SystemNoticeRow.swift no longer renders Text(notice.preview)"
        )
        let afterPreview = systemNoticeSource[previewRange.lowerBound...]
        let previewBlockEnd = afterPreview.range(of: "Spacer(")?.lowerBound ?? afterPreview.endIndex
        let previewBlock = String(afterPreview[..<previewBlockEnd])
        XCTAssertFalse(
            previewBlock.contains("Colors.textQuaternary"),
            "SystemNoticeRow must not render notice.preview in Colors.textQuaternary (fails WCAG AA in Blush)"
        )
        XCTAssertTrue(
            previewBlock.contains("Colors.textTertiary")
                || previewBlock.contains("Colors.textSecondary")
                || previewBlock.contains("Colors.textPrimary"),
            "SystemNoticeRow notice.preview must use an AA-compliant text token"
        )

        // 2. TeamSelectorView and SettingsView no longer wrap icons in bordered accentTintStrong boxes
        let teamSelectorSource = try stripLineComments(
            String(
                contentsOf: repoRoot.appendingPathComponent(
                    "NanoTeams/Views/Settings/TeamEditor/TeamSelectorView.swift"
                ),
                encoding: .utf8
            )
        )
        XCTAssertFalse(
            teamSelectorSource.contains("Colors.accentTintStrong"),
            "TeamSelectorView must not use a bordered Colors.accentTintStrong icon box"
        )

        let settingsSource = try stripLineComments(
            String(
                contentsOf: repoRoot.appendingPathComponent(
                    "NanoTeams/Views/Settings/SettingsView.swift"
                ),
                encoding: .utf8
            )
        )
        XCTAssertFalse(
            settingsSource.contains("Colors.accentTintStrong"),
            "SettingsView LLM hero row must not use a bordered Colors.accentTintStrong icon box"
        )

        // 3. TerminalStatusBadge must not pair Colors.accentTintStrong with low-contrast
        // foregrounds (fails WCAG AA in Blush); highlightedTag was removed as unused.
        let badgeSource = try stripLineComments(
            String(
                contentsOf: repoRoot.appendingPathComponent(
                    "NanoTeams/Views/DesignSystem/TerminalStatusBadge.swift"
                ),
                encoding: .utf8
            )
        )
        XCTAssertFalse(
            badgeSource.contains("Colors.accentTintStrong"),
            "TerminalStatusBadge must not use Colors.accentTintStrong without explicit WCAG AA contrast verification"
        )
    }

    // MARK: - Helpers

    private static func repoRoot() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Views/
            .deletingLastPathComponent() // NanoTeamsTests/
            .deletingLastPathComponent() // repo root
    }

    private func stripLineComments(_ source: String) -> String {
        source
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { line in
                let text = String(line)
                if text.trimmingCharacters(in: .whitespaces).hasPrefix("//") {
                    return ""
                }
                return text
            }
            .joined(separator: "\n")
    }

    private func assertWCAGAA(
        foreground: UInt64,
        foregroundName: String,
        background: UInt64,
        backgroundName: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let ratio = contrastRatio(foreground, background)
        XCTAssertGreaterThanOrEqual(
            ratio,
            Self.wcagAAMinimum,
            String(
                format: "Blush %@ (#%06llX) on %@ (#%06llX) contrast %.2f:1 is below WCAG AA %.1f:1",
                foregroundName, foreground, backgroundName, background, ratio, Self.wcagAAMinimum
            ),
            file: file,
            line: line
        )
    }

    private func relativeLuminance(_ hex: UInt64) -> Double {
        func linearize(_ channel: UInt64) -> Double {
            let srgb = Double(channel) / 255.0
            return srgb <= 0.04045 ? srgb / 12.92 : pow((srgb + 0.055) / 1.055, 2.4)
        }
        let r = linearize((hex >> 16) & 0xFF)
        let g = linearize((hex >> 8) & 0xFF)
        let b = linearize(hex & 0xFF)
        return 0.2126 * r + 0.7152 * g + 0.0722 * b
    }

    private func contrastRatio(_ a: UInt64, _ b: UInt64) -> Double {
        let l1 = relativeLuminance(a)
        let l2 = relativeLuminance(b)
        return (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
    }

    private func assertSamePalette(
        _ lhs: ThemePalette,
        _ rhs: ThemePalette,
        _ label: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let a = Mirror(reflecting: lhs).children.map { ($0.label ?? "?", $0.value as? UInt64) }
        let b = Mirror(reflecting: rhs).children.map { ($0.label ?? "?", $0.value as? UInt64) }
        XCTAssertGreaterThan(a.count, 40, "\(label): ThemePalette reflection incomplete", file: file, line: line)
        XCTAssertEqual(a.count, b.count, label, file: file, line: line)
        for (left, right) in zip(a, b) {
            XCTAssertEqual(left.0, right.0, "\(label): field order mismatch", file: file, line: line)
            XCTAssertEqual(left.1, right.1, "\(label): \(left.0) differs", file: file, line: line)
        }
    }

    private func extractCSSBlock(selector: String, in css: String) throws -> String {
        guard let selectorRange = css.range(of: selector),
              let openBrace = css[selectorRange.upperBound...].firstIndex(of: "{"),
              let closeBrace = css[openBrace...].firstIndex(of: "}") else {
            throw NSError(
                domain: "BlushWCAGContrastTests",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Could not locate CSS block for \(selector)"]
            )
        }
        return String(css[css.index(after: openBrace)..<closeBrace])
    }

    private func extractCSSVariableHex(_ name: String, in block: String) throws -> String {
        let pattern = NSRegularExpression.escapedPattern(for: name) + #"\s*:\s*(#[0-9A-Fa-f]{6})\s*;"#
        let regex = try NSRegularExpression(pattern: pattern)
        let nsBlock = block as NSString
        guard let match = regex.firstMatch(in: block, range: NSRange(location: 0, length: nsBlock.length)),
              match.numberOfRanges >= 2 else {
            throw NSError(
                domain: "BlushWCAGContrastTests",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Could not find CSS variable \(name) with hex value"]
            )
        }
        return nsBlock.substring(with: match.range(at: 1))
    }
}
