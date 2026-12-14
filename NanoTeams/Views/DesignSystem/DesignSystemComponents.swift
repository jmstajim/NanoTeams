import SwiftUI

// MARK: - Design System Components

// MARK: - Background

/// App background fill
struct NTMSBackground: View {
    var body: some View {
        Colors.surfacePrimary
            .ignoresSafeArea()
    }
}

// MARK: - Section Header

/// Section header with optional action button
struct NTMSSectionHeader: View {
    let title: String
    var systemImage: String?
    var action: (() -> Void)?
    var actionLabel: String?

    var body: some View {
        HStack(spacing: Spacing.s) {
            HStack(spacing: Spacing.xs) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .font(Typography.termXs)
                        .foregroundStyle(Colors.textSecondary)
                }
                Text(title.uppercased())
                    .font(Typography.termXs)
                    .fontWeight(.semibold)
                    .tracking(Typography.labelTracking)
                    .foregroundStyle(Colors.textSecondary)
                    .lineLimit(1)
            }
            .fixedSize()
            .accessibilityAddTraits(.isHeader)

            Spacer(minLength: 0)

            if let action, let actionLabel {
                Button(action: action) {
                    Text(actionLabel)
                        .font(Typography.termXs.weight(.medium))
                }
                .buttonStyle(.plain)
                .foregroundStyle(Colors.accent)
                .fixedSize()
            }
        }
        .padding(.bottom, Spacing.xs)
    }
}

// MARK: - Empty State

/// Empty state with actionable guidance.
/// Hand-rolled VStack (not `ContentUnavailableView`) so the title + message
/// honor Typography tokens (mono everywhere) instead of falling back to
/// SF Pro inside Apple's opinionated empty-state chrome.
struct NTMSEmptyState: View {
    let title: String
    let message: String
    let systemImage: String
    var action: (() -> Void)?
    var actionLabel: String?

