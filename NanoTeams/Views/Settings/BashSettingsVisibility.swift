import Foundation

/// Pure presentation logic for `BashSettingsView`: which sections and details are
/// relevant in each execution mode and toggle state. Split out (mnemonic:
/// `PlanningPhasePolicy` / `TeamSwitchPlanner`) so the relevance-gating is
/// unit-tested without rendering a view.
///
/// The model behind the gating: the **LLM judge** and the **Seatbelt sandbox** are
/// independent layers, and the execution mode decides whether commands can run at
/// all. When bash is `Off`, no command can run so all policy cards (`LLM Judge`,
/// `Sandbox`, and `Rules`) collapse. Otherwise, the `LLM Judge` and `Sandbox`
/// cards each show their independent on/off toggle and only reveal their detailed
/// controls when their own switch is on.
nonisolated enum BashSettingsVisibility {
    /// The `LLM Judge`, `Sandbox`, and `Rules` cards. Shown for `.manual`,
    /// `.semiAutomatic`, and `.auto`; hidden only for `.off` (no command can run,
    /// so nothing applies).
    static func showsPolicySections(mode: BashExecutionMode) -> Bool {
        mode != .off
    }

    /// Judge strictness picker, prompt preview, and model override disclosure.
    /// Shown only when bash is enabled and the LLM judge itself is on.
    static func showsJudgeDetails(mode: BashExecutionMode, judgeEnabled: Bool) -> Bool {
        mode != .off && judgeEnabled
    }

    /// Sandbox folder access table and unsandboxed fallback disclosure.
    /// Shown only when bash is enabled and Seatbelt sandbox confinement is on.
    static func showsSandboxDetails(mode: BashExecutionMode, sandboxEnabled: Bool) -> Bool {
        mode != .off && sandboxEnabled
    }
}
