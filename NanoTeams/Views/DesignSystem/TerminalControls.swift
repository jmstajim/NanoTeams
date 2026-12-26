import SwiftUI

// MARK: - Terminal Controls
//
// Custom Design-System replacements for the native macOS controls (Toggle,
// Button, Stepper, Slider, Picker). The native controls carry system chrome
// (vibrancy, the default blue accent, rounded-bezel popups) that fights the
// terminal aesthetic. These use DS tokens only — one lavender accent, sharp
// squircle corners, hairline borders, mono type, Reduce-Motion aware.

// MARK: - Toggle (pill switch)

/// Checkbox-style terminal switch: `[x]` ON / `[ ]` OFF, drawn as literal mono
/// characters per the design system's Switch spec (`components/forms/Switch.jsx`).
/// Applied via `.toggleStyle(.terminal)`; because `ToggleStyle` propagates
/// through the environment, setting it once at a window root restyles every
/// `Toggle` beneath it with no call-site changes.
struct TerminalToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        // @State/@Environment only work inside a real View, not on the style
        // struct itself — so the body lives in a nested view.
        StyleBody(configuration: configuration)
    }

    private struct StyleBody: View {
        let configuration: ToggleStyleConfiguration
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            HStack(spacing: Spacing.small) {
                configuration.label
                Spacer(minLength: Spacing.small)
                switchVisual(isOn: configuration.isOn)
            }
            .opacity(isEnabled ? 1 : 0.5)
            // Tap anywhere on the row (label included) toggles, matching the native control.
            .contentShape(Rectangle())
            .onTapGesture {
                withAnimation(reduceMotion ? nil : Animations.quick) {
                    configuration.isOn.toggle()
                }
            }
            // Keep a native, fully-described toggle in the accessibility tree while
            // the visual is custom (`$isOn` is the projected binding on the config).
            .accessibilityRepresentation {
                Toggle(isOn: configuration.$isOn) { configuration.label }
            }
        }

        // `[x]` / `[ ]` — bold mono brackets, signal color when on, tertiary when off.
        // Fixed-width text so the row doesn't shimmer when the inner glyph swaps.
        // `Typography.choiceMark` rather than the literal this spelled until 2026-09-11: the
        // choice list draws the same glyphs, and while the size lived in two places the two
        // primitives had already drifted a point apart.
        private func switchVisual(isOn: Bool) -> some View {
            Text(isOn ? TerminalGlyph.checkedBox : TerminalGlyph.uncheckedBox)
                .font(Typography.choiceMark)
                .foregroundStyle(isOn ? Colors.accent : Colors.textTertiary)
                .monospacedDigit()
                .contentTransition(.identity)
        }
    }
}

extension ToggleStyle where Self == TerminalToggleStyle {
    static var terminal: TerminalToggleStyle { TerminalToggleStyle() }
}

// MARK: - Toggle (chip strip variant)

/// Chip variant of the DS toggle — used in multi-select chip strips like the
/// weekday picker in `TaskAutomationSheet` (Mo/Tu/We/Th/Fr/Sa/Su). The default
/// `.terminal` style renders `[x]/[ ]` plus label on a row; that idiom doesn't
/// fit a 7-cell strip. This style renders the label itself as a squircle chip
/// — accent fill + textOnAccent when ON, surfaceElevated + hairline border
/// when OFF. Same accessibilityRepresentation so VO still reads the row as a
/// native Toggle. The label is 10pt micro type and never wraps: offered less
/// than its one line it keeps that line (`TerminalChipToggleStyleTests`) — the
/// server page's "Always allow" folded into two lines at the Settings window's
/// minimum width until 2026-10-28.
struct TerminalChipToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        StyleBody(configuration: configuration)
    }

    private struct StyleBody: View {
        let configuration: ToggleStyleConfiguration
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @State private var isHovered = false

        var body: some View {
            configuration.label
                .font(Typography.term2xs.weight(.medium))
                .tracking(Typography.labelTracking)
                .lineLimit(1)
                .foregroundStyle(foreground)
                .padding(.horizontal, Spacing.small)
                .padding(.vertical, Spacing.xs)
                .frame(minWidth: 28)
                // The whole chip at its ideal size — its fill and border included, which a
                // label fixed alone would overflow.
                .fixedSize()
                .background(
                    RoundedRectangle.squircle(CornerRadius.small).fill(background)
                )
                .overlay(
                    RoundedRectangle.squircle(CornerRadius.small)
                        .strokeBorder(border, lineWidth: 1)
                )
                .contentShape(RoundedRectangle.squircle(CornerRadius.small))
                .onTapGesture {
                    guard isEnabled else { return }
                    withAnimation(reduceMotion ? nil : Animations.quick) {
                        configuration.isOn.toggle()
                    }
                }
                .trackHover($isHovered)
                .animationWithReduceMotion(Animations.quick, value: effectiveHovered)
                .accessibilityRepresentation {
                    Toggle(isOn: configuration.$isOn) { configuration.label }
                }
                .accessibilityAddTraits(configuration.isOn ? [.isSelected] : [])
        }

        private var effectiveHovered: Bool { isEnabled && isHovered }

        private var foreground: Color {
            guard isEnabled else { return Colors.textSecondary }
            if configuration.isOn { return Colors.textOnAccent }
            return Colors.textPrimary
        }

        private var background: Color {
            guard isEnabled else {
                return configuration.isOn ? Colors.accentTint : Colors.surfaceElevatedSubtle
            }
            if configuration.isOn { return Colors.accent }
            return effectiveHovered ? Colors.surfaceHover : Colors.surfaceElevated
        }

        private var border: Color {
            guard isEnabled else {
                return configuration.isOn ? Colors.accentBorder : Colors.borderSubtle.opacity(0.55)
            }
            if configuration.isOn { return Colors.accent }
            return effectiveHovered ? Colors.borderStrong : Colors.borderSubtle
        }
    }
}

