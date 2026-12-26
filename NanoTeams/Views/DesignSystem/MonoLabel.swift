import SwiftUI

// MARK: - MonoLabel

/// The design system's signature labelling device: small UPPERCASE monospace
/// text with wide tracking and an optional trailing hairline rule.
/// Use it for section headers, field labels, and graph annotations.
///
/// Write the text in normal case — it's uppercased here.
struct MonoLabel: View {
    enum Size { case xs, sm }

    let text: String
    var size: Size = .sm
    /// Tint the label with the accent instead of secondary text.
    var accent: Bool = false
    /// Kept for source compatibility; decorative trailing hairline wires are retired.
    var rule: Bool = false
    /// Kept for source compatibility; decorative `▌` block bars are disabled per Phosphor Tiling.
    var marker: Bool = false

    var body: some View {
        Text(text.uppercased())
            .font(font)
            .fontWeight(.medium)
            .tracking(Typography.labelTracking)
            .foregroundStyle(accent ? Colors.accent : Colors.textSecondary)
            .lineLimit(1)
            .fixedSize()
            .accessibilityElement(children: .combine)
            .accessibilityLabel(text)
            .accessibilityAddTraits(.isHeader)
    }

    private var font: Font {
        switch size {
        case .xs: Typography.term2xs
        case .sm: Typography.termXs
        }
    }
}

// MARK: - Prompt Marker

/// A leading terminal prompt marker (`›`) in the accent color.
/// Used in text-entry inputs and command surfaces.
struct PromptMarker: View {
    /// Kept for source compatibility; blinking `█` cursors are retired per `DesignSystem/SKILL.md`.
    init(cursor _: Bool = false) {}

    var body: some View {
        Text(TerminalGlyph.prompt)
            .font(Typography.termBase)
            .foregroundStyle(Colors.accent)
            .accessibilityHidden(true)
    }
}

#Preview("MonoLabel") {
    VStack(alignment: .leading, spacing: Spacing.medium) {
        MonoLabel(text: "Activity feed")
        MonoLabel(text: "Live", accent: true)
        MonoLabel(text: "Roles", rule: true)
        MonoLabel(text: "run #4", size: .xs)
        HStack { PromptMarker(); Text("describe your task…").font(Typography.termBase).foregroundStyle(Colors.textSecondary) }
    }
    .padding(Spacing.large)
    .frame(width: 360, alignment: .leading)
    .background(Colors.surfaceCard)
    .fontDesign(.monospaced)
}
