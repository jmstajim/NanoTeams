import Foundation

/// The computer-use action a call's arguments describe — ONE function for the approval gate
/// that judges it (`LLMExecutionService.gateComputerUseCalls`) and the handler that emits it
/// (`ComputerUseHandlers`), both fed the same dictionary (`ToolCallArguments.prepare`).
///
/// Until 2026-11-09 the two sides each resolved the arguments their own way: the gate dropped a
/// blank `text` / `keys` and excluded the structural keys from the content fallback, the handler
/// did neither; the gate normalised a scroll's `target`, the handler did not. Every divergence
/// traced failed closed, but "the human approved X, the handler did Y" is a property to hold by
/// construction, not by tracing.
nonisolated enum ComputerUseArguments {

    /// The action `args` describe for the tool `canonicalName`, or `nil` for a tool that is not
    /// a computer-use tool. Throws the argument whose absence keeps it from being an action —
    /// the handler's refusal; the gate reads a throw as "cannot be judged" and denies.
    static func action(canonicalName: String, args: [String: Any]) throws -> ComputerUseAction? {
        switch canonicalName {
        case ToolNames.screenCapture:
            return .capture(
                target: nonEmpty(optionalString(args, "target")) ?? "screen",
                windowTitle: nonEmpty(optionalString(args, "window_title")))
        case ToolNames.uiClick:
            let (x, y) = try point(args)
            return .click(
                x: x, y: y,
                button: try clickButton(args),
                double: optionalBool(args, "double"),
                target: target(args))
        case ToolNames.uiType:
            let text = try requiredDirectNonEmptyString(
                args, key: "text", allowWhitespaceOnly: true,
                emptyRepair: "must not be empty — send the text to type.")
            return .typeText(text: text, target: target(args))
        case ToolNames.uiKey:
            // `key` arrives here as `keys` (`UIKeyTool.undeclaredArguments`); an empty value is
            // no keys.
            let keys = try requiredDirectNonEmptyString(
                args, key: "keys", allowWhitespaceOnly: false,
                emptyRepair: "must not be empty — send a key name or combo (e.g. \"return\", \"tab\", \"cmd+s\").")
            return .pressKey(keys: keys, target: target(args))
        case ToolNames.uiScroll:
            let (x, y) = try point(args)
            return .scroll(
                x: x, y: y, dx: optionalInt(args, "dx") ?? 0, dy: optionalInt(args, "dy") ?? 0,
                target: target(args))
        default:
            return nil
        }
    }

    /// Validates `ui_click.button` strictly (`"left"` / `"right"` only, case-insensitive after
    /// trimming) instead of silently defaulting unknown values like `"middle"` to left-click.
    private static func clickButton(_ args: [String: Any]) throws -> String {
        guard let value = args["button"], !(value is NSNull) else { return "left" }
        guard let raw = value as? String else {
            throw ToolArgumentError.invalidValue(
                key: "button",
                detail: "must be a string; received \(ToolArgumentError.jsonTypeName(of: value))")
        }
        let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard normalized == "left" || normalized == "right" else {
            throw ToolArgumentError.invalidValue(
                key: "button",
                detail: "must be one of: left, right; received '\(raw)'. Send \"left\" or \"right\", or omit button for left-click.")
        }
        return normalized
    }

    /// Reads a required non-empty string directly from `args[key]` without `__raw_input__`
    /// fallback (an OS action is never recovered from a document that failed to parse).
    /// Distinguishes absent / `null` (`missingRequired`) from empty or mistyped values
    /// (`invalidValue`) per R1.8.5.
    private static func requiredDirectNonEmptyString(
        _ args: [String: Any], key: String, allowWhitespaceOnly: Bool, emptyRepair: String
    ) throws -> String {
        guard let value = args[key], !(value is NSNull) else {
            throw ToolArgumentError.missingRequired(key)
        }
        guard let text = value as? String else {
            throw ToolArgumentError.invalidValue(
                key: key,
                detail: "must be a string; received \(ToolArgumentError.jsonTypeName(of: value))")
        }
        let isEmpty = allowWhitespaceOnly
            ? text.isEmpty
            : text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        guard !isEmpty else {
            throw ToolArgumentError.invalidValue(key: key, detail: emptyRepair)
        }
        return text
    }

    /// Both coordinates. `requiredInt` tells a missing coordinate from one the coercion cannot
    /// read — the runtime's type gate refuses the second before any handler runs, but a
    /// handler called directly must still not report an argument the model SENT as missing.
    private static func point(_ args: [String: Any]) throws -> (Int, Int) {
        (try requiredInt(args, "x"), try requiredInt(args, "y"))
    }

    private static func target(_ args: [String: Any]) -> String? {
        ComputerUseAction.normalizedTargetSpec(optionalString(args, "target"))
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        return value
    }
}