extension ToggleStyle where Self == TerminalChipToggleStyle {
    /// Multi-select chip-strip variant of `.terminal` — for compact label-as-chip
    /// affordances (weekday picker, day-of-week multi-select, tag pickers).
    static var terminalChip: TerminalChipToggleStyle { TerminalChipToggleStyle() }
}

// MARK: - Button

/// DS button style. Every variant frames its label with `[ … ]` brackets — the
/// brackets themselves are the button boundaries, with no outer rectangle stroke.
/// Variants: `primary` (accent-filled CTA), `secondary` (neutral bracketed action,
/// `surfaceHover` fill on hover), `ghost` (accent bracketed action, `accentTint`
/// fill on hover), `danger` (error-tinted bracketed action, `errorTint` fill on
/// hover). Replaces `.borderedProminent`/`.bordered`.
struct TerminalButtonStyle: ButtonStyle {
    nonisolated enum Variant: CaseIterable, Hashable, Sendable {
        case primary, secondary, ghost, danger
    }

    /// Semantic chrome resolved from `(variant, isEnabled, isHovered, isPressed)`.
    ///
    /// Kept `nonisolated` and token-keyed (never storing resolved `Color` values) so
    /// unit tests can verify the borderless background contract and WCAG bracket/label
    /// contrast across every palette (`TerminalButtonStyleSizeTests`, `DesignTokenPinTests`).
    nonisolated struct Chrome: Equatable, Sendable {
        enum ForegroundRole: Equatable, Sendable {
            case textOnAccent, textPrimary, textSecondary, accent, error

            var paletteKeyPath: KeyPath<ThemePalette, UInt64> {
                switch self {
                case .textOnAccent: return \.textOnAccent
                case .textPrimary: return \.textPrimary
                case .textSecondary: return \.textSecondary
                case .accent: return \.accent
                case .error: return \.error
                }
            }
        }

        enum BackgroundRole: Equatable, Sendable {
            case clear, accent, accentTint, surfaceHover, errorTint

            /// `nil` means `.clear` (transparent over the hosting surface).
            var paletteKeyPath: KeyPath<ThemePalette, UInt64>? {
                switch self {
                case .clear: return nil
                case .accent: return \.accent
                case .accentTint: return \.accentTint
                case .surfaceHover: return \.surfaceHover
                case .errorTint: return \.errorTint
                }
            }
        }

        /// `[ ]` brackets serve as the button's visual boundaries, so enabled rest
        /// (`0.75`) and hover (`0.90`) clear WCAG 1.4.11 (`>= 3.0:1`) across all 24
        /// palettes while `.regular` weight stays lighter than the `.semibold` label.
        /// Disabled brackets step down to `0.55` to distinguish disabled borderless
        /// buttons without dimming label ink below WCAG AA.
        static let enabledBracketOpacity: Double = 0.75
        static let hoveredBracketOpacity: Double = 0.90
        static let disabledBracketOpacity: Double = 0.55

        let foreground: ForegroundRole
        let background: BackgroundRole
        let bracketOpacity: Double
        let interactionOpacity: Double

        static func resolve(
            variant: Variant,
            isEnabled: Bool,
            isHovered: Bool,
            isPressed: Bool
        ) -> Chrome {
            let effectiveHovered = isEnabled && isHovered
            return Chrome(
                foreground: resolveForeground(variant: variant, isEnabled: isEnabled),
                background: resolveBackground(
                    variant: variant,
                    isEnabled: isEnabled,
                    isHovered: effectiveHovered
                ),
                bracketOpacity: resolveBracketOpacity(
                    isEnabled: isEnabled,
                    isHovered: effectiveHovered
                ),
                interactionOpacity: resolveInteractionOpacity(
                    variant: variant,
                    isEnabled: isEnabled,
                    isHovered: effectiveHovered,
                    isPressed: isPressed
                )
            )
        }

        private static func resolveForeground(variant: Variant, isEnabled: Bool) -> ForegroundRole {
            guard isEnabled else { return .textSecondary }
            switch variant {
            case .primary: return .textOnAccent
            case .secondary: return .textPrimary
            case .ghost: return .accent
            case .danger: return .error
            }
        }

        private static func resolveBackground(
            variant: Variant,
            isEnabled: Bool,
            isHovered: Bool
        ) -> BackgroundRole {
            guard isEnabled else {
                return variant == .primary ? .accentTint : .clear
            }
            if variant == .primary { return .accent }
            guard isHovered else { return .clear }
            switch variant {
            case .primary: return .accent
            case .secondary: return .surfaceHover
            case .ghost: return .accentTint
            case .danger: return .errorTint
            }
        }

        private static func resolveBracketOpacity(isEnabled: Bool, isHovered: Bool) -> Double {
            guard isEnabled else { return disabledBracketOpacity }
            return isHovered ? hoveredBracketOpacity : enabledBracketOpacity
        }

        /// Disabled buttons use explicit opaque/surface-blended tokens above instead of
        /// uncomposited `.opacity(0.45)` so label contrast stays WCAG AA across all themes.
        private static func resolveInteractionOpacity(
            variant: Variant,
            isEnabled: Bool,
            isHovered: Bool,
            isPressed: Bool
        ) -> Double {
            guard isEnabled else { return 1 }
            if isPressed { return 0.85 }
            if variant == .primary && isHovered { return 0.90 }
            return 1
        }
    }

