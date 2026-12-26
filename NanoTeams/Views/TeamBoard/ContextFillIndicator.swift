import SwiftUI

/// How full one role's context is, drawn INSIDE its chip in the composer's "To" row — and the
/// one place a human can compact that role's conversation.
///
/// Inside the chip because that is the only surface where the role is named at the moment the
/// user is about to add to its conversation. The wire is append-only and resent whole on every
/// request, so a chat-mode role walks toward its window with no symptom until the server either
/// truncates the head silently or refuses the prompt; both arrive with the conversation already
/// too big to save.
///
/// **No number here.** The bar answers "roughly how full" at a glance; the exact count, its
/// source (server or estimator), the budget and the window are all one hover away in the
/// tooltip, which is where a number that can be off by 2.2× belongs.
///
/// **The two readings the bar has to keep apart**, now that the percentage is gone:
///
/// - *no proportion* — either the role has not sent a request yet, or it has and the window was
///   never probed. Both draw the track with nothing lit, and they are deliberately the same
///   picture: to a reader they make the same statement, "there is no proportion to show yet".
///   The empty bar is drawn from the first frame, so a role's first answer changes the chip's
///   PAINT and not its LAYOUT. Since 2026-09-09 it is also the same CODE: sameness is held by
///   construction rather than by two branches agreeing. It stopped being held on the day there
///   were two — the no-measurement branch drew a bar and carried no button, no tooltip and no
///   `.accessibilityValue`, so the control was silent to both the mouse and VoiceOver in the
///   state every role is in before it answers in the current run.
/// - *measured* — at least one eighth is lit, always: `TerminalProgressBar.blocks` never renders
///   an empty fill above zero. So a lit bar is never ambiguous, and an unlit one means exactly
///   the case above.
///
/// **One construction, no branches.** The value, the ink, the tooltip and the spoken value are
/// all derived from a single `ContextFillPresentation.State`; the body is one `Button` with one
/// `.help`. There is nowhere here for a state to be drawn and left undescribed.
///
/// A leaf view with its own `@Environment(ContextFillProjection.self)`, per View Conventions
/// #11: the fill changes once per REQUEST, and reading it from the composer body would tie the
/// whole chip row to that observation for no benefit. It reads the orchestrator only to call
/// the action.
struct ContextFillIndicator: View {

    let taskID: Int
    let roleID: String
    let roleName: String
    /// True when the chip underneath is filled — the selected recipient. The chip keeps ONE
    /// ground; what this switches is the bar's INK, because the filled ground admits no tier
    /// hue at all. Measured over every theme in both schemes plus the fourteen editable role
    /// tints an Answer chip can carry: `accent`, `gold` and `error` each collapse to ΔE 0
    /// against some ground a chip can actually have, and an unlit bar is the one reading the
    /// indicator must never fake — it means "the window was never probed".
    let isOnAccent: Bool

    @Environment(ContextFillProjection.self) private var contextFill
    @Environment(NTMSOrchestrator.self) private var store

    /// Cells of the mini bar. Four, not the design system's 24: this sits inside a chip row
    /// that already scrolls horizontally, and the width is paid on EVERY chip, always — 27.2pt
    /// of glyphs plus 10pt of gutters, so ~300pt across the eight FAANG roles. Four cells of
    /// eighths still quantise at 3.125%, which is finer than the eye reads off a 27pt bar.
    private static let cells = 4

