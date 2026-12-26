import SwiftUI
import XCTest

@testable import NanoTeams

/// `TerminalButtonStyle.Size` — the metric table behind `[ … ]`.
///
/// It exists so a button in a dense row stays a DS button instead of becoming a `.plain` one
/// with a hand-written font and padding, which is how every previous dense-row button drifted.
/// The table is asserted rather than eyeballed for the same reason the tokens are: a size that
/// silently equals the regular one is a size nobody notices is doing nothing.
@MainActor
final class TerminalButtonStyleSizeTests: XCTestCase {

    // MARK: - The two sizes are actually different

    func testCompactIsSmallerThanRegularOnEveryMetric() {
        let regular = TerminalButtonStyle.Size.regular
        let compact = TerminalButtonStyle.Size.compact

        XCTAssertLessThan(compact.horizontalPadding, regular.horizontalPadding)
        XCTAssertLessThan(compact.verticalPadding, regular.verticalPadding)
        XCTAssertLessThan(compact.minHeight, regular.minHeight)
        XCTAssertNotEqual(compact.labelFont, regular.labelFont)
    }

    // MARK: - The values themselves

    /// Spelled from tokens, never as numbers: `Spacing` is the ladder the rest of the design
    /// system is built on, and a literal here would be a fifth spacing scale.
    func testRegularKeepsTheMetricsEveryExistingButtonWasDrawnWith() {
        let regular = TerminalButtonStyle.Size.regular

        XCTAssertEqual(regular.labelFont, Typography.subheadline.weight(.semibold))
        XCTAssertEqual(regular.bracketFont, Typography.subheadline.weight(.regular))
        XCTAssertEqual(regular.horizontalPadding, Spacing.medium)
        XCTAssertEqual(regular.verticalPadding, Spacing.xs + 1)
        XCTAssertEqual(regular.minHeight, Spacing.large + Spacing.small)
    }

    /// 20pt is the height of the composer's question header, which is the row this size was
    /// added for: a taller cell would push that row open just by being in it.
    func testCompactFitsAnElevenPointRow() {
        let compact = TerminalButtonStyle.Size.compact

        XCTAssertEqual(compact.labelFont, Typography.captionSemibold)
        XCTAssertEqual(compact.bracketFont, Typography.caption)
        XCTAssertEqual(compact.horizontalPadding, Spacing.small)
        XCTAssertEqual(compact.verticalPadding, Spacing.xxs)
        XCTAssertEqual(compact.minHeight, Spacing.large)
    }

    /// The brackets are chrome around the label: same size, lighter weight. A bracket set
    /// heavier or larger than what it wraps reads as a box, not a terminal cell.
    func testBracketsNeverOutweighTheirLabel() {
        for size in [TerminalButtonStyle.Size.regular, .compact] {
            XCTAssertNotEqual(
                size.bracketFont, size.labelFont,
                "brackets must stay lighter than the label they wrap")
        }
    }

    // MARK: - Who uses which

    /// The `[ Ask as form ]` button is the compact size's only caller today, and it takes it
    /// from the style rather than restating a font and a padding of its own.
    func testTheQuestionnaireRequestButtonAsksForTheCompactSize() throws {
        let source = try String(
            contentsOf: URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent("NanoTeams/Views/Shared/QuestionnaireRequestButton.swift"),
            encoding: .utf8)

        XCTAssertTrue(source.contains(".buttonStyle(.terminalGhostCompact)"))
        for ownMetric in [".font(", ".padding(", ".frame(", ".background("] {
            XCTAssertFalse(
                source.contains(ownMetric),
                "\(ownMetric) restates a decision `TerminalButtonStyle` already owns")
        }
    }

    // MARK: - Borderless bracket chrome (`[ ]` are the boundaries)