    /// How much room the cell takes. The FORMAT is the variant's — brackets, colour, hover —
    /// and does not change with it; only type size and the box around it do.
    ///
    /// It exists so a button that has to sit inside a dense row (a card header, a chip strip)
    /// can stay a DS button. The alternative is what happened every previous time: a `.plain`
    /// button with its own font, padding and hit area at the call site — three decisions the
    /// style already owns, re-made by hand and drifting per site (see `[ Other… ]` in
    /// `SupervisorInquiryCard`, and the `.controlSize(.small)` next to a custom style in the
    /// Watchtower banner, which does nothing at all).
    ///
    /// `nonisolated` so the metric table is readable from a unit test rather than by eye
    /// (`TerminalButtonStyleSizeTests`).
    nonisolated enum Size {
        /// Every button that is a row of its own.
        case regular
        /// Beside 11pt text, inside a header or a chip strip. 20pt tall: the height of a
        /// composer-header row, so it drops in without moving the row it joins.
        case compact

        private struct Metrics {
            let labelFont: Font
            let bracketFont: Font
            let horizontalPadding: CGFloat
            let verticalPadding: CGFloat
            let minHeight: CGFloat
        }

        private var metrics: Metrics {
            switch self {
            case .regular:
                Metrics(
                    labelFont: Typography.subheadline.weight(.semibold),
                    bracketFont: Typography.subheadline.weight(.regular),
                    horizontalPadding: Spacing.medium,
                    verticalPadding: Spacing.xs + 1,
                    minHeight: Spacing.large + Spacing.small
                )
            case .compact:
                Metrics(
                    labelFont: Typography.captionSemibold,
                    bracketFont: Typography.caption,
                    horizontalPadding: Spacing.small,
                    verticalPadding: Spacing.xxs,
                    minHeight: Spacing.large
                )
            }
        }

        var labelFont: Font { metrics.labelFont }

        /// Same size as the label at `regular` weight — the brackets are chrome, and a
        /// bracket heavier than its label reads as a box rather than a cell.
        var bracketFont: Font { metrics.bracketFont }

        var horizontalPadding: CGFloat { metrics.horizontalPadding }
        var verticalPadding: CGFloat { metrics.verticalPadding }
        var minHeight: CGFloat { metrics.minHeight }
    }

    var variant: Variant = .secondary
    var size: Size = .regular

    func makeBody(configuration: Configuration) -> some View {
        // Hover/enabled state must live in a real View, not the style struct.
        StyleBody(configuration: configuration, variant: variant, size: size)
    }