    var body: some View {
        VStack(spacing: Spacing.s) {
            Image(systemName: systemImage)
                .font(Typography.term2xl.weight(.light))
                .foregroundStyle(Colors.textTertiary)
                .accessibilityHidden(true)

            Text(title)
                .font(Typography.termLg)
                .foregroundStyle(Colors.textPrimary)
                .multilineTextAlignment(.center)

            Text(message)
                .font(Typography.termSm)
                .foregroundStyle(Colors.textSecondary)
                .multilineTextAlignment(.center)
                .lineLimit(nil)
                .fixedSize(horizontal: false, vertical: true)

            if let action, let actionLabel {
                Button(actionLabel, action: action)
                    .buttonStyle(.terminalPrimary)
                    .padding(.top, Spacing.xs)
            }
        }
        .padding(Spacing.m)
        .frame(maxWidth: 360)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Search Empty State

/// Mono variant of `ContentUnavailableView.search(text:)`. Apple's stock
/// search-empty view uses SF Pro at the title/description level, which
/// breaks the "mono everywhere" rule. Drop-in replacement for
/// `ContentUnavailableView.search(text: searchText)` at every
/// no-results-for-query site (RoleListView, ArtifactListView,
/// ToolSelectionView).
struct NTMSSearchEmptyState: View {
    let searchText: String

    var body: some View {
        NTMSEmptyState(
            title: searchText.isEmpty ? "No Results" : "No Results for \"\(searchText)\"",
            message: "Try a different search.",
            systemImage: "magnifyingglass"
        )
    }
}

// MARK: - Info Tip Hover Scope

extension EnvironmentValues {
    @Entry var infoTipContainerHovered: Bool? = nil
}

private struct InfoTipHoverScopeModifier: ViewModifier {
    @State private var isHovered = false

    func body(content: Content) -> some View {
        content
            .contentShape(Rectangle())
            .onHover { isHovered = $0 }
            .environment(\.infoTipContainerHovered, isHovered)
    }
}

extension View {
    /// Marks a row or card header as the hover region that reveals nested click-only
    /// `InfoTip` icons (`opacity: 0 → 1`) with zero layout shift and no responder/focus
    /// participation (`CLAUDE.md #50`). Attach strictly to compact headers/rows — never
    /// around `NSScrollView`-backed editors.
    func infoTipHoverScope() -> some View {
        modifier(InfoTipHoverScopeModifier())
    }
}

// MARK: - Info Tip

/// Hover-revealed, click-only `ⓘ` button that opens a monospaced Markdown popover.
///
/// Resting visibility stays at `opacity: 0` (preserving layout slot and VoiceOver tree)
/// until its enclosing `.infoTipHoverScope()` row/header is hovered (`Colors.textSecondary`),
/// or until the icon itself is hovered/open (`tint`, default `Colors.accent`). Pass
/// `alwaysVisible: true` for active warnings that must stay visible at rest.
///
/// Deliberately carries NO `.keyboardShortcut` / `.focusable`: instances sit in
/// the ancestor chain of `NSScrollView`-backed editors, where responder-participating
/// content re-enters SwiftUI's display list on every CoreAnimation frame the scroll
/// view emits (CLAUDE.md #50). `isPresented` stays local to this leaf for the same
/// reason — lifting it would invalidate the host's body on every toggle.
struct InfoTip: View {
    let text: String
    let systemImage: String
    let tint: Color
    let font: Font
    let accessibilityLabel: String
    let alwaysVisible: Bool

    @Environment(\.infoTipContainerHovered) private var containerHovered
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isPresented: Bool
    @State private var isIconHovered = false

    // Explicit rather than memberwise so `text` stays positional-first —
    // `InfoTip("…")` is the common call. Defaults live here only, so there is
    // one place to change the plain-info rendering.
    init(
        _ text: String,
        systemImage: String = "info.circle",
        tint: Color = Colors.accent,
        font: Font = Typography.termXs.weight(.light),
        accessibilityLabel: String = "More information",
        alwaysVisible: Bool = false,
        initialPresented: Bool = false
    ) {
        self.text = text
        self.systemImage = systemImage
        self.tint = tint
        self.font = font
        self.accessibilityLabel = accessibilityLabel
        self.alwaysVisible = alwaysVisible
        self._isPresented = State(initialValue: initialPresented)
    }

    private var isVisible: Bool {
        alwaysVisible || isPresented || isIconHovered || (containerHovered == true)
    }

    private var glyphColor: Color {
        if isPresented || isIconHovered { return tint }
        return alwaysVisible ? tint : Colors.textSecondary
    }

    var body: some View {
        Button {
            isPresented.toggle()
        } label: {
            Image(systemName: systemImage)
                .font(font)
                .foregroundStyle(glyphColor)
                .frame(width: 18, height: 18)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(isVisible ? 1 : 0)
        .animation(reduceMotion ? nil : Animations.quick, value: isVisible)
        .onHover { isIconHovered = $0 }
        .accessibilityLabel(accessibilityLabel)
        .accessibilityHint(plainText)
        .terminalPopover(isPresented: $isPresented) {
            popoverText
                .font(Typography.termSm)
                .fontDesign(.monospaced)
                .lineSpacing(2)
                .foregroundStyle(Colors.textPrimary)
                .textSelection(.enabled)
                .frame(idealWidth: 260, maxWidth: 300, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .padding(Spacing.m)
        }
    }

    @ViewBuilder
    private var popoverText: some View {
        if let attributed = Self.parsedMarkdown(text) {
            Text(attributed)
        } else {
            Text(text)
        }
    }

    private var plainText: String {
        if let attributed = Self.parsedMarkdown(text) {
            return String(attributed.characters)
        }
        return text
    }

    private static func parsedMarkdown(_ raw: String) -> AttributedString? {
        try? AttributedString(
            markdown: raw,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        )
    }
}

// MARK: - Previews

#Preview("Section Headers") {
    VStack(alignment: .leading, spacing: 20) {
        NTMSSectionHeader(title: "Team Members")
        NTMSSectionHeader(title: "Artifacts", systemImage: "doc.text")
        NTMSSectionHeader(
            title: "Tool Configuration",
            systemImage: "wrench",
            action: {},
            actionLabel: "Edit"
        )
    }
    .padding()
    .frame(width: 400)
    .background(Colors.surfacePrimary)
}

#Preview("Empty State") {
    VStack(spacing: 24) {
        NTMSEmptyState(
            title: "No Tasks",
            message: "Create a task to get started with your team.",
            systemImage: "tray",
            action: {},
            actionLabel: "New Task"
        )
        .frame(height: 200)

        TerminalDivider()

        NTMSEmptyState(
            title: "No Results",
            message: "Try adjusting your search criteria.",
            systemImage: "magnifyingglass"
        )
        .frame(height: 160)
    }
    .frame(width: 400)
    .background(Colors.surfacePrimary)
}

#Preview("Sheet Header") {
    VStack(spacing: 20) {
        SheetHeader(
            title: "Restart Role",
            subtitle: "Software Engineer will re-execute from scratch",
            systemImage: "arrow.counterclockwise",
            tintColor: Colors.warning
        )
        SheetHeader(
            title: "New Task",
            subtitle: "Create a task for the team to execute",
            systemImage: "plus.circle",
            tintColor: Colors.success
        )
    }
    .padding()
    .frame(width: 500)
    .background(Colors.surfacePrimary)
}

#if DEBUG
// periphery:ignore - used in #Preview macros below
private struct InfoTipPreviewGallery: View {
    private static let sampleCopy =
        "Caps `read_file` responses to keep **prompt context** lean.\n\nSet to `0` for unlimited reads."

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            HStack(spacing: Spacing.xs) {
                Text("Resting row (hidden)")
                    .font(Typography.termSm)
                    .foregroundStyle(Colors.textPrimary)
                InfoTip(Self.sampleCopy)
                Spacer()
            }
            .padding(Spacing.s)
            .background(Colors.surfaceCard)
            .environment(\.infoTipContainerHovered, false)

