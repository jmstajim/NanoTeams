import SwiftUI

// Key paths, NOT resolved `Color`s. A `static let` holding `Colors.x` is evaluated ONCE, on
// first access, and freezes whatever theme was active at that moment — every later theme
// switch leaves it stale until relaunch. Measured 2026-09-09: with the app opened under
// `rose` and switched to `cobalt`, `Colors.warning` correctly returned #F2E85C while this
// map still handed out #A29DCE. The same staleness was diagnosed and fixed for the NSColor
// accessors in `Colors.swift` (see the note above `nsTextPrimary`); these maps were missed.
// Storing the key path keeps the lookup static and moves resolution to call time, where
// `Colors.themed` already memoizes per theme.
nonisolated struct StatusDisplaySpec {
    let tint: KeyPath<ThemePalette, UInt64>
    let systemImage: String

    static var running: StatusDisplaySpec { .init(tint: \.info, systemImage: "circle.inset.filled") }
    static var paused: StatusDisplaySpec { .init(tint: \.warning, systemImage: "pause.circle") }
    static var needsInput: StatusDisplaySpec { .init(tint: \.gold, systemImage: "questionmark.bubble") }
    static var failed: StatusDisplaySpec { .init(tint: \.error, systemImage: "xmark.circle") }
    static var done: StatusDisplaySpec { .init(tint: \.success, systemImage: "checkmark.circle") }
}

nonisolated protocol StatusDisplayProviding: Hashable {
    var displaySpec: StatusDisplaySpec { get }
}

nonisolated extension StatusDisplayProviding {
    var tintColor: Color {
        Colors.themed(displaySpec.tint)
    }

    var systemImageName: String {
        displaySpec.systemImage
    }
}

// MARK: - StepStatus Display Extensions

extension StepStatus: StatusDisplayProviding {
    private static let displayLabelMap: [StepStatus: String] = [
        .pending: "Pending",
        .running: "Running",
        .paused: "Paused",
        .needsSupervisorInput: "Needs Supervisor input",
        .needsApproval: "Needs review",
        .failed: "Failed",
        .done: "Done",
    ]

    var displayLabel: String {
        Self.displayLabelMap[self] ?? rawValue
    }

    private static let shortDisplayLabelOverrides: [StepStatus: String] = [
        .needsSupervisorInput: "Needs Supervisor",
        .needsApproval: "Needs review",
    ]

    var shortDisplayLabel: String {
        Self.shortDisplayLabelOverrides[self] ?? displayLabel
    }

    var displaySpec: StatusDisplaySpec {
        switch self {
        case .pending: .init(tint: \.neutral, systemImage: "circle.dotted")
        case .running: .running
        case .paused: .paused
        case .needsSupervisorInput: .needsInput
        case .needsApproval: .init(tint: \.purple, systemImage: "checkmark.seal")
        case .failed: .failed
        case .done: .done
        }
    }
}

// MARK: - TaskStatus Display Extensions

extension TaskStatus: StatusDisplayProviding {
    var displaySpec: StatusDisplaySpec {
        switch self {
        case .running: .running
        case .done: .done
        case .paused: .paused
        case .waiting: .init(tint: \.neutral, systemImage: "circle")
        case .needsSupervisorInput: .needsInput
        case .needsSupervisorAcceptance: .init(tint: \.purple, systemImage: "eye.circle")
        case .failed: .failed
        }
    }

    // MARK: - Chat Mode Overrides

    private func resolvesAsChat(isChatMode: Bool) -> Bool {
        guard isChatMode else { return false }
        switch self {
        case .running, .needsSupervisorInput, .paused: return true
        default: return false
        }
    }

    func displayLabel(isChatMode: Bool) -> String {
        resolvesAsChat(isChatMode: isChatMode) ? "Chat" : displayLabel
    }

    func tintColor(isChatMode: Bool) -> Color {
        resolvesAsChat(isChatMode: isChatMode) ? Colors.textTertiary : tintColor
    }

    func systemImageName(isChatMode: Bool) -> String {
        resolvesAsChat(isChatMode: isChatMode) ? "bubble.left.and.bubble.right" : systemImageName
    }
}

// MARK: - TeamEngineState Display Extensions

extension TeamEngineState {
    /// One canonical visual descriptor for a team engine state — terminal glyph,
    /// lowercase label, foreground color, and the matching tint background.
    ///
    /// Single source of truth shared by the Team Board navbar badge
    /// (`TeamBoardTopBar`) and the delegation-layer graph pills
    /// (`GraphPanelView`) so the same engine state never renders two different
    /// colors. Colors mirror the `TaskStatus` / `StepStatus` semantic palette
    /// above (running→info, paused→warning, needsAcceptance→purple,
    /// needsSupervisorInput→gold, done→success, failed→error, idle→tertiary).
    nonisolated struct Display {
        let glyph: String
        let label: String
        let color: Color
        let tint: Color
    }

    /// Resolves the display descriptor for an optional engine state. `nil`
    /// (no engine yet) and `.pending` both read as idle. `isChatMode` swaps the
    /// `.running` label from "working" to "chat" (the navbar badge distinction).
    /// `nonisolated` (the body only reads nonisolated `Colors` / `TerminalGlyph`)
    /// so it's callable from tests even though `TeamEngineState` is `@MainActor`.
    nonisolated static func display(for state: TeamEngineState?, isChatMode: Bool = false) -> Display {
        switch state {
        case .running:
            return Display(glyph: TerminalGlyph.working,
                           label: isChatMode ? "chat" : "working",
                           color: Colors.info, tint: Colors.infoTint)
        case .paused:
            return Display(glyph: TerminalGlyph.paused, label: "paused",
                           color: Colors.warning, tint: Colors.warningTint)
        case .needsAcceptance:
            return Display(glyph: TerminalGlyph.review, label: "review",
                           color: Colors.purple, tint: Colors.purpleTint)
        case .needsSupervisorInput:
            return Display(glyph: TerminalGlyph.prompt, label: "needs input",
                           color: Colors.gold, tint: Colors.warningTint)
        case .done:
            return Display(glyph: TerminalGlyph.done, label: "done",
                           color: Colors.success, tint: Colors.neutralTint)
        case .failed:
            return Display(glyph: TerminalGlyph.failed, label: "failed",
                           color: Colors.error, tint: Colors.errorTint)
        case .pending, .none:
            return Display(glyph: TerminalGlyph.idle, label: "idle",
                           color: Colors.textTertiary, tint: Colors.dimTint)
        }
    }
}

// MARK: - Run Initialization Display

/// The one word for the window between "the Supervisor pressed Send / Play" and
/// `engine.start()` — the agent-instruction and role-skill rescans that feed the first
/// prompt, then the engine coming up.
///
/// One constant because two surfaces render it — the activity feed's trailing loader row
/// and the Quick Capture working header — and a word spelled twice is a word that drifts
/// (CLAUDE.md #123). The decision belongs to the value; the surfaces only draw it
/// (CLAUDE.md #107). `RunInitializationDisplayPinTests` holds the literal to this file, so
/// a third surface inherits the same word rather than inventing one.
///
/// Vocabulary it sits in, all of it already on screen for the phases either side of this
/// one: `Thinking…`, `Waiting`, `Processing 42%`, `Generating…`. The trailing ellipsis is
/// that family's "a process is live" mark — the sidebar, which shows only the braille
/// spinner and keeps its own `TaskStatus` label, deliberately renders no text from here.
nonisolated enum RunInitializationDisplay {
    static let caption = "Initializing…"
}