    private struct StyleBody: View {
        let configuration: ButtonStyleConfiguration
        let variant: Variant
        let size: Size
        @Environment(\.isEnabled) private var isEnabled
        @State private var isHovered = false

        var body: some View {
            // Every variant wraps its label in `[ … ]` brackets that serve as the
            // button's own boundaries — no outer rectangle stroke border. Brackets use
            // `\u{00A0}` non-breaking spaces so `[ pause ]` never splits across lines,
            // regular weight so they stay lighter than the semibold label, and
            // hover-responsive opacity (`0.75` rest / `0.90` hover / `0.55` disabled).
            let chrome = Chrome.resolve(
                variant: variant,
                isEnabled: isEnabled,
                isHovered: isHovered,
                isPressed: configuration.isPressed
            )
            HStack(spacing: 0) {
                bracket("[\u{00A0}", opacity: chrome.bracketOpacity)
                configuration.label
                    .font(size.labelFont)
                    .lineLimit(1)
                bracket("\u{00A0}]", opacity: chrome.bracketOpacity)
            }
            .foregroundStyle(color(for: chrome.foreground))
            .padding(.horizontal, size.horizontalPadding)
            .padding(.vertical, size.verticalPadding)
            .frame(minHeight: size.minHeight)
            .background(
                RoundedRectangle.squircle(CornerRadius.small).fill(color(for: chrome.background))
            )
            .opacity(chrome.interactionOpacity)
            .contentShape(RoundedRectangle.squircle(CornerRadius.small))
            .trackHover($isHovered)
            .animationWithReduceMotion(Animations.quick, value: effectiveHovered)
        }

        private var effectiveHovered: Bool { isEnabled && isHovered }

        /// Bracket glyph at regular weight with state-resolved opacity (`Chrome`).
        @ViewBuilder private func bracket(_ glyph: String, opacity: Double) -> some View {
            Text(glyph)
                .font(size.bracketFont)
                .lineLimit(1)
                .fixedSize()
                .opacity(opacity)
        }

        private func color(for role: Chrome.ForegroundRole) -> Color {
            switch role {
            case .textOnAccent: return Colors.textOnAccent
            case .textPrimary: return Colors.textPrimary
            case .textSecondary: return Colors.textSecondary
            case .accent: return Colors.accent
            case .error: return Colors.error
            }
        }

        private func color(for role: Chrome.BackgroundRole) -> Color {
            switch role {
            case .clear: return .clear
            case .accent: return Colors.accent
            case .accentTint: return Colors.accentTint
            case .surfaceHover: return Colors.surfaceHover
            case .errorTint: return Colors.errorTint
            }
        }
    }
}

extension ButtonStyle where Self == TerminalButtonStyle {
    static var terminalPrimary: TerminalButtonStyle { .init(variant: .primary) }
    static var terminalSecondary: TerminalButtonStyle { .init(variant: .secondary) }
    static var terminalGhost: TerminalButtonStyle { .init(variant: .ghost) }
    /// `.terminalGhost` sized to sit inside a dense row — a card header, a chip strip.
    static var terminalGhostCompact: TerminalButtonStyle {
        .init(variant: .ghost, size: .compact)
    }
    static var terminalDanger: TerminalButtonStyle { .init(variant: .danger) }
}

// MARK: - Stepper (chevron up/down)

/// The DS stepper control — a stacked `+` / `−` text-glyph pair (mono characters,
/// not SF Symbols — terminal idiom). Replaces the native `Stepper`'s bezel.
/// Used by `SettingsStepperControl` and any standalone stepper.
struct TerminalStepperButtons: View {
    @Binding var value: Int
    let range: ClosedRange<Int>
    var step: Int = 1
    /// Optional a11y value override (e.g. the "Unlimited" sentinel string).
    var valueText: String? = nil
    var onChange: (() -> Void)? = nil
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        VStack(spacing: 0) {
            glyphButton("+", enabled: isEnabled && value < range.upperBound) {
                value = min(range.upperBound, value + step)
                onChange?()
            }
            Rectangle().fill(Colors.borderSubtle.opacity(0.55)).frame(height: Spacing.hairline)
            glyphButton("−", enabled: isEnabled && value > range.lowerBound) {
                value = max(range.lowerBound, value - step)
                onChange?()
            }
        }
        .frame(width: 22)
        .background(
            isEnabled ? Colors.surfaceElevated : Colors.surfaceElevatedSubtle,
            in: RoundedRectangle.squircle(CornerRadius.small)
        )
        .overlay(
            RoundedRectangle.squircle(CornerRadius.small)
                .strokeBorder(Colors.borderSubtle.opacity(0.55), lineWidth: Spacing.hairline)
        )
        // Present as ONE adjustable element (like the native Stepper) rather than
        // two unlabelled glyph buttons.
        .accessibilityElement(children: .ignore)
        .accessibilityValue(valueText ?? "\(value)")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: value = min(range.upperBound, value + step)
            case .decrement: value = max(range.lowerBound, value - step)
            @unknown default: break
            }
            onChange?()
        }
    }

    private func glyphButton(_ glyph: String, enabled: Bool, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(glyph)
                .font(Typography.termXs.weight(.bold))
                .foregroundStyle(enabled ? Colors.textSecondary : Colors.textQuaternary)
                .frame(width: 22, height: 12)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
    }
}