            HStack(spacing: Spacing.xs) {
                Text("Hovered row (revealed)")
                    .font(Typography.termSm)
                    .foregroundStyle(Colors.textPrimary)
                InfoTip(Self.sampleCopy)
                Spacer()
            }
            .padding(Spacing.s)
            .background(Colors.surfaceHover)
            .environment(\.infoTipContainerHovered, true)

            HStack(spacing: Spacing.xs) {
                Text("Warning (always visible)")
                    .font(Typography.termSm)
                    .foregroundStyle(Colors.textPrimary)
                InfoTip(
                    Self.sampleCopy,
                    systemImage: "exclamationmark.triangle",
                    tint: Colors.warning,
                    alwaysVisible: true
                )
                Spacer()
            }
            .padding(Spacing.s)
            .background(Colors.surfaceCard)

            HStack(spacing: Spacing.xs) {
                Text("Open popover (clicked)")
                    .font(Typography.termSm)
                    .foregroundStyle(Colors.textPrimary)
                InfoTip(Self.sampleCopy, initialPresented: true)
                Spacer()
            }
            .padding(Spacing.s)
            .background(Colors.surfaceCard)
            .environment(\.infoTipContainerHovered, true)
        }
        .padding(Spacing.l)
        .frame(width: 360, height: 280, alignment: .topLeading)
        .background(Colors.surfacePrimary)
        .fontDesign(.monospaced)
    }
}

#Preview("InfoTip — Resting, Hovered & Open (Dark)") {
    let _ = PreviewFixtures.applyTheme(.terminal)
    InfoTipPreviewGallery()
        .preferredColorScheme(.dark)
}

#Preview("InfoTip — Resting, Hovered & Open (Blush)") {
    let _ = PreviewFixtures.applyTheme(.blush)
    InfoTipPreviewGallery()
        .preferredColorScheme(.light)
}
#endif

// MARK: - Settings Card

/// Reusable settings tiling block: a `TerminalPane` around the content with a caption footer
/// under it. Preserves horizontal `Spacing.standard` (`16pt`) padding for `MCPServersSettingsViewTests`.
struct SettingsCard<Content: View>: View {
    let header: String
    var footer: String? = nil
    /// A trailing control rendered on the pane's header line — forwarded to the
    /// slot `TerminalPane` owns. Must stay a `var` so existing memberwise call sites keep compiling.
    var headerTrailing: AnyView? = nil
    /// Optional click-only `InfoTip` copy placed beside the header title (hover-revealed on header).
    var info: String? = nil
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            TerminalPane(
                title: header,
                contentPadding: Spacing.s,
                horizontalContentPadding: Spacing.standard,
                headerTrailing: headerTrailing,
                info: info
            ) {
                VStack(alignment: .leading, spacing: Spacing.xsPlus) {
                    content()
                }
            }

            if let footer {
                Text(footer)
                    .font(Typography.caption)
                    .foregroundStyle(Colors.textSecondary)
                    .padding(.horizontal, Spacing.xs)
            }
        }
        // Subtle top margin so each floating card header groups visually with the card below.
        .padding(.top, Spacing.xs)
    }
}

