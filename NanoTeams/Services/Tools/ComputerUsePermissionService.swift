import Foundation

/// Resolved runtime facts about a computer-use action, computed by the (impure) gate and
/// handed to the pure evaluator. Keeping resolution (NSWorkspace / capture metadata) out of
/// the evaluator makes the decision logic fully unit-testable.
nonisolated struct ComputerUseEvalInput: Hashable, Sendable {
    let action: ComputerUseAction
    /// The action targets NanoTeams itself (its own window) — unconditional deny.
    let isSelfTarget: Bool
    /// True if the allowlist is empty (no restriction) OR the target is in it.
    let targetAllowedByAllowlist: Bool
    /// Target app is in the per-run "always allow" set → skip the prompt.
    let sessionPreApproved: Bool
    /// Click/scroll coordinate falls inside the captured screenshot. `nil` when N/A
    /// (not a click/scroll) or unknown (no capture metadata yet, e.g. same-batch).
    let clickInBounds: Bool?
    /// A `screen_capture` already happened this run (for the first-capture gate).
    let captureAlreadyOccurredThisRun: Bool
}

/// Pure, stateless evaluator for computer-use actions. Precedence: **self-guard / deny > ask > allow**.
/// No I/O, no isolation — fully unit-testable. The gate turns `.ask` into a human prompt (manual)
/// or a judge call (auto), and denies `.ask` when no human is available in manual mode.
nonisolated enum ComputerUsePermissionService {

    static func evaluate(_ input: ComputerUseEvalInput, policy: ComputerUsePolicy) -> ComputerUsePermissionDecision {
        if let denial = denyDecision(for: input, policy: policy) { return denial }
        if input.sessionPreApproved { return .allow }
        if case .capture = input.action {
            return captureDecision(input: input, policy: policy)
        }
        if case .scroll = input.action { return .allow }
        if policy.mode == .auto, !policy.judgeEnabled { return .allow }
        return .ask(reason: "Mutating action — clicks, typing and key presses are reviewed individually.")
    }

    private static func denyDecision(
        for input: ComputerUseEvalInput, policy: ComputerUsePolicy
    ) -> ComputerUsePermissionDecision? {
        if input.isSelfTarget {
            return .deny(reason: "Cannot target NanoTeams itself.")
        }
        if input.clickInBounds == false {
            return .deny(reason: "Coordinates are outside the captured screenshot.")
        }
        if policy.mode == .off {
            return .deny(reason: "Computer Use is disabled by policy (mode: Off). No screen or input action can run in this step.")
        }
        if case .typeText(let text, _) = input.action,
           matchesAny(text, patterns: policy.blockedTypingPatterns) {
            return .deny(reason: "The text to type matches a blocked pattern.")
        }
        if case .pressKey(let keys, _) = input.action,
           matchesAny(keys, patterns: policy.blockedKeyCombos) {
            return .deny(reason: "The key combination is blocked.")
        }
        if !input.targetAllowedByAllowlist {
            return .deny(reason: "The target app is not in the allowlist.")
        }
        return nil
    }

    private static func captureDecision(
        input: ComputerUseEvalInput, policy: ComputerUsePolicy
    ) -> ComputerUsePermissionDecision {
        if input.captureAlreadyOccurredThisRun, policy.gateFirstCaptureOnly {
            return .allow
        }
        if policy.mode == .auto || policy.mode == .semiAutomatic {
            return .allow
        }
        return .ask(reason: "First screen capture this run — screen sharing is confirmed once per run.")
    }

    /// Case-insensitive match: tries each pattern as a regex, falling back to substring.
    static func matchesAny(_ text: String, patterns: [String]) -> Bool {
        for pattern in patterns {
            let trimmed = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if let re = try? NSRegularExpression(pattern: trimmed, options: [.caseInsensitive]) {
                let range = NSRange(text.startIndex..., in: text)
                if re.firstMatch(in: text, options: [], range: range) != nil { return true }
            } else if text.range(of: trimmed, options: [.caseInsensitive]) != nil {
                return true
            }
        }
        return false
    }
}