// MARK: - Slider

/// A custom DS slider: hairline rectangular track + accent fill + draggable
/// square knob (sharp 1px-radius cell — terminal idiom), with optional square
/// tick marks when `step` divides the range into a small count.
struct TerminalSlider: View {
    @Binding var value: Double
    var range: ClosedRange<Double> = 0...1
    var step: Double? = nil
    @Environment(\.isEnabled) private var isEnabled

    private let trackHeight: CGFloat = 4
    private let knob: CGFloat = 14

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width
            let fraction = fractionFor(value)
            let knobX = knob / 2 + fraction * max(0, width - knob)
            let activeColor = isEnabled ? Colors.accent : Colors.textTertiary

            ZStack(alignment: .leading) {
                Rectangle()
                    .fill(isEnabled ? Colors.surfaceElevated : Colors.surfaceElevatedSubtle)
                    .overlay(
                        Rectangle()
                            .strokeBorder(
                                isEnabled ? Colors.borderSubtle : Colors.borderSubtle.opacity(0.55),
                                lineWidth: Spacing.hairline
                            )
                    )
                    .frame(height: trackHeight)

                Rectangle()
                    .fill(activeColor)
                    .frame(width: max(trackHeight, knobX), height: trackHeight)

                if let ticks = tickFractions {
                    ForEach(ticks, id: \.self) { tick in
                        Rectangle()
                            .fill(Colors.textQuaternary)
                            .frame(width: 2, height: 2)
                            .offset(x: knob / 2 + tick * max(0, width - knob) - 1)
                    }
                }

                RoundedRectangle.squircle(CornerRadius.accent)
                    .fill(activeColor)
                    .overlay(
                        RoundedRectangle.squircle(CornerRadius.accent)
                            .strokeBorder(Colors.surfacePrimary, lineWidth: 2)
                    )
                    .frame(width: knob, height: knob)
                    .offset(x: knobX - knob / 2)
            }
            .frame(height: knob)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { g in
                        guard isEnabled else { return }
                        let f = max(0, min(1, (g.location.x - knob / 2) / max(1, width - knob)))
                        value = valueFor(fraction: f)
                    }
            )
        }
        .frame(height: knob)
        .accessibilityRepresentation {
            if let step {
                Slider(value: $value, in: range, step: step)
            } else {
                Slider(value: $value, in: range)
            }
        }
    }

    private func fractionFor(_ candidateValue: Double) -> CGFloat {
        let span = range.upperBound - range.lowerBound
        guard span > 0 else { return 0 }
        return CGFloat((min(max(candidateValue, range.lowerBound), range.upperBound) - range.lowerBound) / span)
    }

    private func valueFor(fraction f: CGFloat) -> Double {
        let span = range.upperBound - range.lowerBound
        var v = range.lowerBound + Double(f) * span
        if let step, step > 0 {
            v = (v / step).rounded() * step
        }
        return min(max(v, range.lowerBound), range.upperBound)
    }

    private var tickFractions: [CGFloat]? {
        guard let step, step > 0 else { return nil }
        let count = (range.upperBound - range.lowerBound) / step
        guard count >= 2, count <= 24 else { return nil }
        let n = Int(count.rounded())
        return (0...n).map { CGFloat(Double($0) / Double(n)) }
    }
}

// MARK: - Picker (menu dropdown)

/// A DS dropdown picker — a custom-labelled `Menu` (current value + `⌄` chevron
/// glyph) over a transient option menu. Replaces the native popup `Picker`'s
/// bezel. Options are `(value, label)` pairs.
struct TerminalPicker<Value: Hashable>: View {
    @Binding var selection: Value
    let options: [(value: Value, label: String)]
    var placeholder: String = "—"
    /// When true the picker fills the width offered by its container and the
    /// label head-truncates instead of hugging its content. Opt-in so the
    /// default (hug + `.fixedSize`) is preserved for short-option pickers;
    /// used for long model slugs that would otherwise blow out the row.
    var fillsWidth: Bool = false
    @Environment(\.isEnabled) private var isEnabled