// MARK: - Settings Pill Button

/// Flat square-edged action button for settings views (`CornerRadius.small`, 1pt border).
struct SettingsPillButton: View {
    let title: String
    let icon: String
    var isLoading: Bool = false
    var isDestructive: Bool = false
    let action: () -> Void

    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovered = false

    private var effectiveHovered: Bool { isEnabled && isHovered }

    var body: some View {
        Button(action: action) {
            HStack(spacing: Spacing.xs) {
                if isLoading {
                    NTMSLoader(.inline)
                } else {
                    Image(systemName: icon)
                }
                Text(title)
                    .lineLimit(1)
            }
            .font(Typography.captionSemibold)
            .foregroundStyle(
                isEnabled
                    ? (isDestructive ? Colors.error : Colors.textPrimary)
                    : Colors.textSecondary
            )
            .padding(.horizontal, Spacing.s)
            .padding(.vertical, Spacing.xs)
            .background(
                RoundedRectangle.squircle(CornerRadius.small)
                    .fill(hoverFill)
            )
            .overlay(
                RoundedRectangle.squircle(CornerRadius.small)
                    .strokeBorder(borderColor, lineWidth: Spacing.hairline)
            )
            .fixedSize(horizontal: true, vertical: false)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .trackHover($isHovered)
        .animationWithReduceMotion(Animations.quick, value: effectiveHovered)
    }

    private var hoverFill: Color {
        guard isEnabled else { return Colors.surfaceElevatedSubtle }
        if effectiveHovered {
            return isDestructive ? Colors.errorTint : Colors.surfaceHover
        }
        return Colors.surfaceElevated
    }

    private var borderColor: Color {
        guard isEnabled else {
            return isDestructive ? Colors.errorBorder.opacity(0.55) : Colors.borderSubtle.opacity(0.55)
        }
        if isDestructive { return Colors.errorBorder }
        return effectiveHovered ? Colors.borderStrong : Colors.borderSubtle
    }
}

// MARK: - Saving Indicator

/// Inline "debounced save in flight" hint — loader + "Saving...". Shared by the
/// Work Folder context card and its edit sheet so the two surfaces can't drift
/// (`private` helpers are file-scoped and couldn't be reused across them).
/// Callers gate visibility: `if isSaving { SavingIndicator() }`.
struct SavingIndicator: View {
    var body: some View {
        HStack(spacing: Spacing.xs) {
            NTMSLoader(.inline)
            Text("Saving...")
                .font(Typography.caption)
                .foregroundStyle(Colors.textSecondary)
        }
    }
}

// MARK: - Settings Stepper Control

/// Right-aligned numeric value cell + native `Stepper`. The shared atom used by
/// every settings stepper row. Renders `0` as the literal string `"Unlimited"` so
/// settings that treat zero as a sentinel get consistent presentation. The value
/// cell width comes from `SettingsLayout.stepperValueMinWidth` so callers can't
/// drift apart on column alignment.
struct SettingsStepperControl: View {
    @Binding var value: Int
    let range: ClosedRange<Int>
    var step: Int = 1
    /// Label shown when `value == 0`. Defaults to `"Unlimited"` for limit-style
    /// settings (e.g. `read_file` line cap) where zero means "no cap". Pass
    /// `nil` for count-style settings where zero is just zero.
    var zeroLabel: String? = "Unlimited"

    var body: some View {
        HStack(spacing: 4) {
            Text(displayValue)
                .monospacedDigit()
                .foregroundStyle(Colors.textSecondary)
                .frame(minWidth: SettingsLayout.stepperValueMinWidth, alignment: .trailing)
                .accessibilityHidden(true) // value is spoken by the adjustable stepper below
            TerminalStepperButtons(value: $value, range: range, step: step, valueText: displayValue)
        }
    }