    /// `[ ]` brackets ARE the button boundaries: non-primary variants carry no fill at rest
    /// and stay unboxed when disabled (so disabled never looks more prominent than enabled),
    /// while `.primary` keeps its accent CTA fill (`accent` enabled, `accentTint` disabled).
    func testNonPrimaryVariantsAreUnfilledAtRestAndWhenDisabled() {
        for variant in [TerminalButtonStyle.Variant.secondary, .ghost, .danger] {
            let rest = TerminalButtonStyle.Chrome.resolve(
                variant: variant, isEnabled: true, isHovered: false, isPressed: false
            )
            XCTAssertEqual(rest.background, .clear, "\(variant) must be unfilled at rest")
            XCTAssertEqual(rest.bracketOpacity, TerminalButtonStyle.Chrome.enabledBracketOpacity)
            XCTAssertEqual(rest.interactionOpacity, 1)

            for hovered in [false, true] {
                let disabled = TerminalButtonStyle.Chrome.resolve(
                    variant: variant, isEnabled: false, isHovered: hovered, isPressed: false
                )
                XCTAssertEqual(disabled.background, .clear, "\(variant) disabled must stay unboxed")
                XCTAssertEqual(disabled.foreground, .textSecondary)
                XCTAssertEqual(disabled.bracketOpacity, TerminalButtonStyle.Chrome.disabledBracketOpacity)
                XCTAssertEqual(disabled.interactionOpacity, 1, "disabled relies on AA tokens, not .opacity fade")
            }
        }

        let primaryEnabled = TerminalButtonStyle.Chrome.resolve(
            variant: .primary, isEnabled: true, isHovered: false, isPressed: false
        )
        XCTAssertEqual(primaryEnabled.background, .accent)
        XCTAssertEqual(primaryEnabled.foreground, .textOnAccent)
        XCTAssertEqual(primaryEnabled.interactionOpacity, 1)

        for hovered in [false, true] {
            let primaryDisabled = TerminalButtonStyle.Chrome.resolve(
                variant: .primary, isEnabled: false, isHovered: hovered, isPressed: false
            )
            XCTAssertEqual(primaryDisabled.background, .accentTint)
            XCTAssertEqual(primaryDisabled.foreground, .textSecondary)
            XCTAssertEqual(primaryDisabled.bracketOpacity, TerminalButtonStyle.Chrome.disabledBracketOpacity)
            XCTAssertEqual(primaryDisabled.interactionOpacity, 1)
        }
    }

    /// Hover fills the hit target subtly and lifts bracket opacity; press dims slightly.
    func testHoverAndPressFeedbackAcrossEveryVariant() {
        let expectedHoverBackground: [(TerminalButtonStyle.Variant, TerminalButtonStyle.Chrome.BackgroundRole, Double)] = [
            (.primary, .accent, 0.90),
            (.secondary, .surfaceHover, 1.0),
            (.ghost, .accentTint, 1.0),
            (.danger, .errorTint, 1.0),
        ]

        for (variant, expectedBg, expectedOpacity) in expectedHoverBackground {
            let hovered = TerminalButtonStyle.Chrome.resolve(
                variant: variant, isEnabled: true, isHovered: true, isPressed: false
            )
            XCTAssertEqual(hovered.background, expectedBg, "\(variant) hover background")
            XCTAssertEqual(hovered.interactionOpacity, expectedOpacity, "\(variant) hover opacity")
            XCTAssertEqual(hovered.bracketOpacity, TerminalButtonStyle.Chrome.hoveredBracketOpacity)

            let pressed = TerminalButtonStyle.Chrome.resolve(
                variant: variant, isEnabled: true, isHovered: true, isPressed: true
            )
            XCTAssertEqual(pressed.interactionOpacity, 0.85, "\(variant) pressed opacity")
        }

        XCTAssertLessThan(
            TerminalButtonStyle.Chrome.disabledBracketOpacity,
            TerminalButtonStyle.Chrome.enabledBracketOpacity,
            "disabled brackets must stay quieter than enabled brackets"
        )
        XCTAssertLessThan(
            TerminalButtonStyle.Chrome.enabledBracketOpacity,
            TerminalButtonStyle.Chrome.hoveredBracketOpacity,
            "hovered brackets must brighten over resting brackets"
        )
    }

    /// Structural guard: `TerminalButtonStyle` delegates to `Chrome.resolve` and draws no
    /// outer `.strokeBorder`, `.border`, or `.overlay` box around `[ … ]`.
    func testTerminalButtonStyleDrawsNoOuterBorderOverlay() throws {
        let source = try String(
            contentsOf: URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent("NanoTeams/Views/DesignSystem/TerminalControls.swift"),
            encoding: .utf8
        )
        let start = try XCTUnwrap(
            source.range(of: "struct TerminalButtonStyle: ButtonStyle"),
            "TerminalButtonStyle declaration missing"
        )
        let end = try XCTUnwrap(
            source.range(of: "// MARK: - Stepper", range: start.upperBound..<source.endIndex),
            "Stepper section delimiter missing"
        )
        let stripped = source[start.lowerBound..<end.lowerBound]
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { line in
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                return trimmed.hasPrefix("//") ? "" : String(line)
            }
            .joined(separator: "\n")

        XCTAssertTrue(
            stripped.contains("Chrome.resolve("),
            "TerminalButtonStyle.StyleBody must read its chrome from TerminalButtonStyle.Chrome.resolve"
        )
        for forbidden in [".strokeBorder(", ".border(", ".overlay("] {
            XCTAssertFalse(
                stripped.contains(forbidden),
                "TerminalButtonStyle must not draw an outer box (\(forbidden)) around `[ … ]` brackets"
            )
        }
    }