    private var currentLabel: String {
        options.first { $0.value == selection }?.label ?? placeholder
    }

    var body: some View {
        Menu {
            ForEach(options, id: \.value) { option in
                Button {
                    selection = option.value
                } label: {
                    if option.value == selection {
                        Label(option.label, systemImage: "checkmark")
                    } else {
                        Text(option.label)
                    }
                }
            }
        } label: {
            HStack(spacing: Spacing.xs) {
                Text(currentLabel)
                    .font(Typography.termSm)
                    .foregroundStyle(isEnabled ? Colors.textPrimary : Colors.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.head)
                Spacer(minLength: Spacing.xs)
                Image(systemName: "chevron.up.chevron.down")
                    .font(Typography.termXs.weight(.semibold))
                    .foregroundStyle(isEnabled ? Colors.accent : Colors.textTertiary)
            }
            .padding(.horizontal, Spacing.small)
            .padding(.vertical, Spacing.xs + 1)
            .frame(maxWidth: fillsWidth ? .infinity : nil, minHeight: Spacing.large + Spacing.small, alignment: .leading)
            .background(
                isEnabled ? Colors.surfaceElevated : Colors.surfaceElevatedSubtle,
                in: RoundedRectangle.squircle(CornerRadius.small)
            )
            .overlay(
                RoundedRectangle.squircle(CornerRadius.small)
                    .strokeBorder(
                        isEnabled ? Colors.borderSubtle : Colors.borderSubtle.opacity(0.55),
                        lineWidth: 1
                    )
            )
            .contentShape(RoundedRectangle.squircle(CornerRadius.small))
        }
        .menuStyle(.borderlessButton)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize(horizontal: !fillsWidth, vertical: false)
        .help(currentLabel)
    }
}

// MARK: - Segmented (tab-style picker)

/// A DS segmented control for small mutually-exclusive choices that read as a
/// tab strip (not a dropdown). Custom-drawn — no native segmented bezel.
struct TerminalSegmentedPicker<Value: Hashable>: View {
    @Binding var selection: Value
    let options: [(value: Value, label: String)]
    /// When `true` (default), segments split the container width evenly. Pass `false`
    /// when the picker sits beside a `Spacer()` in an `HStack` so segments hug their
    /// labels instead of competing 50/50 with the spacer.
    var fillsWidth: Bool = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled
    @State private var hoveredValue: Value? = nil

    private var horizontalSegmentPadding: CGFloat {
        fillsWidth && options.count >= 4 ? Spacing.xsPlus : Spacing.small
    }