    private var displayValue: String {
        if value == 0, let zeroLabel { return zeroLabel }
        return "\(value)"
    }
}

// MARK: - Settings Stepper Row

/// Icon-in-rounded-rect + title + `SettingsStepperControl`, with the same hover
/// shell as `SettingsToggleRow`. Use this in cards that mix toggle and stepper
/// settings so they share visual treatment. For LLM-style cards (no leading icon,
/// caption supported), use `LLMStepperSettingsRow` instead.
struct SettingsStepperRow: View {
    let title: String
    let icon: String
    @Binding var value: Int
    let range: ClosedRange<Int>
    var step: Int = 1
    /// Forwarded to `SettingsStepperControl`. Defaults to `"Unlimited"` for
    /// limit-style settings; pass `nil` when zero is a real count.
    var zeroLabel: String? = "Unlimited"
    /// Optional click-only `InfoTip` copy placed beside `title` (revealed on row hover).
    var info: String? = nil
    @State private var isHovered = false

    var body: some View {
        HStack(spacing: Spacing.s) {
            Image(systemName: icon)
                .font(Typography.caption)
                .foregroundStyle(Colors.textSecondary)
                .frame(width: 16)
            HStack(spacing: Spacing.xs) {
                Text(title)
                    .font(Typography.subheadline)
                    .foregroundStyle(Colors.textPrimary)
                if let info, !info.isEmpty {
                    InfoTip(info, accessibilityLabel: "About \(title)")
                }
            }
            Spacer()
            SettingsStepperControl(value: $value, range: range, step: step, zeroLabel: zeroLabel)
        }
        .padding(.vertical, Spacing.xs)
        .padding(.horizontal, Spacing.xs)
        .background(isHovered ? Colors.surfaceHover : Color.clear, ignoresSafeAreaEdges: [])
        .contentShape(Rectangle())
        .trackHover($isHovered)
        .environment(\.infoTipContainerHovered, isHovered)
        .animationWithReduceMotion(Animations.quick, value: isHovered)
    }
}

// MARK: - Settings Item Header

/// Bare icon + title + subtitle header row for settings panes.
struct SettingsItemHeader: View {
    let icon: String
    let title: String
    let subtitle: String

    var body: some View {
        HStack(spacing: Spacing.s) {
            Image(systemName: icon)
                .font(Typography.subheadline)
                .foregroundStyle(Colors.textSecondary)
                .frame(width: 20)

            VStack(alignment: .leading, spacing: Spacing.xxs) {
                Text(title)
                    .font(Typography.termSm)
                    .fontWeight(.medium)
                    .foregroundStyle(Colors.textPrimary)
                Text(subtitle)
                    .font(Typography.caption)
                    .foregroundStyle(Colors.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 0)
        }
    }
}

// MARK: - Disclosure Chevron

/// The triangle that says "this section opens" — glyph, size, colour, rotation and Reduce
/// Motion, decided once.
///
/// Five sites drew it by hand in THREE idioms: two swapped `chevron.right` for `chevron.down`
/// (a swap cannot animate, so those two snapped while the content beside them slid), two
/// rotated at `caption2.weight(.semibold)`, one rotated at plain `term2xs`. Nobody sees more
/// than one at a time, which is exactly the shape a component fixes and a review comment does
/// not (CLAUDE.md #51).
///
/// Rotation is the form kept: it is the one that animates, and the animation is what tells the
/// reader the row they clicked is the row that opened. `Animations.quick` is applied HERE rather
/// than inherited from the host's `withAnimation`, so the chevron honours Reduce Motion even at
/// a call site that forgot to — which four of the five had.
///
/// Decorative by construction: every host's button already carries the label the chevron is
/// about, so the glyph is hidden from the accessibility tree instead of reading as "chevron
/// down" after it.
struct DisclosureChevron: View {
    let isExpanded: Bool
    /// Ink. Defaults to the tertiary ramp; the composer's Thinking row tints it to the asking
    /// role at `DynamicTintOpacity.stroke`, which is a deliberate exception and not a drift.
    var color: Color = Colors.textTertiary