    var body: some View {
        let state = ContextFillPresentation.state(
            fill: contextFill.fill(stepID: roleID, taskID: taskID),
            isCompacting: contextFill.isCompacting(stepID: roleID, taskID: taskID))
        Button {
            Task { await store.compactRoleContext(taskID: taskID, roleID: roleID) }
        } label: {
            inlay(
                bar(
                    value: ContextFillPresentation.barValue(state),
                    tint: fillTint(for: state),
                    trackTint: trackTint)
            )
            // AFTER the padding and the frame, so the hit area is the whole inlay rather than
            // the glyphs (CLAUDE.md #12 — an icon-only control's hit area is its cell).
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // No `.disabled(isCompacting)`. The "one epoch at a time" rule belongs to the service,
        // not to the view: `compactRoleContext` refuses a second click on the main actor with no
        // suspension point between its check and the token it sets, and names the reason in a
        // banner (`CompactRoleContextTests.testAlreadyCompacting_isRefused`). A copy of that
        // guard here protected nothing — it read `ContextFillProjection`, a MIRROR the service
        // raises after taking the token and lowers before releasing it — while costing the
        // control the one channel it explains itself through, and making the tooltip's
        // appearance depend on how AppKit treats a disabled button, which nothing in this
        // repository verifies.
        .help(ContextFillPresentation.tooltip(state))
        .accessibilityLabel("\(roleName) context")
        .accessibilityValue(ContextFillPresentation.accessibilityValue(state))
        .accessibilityHint(ContextFillPresentation.accessibilityHint)
    }

    /// The bar's seat in the chip: its own gutters and the chip's full height, so the click
    /// zone is the whole cell. No ground of its own — the chip is one colour, and the bar is
    /// drawn in ink that survives whichever colour that is.
    private func inlay(_ content: some View) -> some View {
        content
            .padding(.leading, Spacing.xsPlus)
            .padding(.trailing, Spacing.small - 2)
            .frame(maxHeight: .infinity)
            .overlay(alignment: .leading) {
                Rectangle()
                    .fill(isOnAccent ? Colors.themed(\.textOnAccent, alpha: 0.28) : Colors.borderSubtle.opacity(0.55))
                    .frame(width: Spacing.hairline, height: 10)
            }
    }

    private func bar(value: Double, tint: Color, trackTint: Color) -> some View {
        TerminalProgressBar(
            value: value,
            cells: Self.cells,
            showsValue: false,
            tint: tint,
            font: Typography.termXs,
            trackTint: trackTint)
            // The bar carries its own `ProgressView` representation; inside a button that
            // already declares a label, a value and a hint, a second element with its own role
            // would be read out twice and neither reading would be the control.
            .accessibilityHidden(true)
    }

    /// The groove. On unselected chips, `Colors.textTertiary` avoids `Colors.borderStrong`
    /// colliding with `surfaceElevated` in `umberDark` / `lilacDark` (`ContextFillBarPaletteTests`).
    /// On a filled/selected chip (`isOnAccent`), an opaque gray block clashes against tinted fills
    /// (e.g. `#B32969` Blush magenta and `#A29DCE` Dark lavender); a translucent `textOnAccent`
    /// groove stays harmonious and clearly separated from both the chip fill and lit `textOnAccent`
    /// cells.
    private var trackTint: Color {
        isOnAccent ? Colors.themed(\.textOnAccent, alpha: 0.28) : Colors.textTertiary
    }

    /// The lit run.
    ///
    /// Off an accent fill the tier is a hue: `accent` → `gold` → `error`. `error` separates from
    /// both others in every palette (ΔE ≥ 25.9) — it is the one colour this Monochrome+1 system
    /// reserves besides the accent. `gold` separates only in the THEMED palettes: in the base
    /// three (`terminalDark`, `oledDark`, `lightPaper`) every warm token is the accent, so
    /// `comfortable` and `approaching` share a colour there and the length separates them.
    ///
    /// `Colors.warning` — the semantically obvious pick, and what this drew until 2026-09-08 — is
    /// the accent in 34 of the 46 theme-and-scheme combinations against `gold`'s 15, a strict
    /// subset. That is why the old bar showed one colour where it promised two.
    ///
    /// ON an accent fill there is no hue left: see `isOnAccent`. The proportion is carried by
    /// the length, and the exact figure by the tooltip.
    ///
    /// Takes the STATE rather than `(tier, isCompacting)`: the `switch` is then exhaustive, and
    /// a new state cannot reach the screen until its author says here what it is painted in.
    /// That is the same compiler-led census the presentation uses — and the reason no separate
    /// "Ink" type is introduced: it would be a clone of `Tier` with one extra case.
    private func fillTint(for state: ContextFillPresentation.State) -> Color {
        switch state {
        // A uniform quiet tone — near the track by design: while the conversation is being
        // rewritten there is no proportion to report.
        case .compacting:
            return isOnAccent ? Colors.themed(\.textOnAccent, alpha: 0.55) : Colors.textSecondary
        // No measurement at all: the track is drawn and nothing is lit. A different statement
        // from "the context is empty", and only the tooltip tells the two apart.
        case .unmeasured: return .clear
        case .measured(let fill):
            switch ContextFillPresentation.tier(fill) {
            // No budget, no proportion — same picture as above, different reason.
            case .unknown: return .clear
            case .comfortable: return isOnAccent ? Colors.textOnAccent : Colors.accent
            case .approaching: return isOnAccent ? Colors.textOnAccent : Colors.gold
            case .atBudget: return isOnAccent ? Colors.textOnAccent : Colors.error
            }
        }
    }
}

#Preview("Context fill") {
    // The states the chip inlay can be in, on BOTH grounds it has to survive, at the size and
    // cell count it actually renders. Not the indicator itself: that reads two `@Observable`
    // objects out of the environment, and a preview standing one up would exercise the wiring
    // rather than the drawing.
    let cells = 4
    let steps: [(String, Double, Color)] = [
        ("  ?", 0, .clear),
        ("  0", 0, Colors.accent),
        ("  3", 0.03, Colors.accent),
        (" 28", 0.28, Colors.accent),
        (" 42", 0.42, Colors.accent),
        (" 62", 0.62, Colors.gold),
        (" 95", 0.95, Colors.error),
        ("100", 1.0, Colors.error),
    ]
    return HStack(alignment: .top, spacing: Spacing.large) {
        ForEach([false, true], id: \.self) { onAccent in
            VStack(alignment: .leading, spacing: Spacing.small) {
                Text(onAccent ? "selected" : "unselected")
                    .font(Typography.termXs)
                    .foregroundStyle(onAccent ? Colors.textOnAccent : Colors.textTertiary)
                ForEach(steps, id: \.0) { label, fraction, tint in
                    HStack(spacing: Spacing.small) {
                        Text(label)
                            .font(Typography.termXs)
                            .monospacedDigit()
                            .foregroundStyle(onAccent ? Colors.textOnAccent : Colors.textTertiary)
                        TerminalProgressBar(
                            value: fraction, cells: cells, showsValue: false,
                            tint: onAccent && tint != .clear ? Colors.textOnAccent : tint,
                            font: Typography.termXs,
                            trackTint: onAccent ? Colors.themed(\.textOnAccent, alpha: 0.28) : Colors.textTertiary)
                    }
                }
            }
            .padding()
            .background(onAccent ? Colors.accent : Colors.surfaceElevated)
            .clipShape(Rectangle())
        }
    }
    .padding()
    .background(Colors.surfaceCard)
}