    var body: some View {
        HStack(spacing: 0) {
            ForEach(options, id: \.value) { option in
                let isSelected = option.value == selection
                let isSegmentHovered = isEnabled && !isSelected && hoveredValue == option.value
                Button {
                    withAnimation(reduceMotion ? nil : Animations.quick) { selection = option.value }
                } label: {
                    Text(option.label)
                        .font(Typography.termXs.weight(isSelected ? .semibold : .medium))
                        .lineLimit(1)
                        .foregroundStyle(
                            isEnabled && (isSelected || isSegmentHovered)
                                ? Colors.textPrimary
                                : Colors.textSecondary
                        )
                        .padding(.horizontal, horizontalSegmentPadding)
                        .padding(.vertical, Spacing.xs)
                        .frame(maxWidth: fillsWidth ? .infinity : nil)
                        .fixedSize(horizontal: !fillsWidth, vertical: false)
                        .background(
                            segmentBackground(isSelected: isSelected, isSegmentHovered: isSegmentHovered),
                            ignoresSafeAreaEdges: []
                        )
                        .overlay(alignment: .bottom) {
                            if isSelected {
                                Rectangle()
                                    .fill(isEnabled ? Colors.accent : Colors.textTertiary)
                                    .frame(height: 2)
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { hovering in
                    if hovering {
                        hoveredValue = option.value
                    } else if hoveredValue == option.value {
                        hoveredValue = nil
                    }
                }
                .accessibilityAddTraits(isSelected ? [.isSelected] : [])
            }
        }
        .fixedSize(horizontal: !fillsWidth, vertical: false)
        .background(
            isEnabled ? Colors.surfacePrimary : Colors.surfaceElevatedSubtle,
            ignoresSafeAreaEdges: []
        )
        .overlay(
            Rectangle()
                .strokeBorder(Colors.borderSubtle.opacity(0.55), lineWidth: Spacing.hairline)
        )
    }

    private func segmentBackground(isSelected: Bool, isSegmentHovered: Bool) -> Color {
        if isSelected { return Colors.accentTint }
        if isSegmentHovered { return Colors.surfaceHover }
        return Color.clear
    }
}

// MARK: - TextField (terminal chrome)

/// `terminalField()` styles a SwiftUI `TextField` after `.textFieldStyle(.plain)`
/// with the DS chrome: 2pt squircle, `surfacePrimary` fill, 1px `borderSubtle`
/// hairline, mono content. Replaces `.textFieldStyle(.roundedBorder)`'s native
/// bezel everywhere. Pair with `.textFieldStyle(.plain)` at the call site so
/// AppKit's bezel disappears before our chrome is drawn over it.
struct TerminalFieldChrome: ViewModifier {
    func body(content: Content) -> some View {
        content
            .font(Typography.termBase)
            .foregroundStyle(Colors.textPrimary)
            .inputSurface(.field)
    }
}

extension View {
    /// DS chrome for a `TextField`. Use with `.textFieldStyle(.plain)` to drop
    /// the native bezel first.
    func terminalField() -> some View { modifier(TerminalFieldChrome()) }
}

// MARK: - DatePicker (terminal chrome)

/// A DS date/time picker — the native `DatePicker` rendered `.field` style and
/// wrapped in our chrome (squircle, hairline border, `surfaceElevated` fill,
/// accent caret). Reuses native interaction (popover calendar / spinner). Lives
/// here so every call site reads `TerminalDatePicker(...)` instead of repeating
/// the same chrome wrap inline.
struct TerminalDatePicker: View {
    @Binding var selection: Date
    var components: DatePickerComponents = [.date, .hourAndMinute]
    var label: String = ""
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        DatePicker(label, selection: $selection, displayedComponents: components)
            .labelsHidden()
            .datePickerStyle(.field)
            .font(Typography.termSm)
            .foregroundStyle(isEnabled ? Colors.textPrimary : Colors.textSecondary)
            .padding(.horizontal, Spacing.small)
            .padding(.vertical, Spacing.xs)
            .frame(minHeight: Spacing.large + Spacing.small)
            .background(
                isEnabled ? Colors.surfaceElevated : Colors.surfaceElevatedSubtle,
                in: RoundedRectangle.squircle(CornerRadius.small)
            )
            .overlay(
                RoundedRectangle.squircle(CornerRadius.small)
                    .strokeBorder(
                        isEnabled ? Colors.borderSubtle : Colors.borderSubtle.opacity(0.55),
                        lineWidth: 1
                    )
            )
            .fixedSize(horizontal: true, vertical: false)
    }
}

// MARK: - Previews

#Preview("Terminal Controls") {
    @Previewable @State var enterSendsMessage = true
    @Previewable @State var autovisor = false
    @Previewable @State var iterations = 12
    @Previewable @State var temperature = 0.4
    @Previewable @State var teamName = "Engineering"
    @Previewable @State var when = Date.now

    VStack(alignment: .leading, spacing: Spacing.large) {
        TerminalPane(title: "Input") {
            VStack(alignment: .leading, spacing: Spacing.medium) {
                Toggle(isOn: $enterSendsMessage) {
                    Text("Enter sends message").font(Typography.termBase)
                }
                Toggle(isOn: $autovisor) {
                    Text("Enable Autovisor").font(Typography.termBase)
                }
            }
            .toggleStyle(.terminal)
        }

        TerminalPane(title: "Text Field") {
            VStack(alignment: .leading, spacing: Spacing.xs) {
                Text("Team name").font(Typography.termXs).foregroundStyle(Colors.textSecondary)
                TextField("Enter team name", text: $teamName)
                    .textFieldStyle(.plain)
                    .terminalField()
            }
        }

        TerminalPane(title: "Stepper") {
            HStack(spacing: Spacing.medium) {
                Text("Max iterations").font(Typography.termBase)
                Spacer()
                Text("\(iterations)")
                    .font(Typography.termBase)
                    .foregroundStyle(Colors.textPrimary)
                    .monospacedDigit()
                TerminalStepperButtons(value: $iterations, range: 0...100)
            }
        }

        TerminalPane(title: "Slider") {
            VStack(alignment: .leading, spacing: Spacing.small) {
                HStack {
                    Text("Temperature").font(Typography.termBase)
                    Spacer()
                    Text(String(format: "%.2f", temperature))
                        .font(Typography.termBase)
                        .foregroundStyle(Colors.accent)
                        .monospacedDigit()
                }
                TerminalSlider(value: $temperature, range: 0...1, step: 0.1)
            }
        }

        TerminalPane(title: "Date / Time") {
            HStack(spacing: Spacing.medium) {
                Text("Fire at").font(Typography.termBase)
                Spacer()
                TerminalDatePicker(selection: $when, components: [.date, .hourAndMinute])
            }
        }
    }
    .padding(Spacing.xl)
    .frame(width: 560)
    .background(Colors.surfacePrimary)
    .fontDesign(.monospaced)
}

#if DEBUG
// periphery:ignore - used in #Preview macros below
private struct TerminalButtonGalleryPreview: View {
    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.large) {
            TerminalPane(title: "Top Bar Baseline") {
                HStack(alignment: .center, spacing: Spacing.small) {
                    StatusGlyph(glyph: "●", color: Colors.success, font: Typography.termSm)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Implement borderless brackets")
                            .font(Typography.termMd.weight(.semibold))
                            .foregroundStyle(Colors.textPrimary)
                            .lineLimit(1)
                        Text("Design System")
                            .font(Typography.termXs)
                            .foregroundStyle(Colors.textSecondary)
                            .lineLimit(1)
                    }
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

                    Button("pause") {}
                        .buttonStyle(.terminalSecondary)
                        .fixedSize()
                    NavbarActionsCluster {
                        Button {} label: { Label("Automation", systemImage: "arrow.triangle.2.circlepath") }
                        Button {} label: { Label("More", systemImage: "ellipsis") }
                        Button {} label: { Label("Side Panel", systemImage: "sidebar.right") }
                    }
                }
                .frame(height: 38)
            }