    var body: some View {
        Image(systemName: "chevron.right")
            .font(Typography.term2xs.weight(.semibold))
            .foregroundStyle(color)
            .rotationEffect(.degrees(isExpanded ? 90 : 0))
            .animationWithReduceMotion(Animations.quick, value: isExpanded)
            .accessibilityHidden(true)
    }
}

// MARK: - Settings Disclosure Row

/// Collapsed-by-default disclosure section for settings cards: full-width
/// tappable header row (chevron + icon + label) with content below when
/// expanded. Replaces native `DisclosureGroup`, whose macOS hit area is
/// only the disclosure triangle — here the whole label row toggles.
struct SettingsDisclosureRow<Content: View>: View {
    let title: String
    let icon: String
    @Binding var isExpanded: Bool
    @ViewBuilder let content: () -> Content

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            Button {
                withAnimation(reduceMotion ? nil : Animations.quick) { isExpanded.toggle() }
            } label: {
                HStack(spacing: Spacing.xs) {
                    DisclosureChevron(isExpanded: isExpanded)
                    Image(systemName: icon)
                        .font(Typography.caption)
                        .foregroundStyle(Colors.textSecondary)
                    Text(title)
                        .font(Typography.caption.weight(.medium))
                        .foregroundStyle(Colors.textSecondary)
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isExpanded {
                content()
            }
        }
    }
}

// MARK: - Sheet Header

/// Standardized sheet header with bare tinted glyph, title, and subtitle.
struct SheetHeader: View {
    let title: String
    var subtitle: String = ""
    let systemImage: String
    var tintColor: Color = Colors.warning
    /// Optional click-only `InfoTip` copy placed beside `title` (revealed on header hover).
    var info: String? = nil

    var body: some View {
        HStack(spacing: Spacing.s) {
            Image(systemName: systemImage)
                .font(Typography.termXl)
                .foregroundStyle(tintColor)
                .frame(width: 28, alignment: .center)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Spacing.xxs) {
                HStack(spacing: Spacing.xs) {
                    Text(title)
                        .font(Typography.termLg)
                        .foregroundStyle(Colors.textPrimary)
                    if let info, !info.isEmpty {
                        InfoTip(info, accessibilityLabel: "About \(title)")
                    }
                }
                if !subtitle.isEmpty {
                    Text(subtitle)
                        .font(Typography.subheadline)
                        .foregroundStyle(Colors.textSecondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, Spacing.s)
        .infoTipHoverScope()
    }
}

// MARK: - Terminal Flow Layout

/// Left-to-right wrapping layout aligned on each row's first text baseline.
/// Keeps fixed-size buttons/chips on one line and wraps overflowing items onto
/// subsequent lines instead of squeezing them mid-label.
struct TerminalFlowLayout: Layout {
    var spacing: CGFloat = Spacing.xs
    var lineSpacing: CGFloat = Spacing.xs

    private struct Arrangement {
        var origins: [CGPoint] = []
        var sizes: [CGSize] = []
        var size: CGSize = .zero
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(subviews, maxWidth: proposal.width ?? .infinity).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let arrangement = arrange(subviews, maxWidth: bounds.width)
        for (index, subview) in subviews.enumerated() {
            let origin = arrangement.origins[index]
            subview.place(
                at: CGPoint(x: bounds.minX + origin.x, y: bounds.minY + origin.y),
                proposal: ProposedViewSize(arrangement.sizes[index])
            )
        }
    }

    private func arrange(_ subviews: Subviews, maxWidth: CGFloat) -> Arrangement {
        var arrangement = Arrangement()
        var baselines: [CGFloat] = []
        var lineStart = 0
        var x: CGFloat = 0
        var lineTop: CGFloat = 0
        var widest: CGFloat = 0

        func closeLine(upTo end: Int) {
            guard lineStart < end else { return }
            let ascent = baselines[lineStart..<end].max() ?? 0
            var descent: CGFloat = 0
            for index in lineStart..<end {
                arrangement.origins[index].y = lineTop + ascent - baselines[index]
                descent = max(descent, arrangement.sizes[index].height - baselines[index])
            }
            lineTop += ascent + descent + lineSpacing
        }

        for (index, subview) in subviews.enumerated() {
            let ideal = subview.sizeThatFits(.unspecified)
            let proposal = ProposedViewSize(width: min(ideal.width, maxWidth), height: nil)
            let size = subview.sizeThatFits(proposal)
            if x > 0, x + size.width > maxWidth {
                closeLine(upTo: index)
                lineStart = index
                x = 0
            }
            arrangement.origins.append(CGPoint(x: x, y: 0))
            arrangement.sizes.append(size)
            baselines.append(subview.dimensions(in: proposal)[VerticalAlignment.firstTextBaseline])
            widest = max(widest, x + size.width)
            x += size.width + spacing
        }
        closeLine(upTo: subviews.count)
        arrangement.size = CGSize(width: widest, height: subviews.isEmpty ? 0 : lineTop - lineSpacing)
        return arrangement
    }
}

