import Foundation

/// Pure single-pass `{placeholder}` substitution shared by `Domain` and `Services/LLM`.
nonisolated enum TemplateSubstitution {

    /// Resolves a template string by replacing `{key}` placeholders with values from the dictionary.
    ///
    /// Single-pass scan over the TEMPLATE only — substituted values are data and are never
    /// re-scanned for `{key}` tokens. The prior `for (key, value) in placeholders` +
    /// `replacingOccurrences` loop made nested-token expansion depend on Swift Dictionary
    /// iteration order (re-randomized per process): a value containing `{otherKey}` was
    /// expanded or left literal based on hash seeding, producing non-deterministic prompt
    /// bytes and letting user-authored guidance smuggle chips like `{toolCalling}` into
    /// the resolved prompt. Unknown placeholders stay literal, as before.
    static func resolve(_ template: String, placeholders: [String: String]) -> String {
        guard !placeholders.isEmpty, template.contains("{") else { return template }
        var result = String()
        result.reserveCapacity(template.count)
        var index = template.startIndex
        while index < template.endIndex {
            let character = template[index]
            if character == "{",
               case let afterBrace = template.index(after: index),
               afterBrace < template.endIndex,
               let close = template[afterBrace...].firstIndex(of: "}"),
               let value = placeholders[String(template[afterBrace..<close])] {
                result += value
                index = template.index(after: close)
            } else {
                result.append(character)
                index = template.index(after: index)
            }
        }
        return result
    }
}