            TerminalPane(title: "Regular — Enabled & Disabled") {
                VStack(alignment: .leading, spacing: Spacing.small) {
                    HStack(spacing: Spacing.small) {
                        Button("Allow") {}.buttonStyle(.terminalPrimary)
                        Button("pause") {}.buttonStyle(.terminalSecondary)
                        Button("Edit") {}.buttonStyle(.terminalGhost)
                        Button("Deny") {}.buttonStyle(.terminalDanger)
                    }
                    HStack(spacing: Spacing.small) {
                        Button("Allow") {}.buttonStyle(.terminalPrimary).disabled(true)
                        Button("pause") {}.buttonStyle(.terminalSecondary).disabled(true)
                        Button("Edit") {}.buttonStyle(.terminalGhost).disabled(true)
                        Button("Deny") {}.buttonStyle(.terminalDanger).disabled(true)
                    }
                }
            }

            TerminalPane(title: "Compact — Enabled & Disabled") {
                VStack(alignment: .leading, spacing: Spacing.small) {
                    HStack(spacing: Spacing.small) {
                        Button("Allow") {}.buttonStyle(TerminalButtonStyle(variant: .primary, size: .compact))
                        Button("pause") {}.buttonStyle(TerminalButtonStyle(variant: .secondary, size: .compact))
                        Button("Ask as form") {}.buttonStyle(.terminalGhostCompact)
                        Button("Deny") {}.buttonStyle(TerminalButtonStyle(variant: .danger, size: .compact))
                    }
                    HStack(spacing: Spacing.small) {
                        Button("Allow") {}.buttonStyle(TerminalButtonStyle(variant: .primary, size: .compact)).disabled(true)
                        Button("pause") {}.buttonStyle(TerminalButtonStyle(variant: .secondary, size: .compact)).disabled(true)
                        Button("Ask as form") {}.buttonStyle(.terminalGhostCompact).disabled(true)
                        Button("Deny") {}.buttonStyle(TerminalButtonStyle(variant: .danger, size: .compact)).disabled(true)
                    }
                }
            }

            TerminalPane(title: "Approval Card Surface") {
                HStack(spacing: Spacing.xs) {
                    Button("Allow") {}.buttonStyle(.terminalPrimary)
                    Button("Deny") {}.buttonStyle(.terminalDanger)
                    Button("Always allow") {}.buttonStyle(.terminalSecondary)
                }
                .padding(Spacing.small)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Colors.surfaceCard, in: RoundedRectangle.squircle(CornerRadius.small))
            }
        }
        .padding(Spacing.large)
        .frame(width: 580)
        .background(Colors.surfacePrimary)
        .fontDesign(.monospaced)
    }
}

#Preview("Terminal Buttons — Dark") {
    let _ = PreviewFixtures.applyTheme(.terminal)
    TerminalButtonGalleryPreview()
        .preferredColorScheme(.dark)
}

#Preview("Terminal Buttons — Blush") {
    let _ = PreviewFixtures.applyTheme(.blush)
    TerminalButtonGalleryPreview()
        .preferredColorScheme(.light)
}
#endif