    /// Because `[ ]` are the button's boundaries, enabled brackets must clear WCAG 1.4.11
    /// (`>= 3.0:1`) at rest and on hover across every palette, and disabled labels must keep
    /// WCAG 2.1 AA (`>= 4.5:1`) without an enclosing stroke.
    func testBorderlessBracketsAndDisabledLabelsMeetWCAGAcrossAllPalettes() {
        let palettes: [(String, ThemePalette)] = Theme.allCases.flatMap { theme in
            [("\(theme.rawValue)/dark", theme.palette(isDark: true)),
             ("\(theme.rawValue)/light", theme.palette(isDark: false))]
        }
        XCTAssertGreaterThan(palettes.count, 30, "Theme.allCases stopped enumerating")

        for (paletteName, palette) in palettes {
            for variant in TerminalButtonStyle.Variant.allCases {
                for isHovered in [false, true] {
                    let chrome = TerminalButtonStyle.Chrome.resolve(
                        variant: variant, isEnabled: true, isHovered: isHovered, isPressed: false
                    )
                    let fgHex = palette[keyPath: chrome.foreground.paletteKeyPath]
                    let backgrounds: [(String, UInt64)] = if let bgPath = chrome.background.paletteKeyPath {
                        [("fill", palette[keyPath: bgPath])]
                    } else {
                        [("surfacePrimary", palette.surfacePrimary), ("surfaceCard", palette.surfaceCard)]
                    }
                    for (bgName, bgHex) in backgrounds {
                        let ratio = Self.compositedContrast(
                            foreground: fgHex,
                            background: bgHex,
                            alpha: chrome.bracketOpacity
                        )
                        XCTAssertGreaterThanOrEqual(
                            ratio, 3.0,
                            "\(paletteName) \(variant) hovered=\(isHovered) bracket on \(bgName) "
                                + "contrast \(String(format: "%.2f", ratio)):1 is below WCAG 1.4.11 (3.0:1)"
                        )
                    }
                }

                let disabled = TerminalButtonStyle.Chrome.resolve(
                    variant: variant, isEnabled: false, isHovered: false, isPressed: false
                )
                let disabledFg = palette[keyPath: disabled.foreground.paletteKeyPath]
                let disabledBgs: [(String, UInt64)] = if let bgPath = disabled.background.paletteKeyPath {
                    [("fill", palette[keyPath: bgPath])]
                } else {
                    [("surfacePrimary", palette.surfacePrimary), ("surfaceCard", palette.surfaceCard)]
                }
                for (bgName, bgHex) in disabledBgs {
                    let ratio = Self.compositedContrast(
                        foreground: disabledFg,
                        background: bgHex,
                        alpha: disabled.interactionOpacity
                    )
                    XCTAssertGreaterThanOrEqual(
                        ratio, 4.5,
                        "\(paletteName) disabled \(variant) label on \(bgName) "
                            + "contrast \(String(format: "%.2f", ratio)):1 is below WCAG AA (4.5:1)"
                    )
                }
            }
        }
    }

    private static func compositedContrast(foreground: UInt64, background: UInt64, alpha: Double) -> Double {
        func channels(_ hex: UInt64) -> (Double, Double, Double) {
            (Double((hex >> 16) & 0xFF), Double((hex >> 8) & 0xFF), Double(hex & 0xFF))
        }
        func linearize(_ channel: Double) -> Double {
            let srgb = channel / 255.0
            return srgb <= 0.04045 ? srgb / 12.92 : pow((srgb + 0.055) / 1.055, 2.4)
        }
        func luminance(_ rgb: (Double, Double, Double)) -> Double {
            0.2126 * linearize(rgb.0) + 0.7152 * linearize(rgb.1) + 0.0722 * linearize(rgb.2)
        }
        let fg = channels(foreground)
        let bg = channels(background)
        let blended = (
            fg.0 * alpha + bg.0 * (1 - alpha),
            fg.1 * alpha + bg.1 * (1 - alpha),
            fg.2 * alpha + bg.2 * (1 - alpha)
        )
        let l1 = luminance(blended)
        let l2 = luminance(bg)
        return (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
    }
}
