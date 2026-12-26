import SwiftUI

// MARK: - TilingPaneBar

/// Compact 28pt flat Phosphor Tiling pane header bar with 1pt bottom hairline.
// periphery:ignore - used in #Preview macro below
struct TilingPaneBar<Trailing: View>: View {
    let title: String
    var subtitle: String? = nil
    @ViewBuilder var trailing: () -> Trailing

    init(
        title: String,
        subtitle: String? = nil,
        @ViewBuilder trailing: @escaping () -> Trailing = { EmptyView() }
    ) {
        self.title = title
        self.subtitle = subtitle
        self.trailing = trailing
    }

    var body: some View {
        HStack(spacing: Spacing.small) {
            Text(title.uppercased())
                .font(Typography.termXs)
                .fontWeight(.semibold)
                .tracking(Typography.labelTracking)
                .foregroundStyle(Colors.textSecondary)
                .lineLimit(1)
                .accessibilityLabel(title)
                .accessibilityAddTraits(.isHeader)

            if let subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(Typography.termXs)
                    .foregroundStyle(Colors.textSecondary)
                    .lineLimit(1)
                    .monospacedDigit()
            }

            Spacer(minLength: Spacing.xs)

            trailing()
        }
        .padding(.horizontal, Spacing.medium)
        .frame(height: Spacing.paneHeaderHeight)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Colors.surfaceCard)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Colors.borderSubtle)
                .frame(height: Spacing.hairline)
        }
    }
}

// MARK: - TerminalPane

/// Flat Phosphor Tiling pane — floating uppercase eyebrow header above a `surfaceCard`
/// box with softened 1pt hairline border (`0pt` corners, zero drop shadow).
struct TerminalPane<Content: View>: View {
    var title: String?
    /// Tint the header strip with the accent.
    var titleAccent: Bool = false
    /// Emphasize perimeter border when focused.
    var isFocused: Bool = false
    /// A trailing control rendered on the header line (e.g. a Badge / count / action).
    var headerTrailing: AnyView?
    /// Optional click-only `InfoTip` copy placed beside the header title (revealed on header hover).
    var info: String? = nil
    /// Fill — defaults to the card surface; pass `.clear` for a border-only frame.
    var fill: Color = Colors.surfaceCard
    var contentPadding: CGFloat = Spacing.medium
    var horizontalContentPadding: CGFloat? = nil
    @ViewBuilder var content: () -> Content

    init(
        title: String? = nil,
        titleAccent: Bool = false,
        isFocused: Bool = false,
        fill: Color = Colors.surfaceCard,
        contentPadding: CGFloat = Spacing.medium,
        horizontalContentPadding: CGFloat? = nil,
        headerTrailing: AnyView? = nil,
        info: String? = nil,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.title = title
        self.titleAccent = titleAccent
        self.isFocused = isFocused
        self.fill = fill
        self.contentPadding = contentPadding
        self.horizontalContentPadding = horizontalContentPadding
        self.headerTrailing = headerTrailing
        self.info = info
        self.content = content
    }

    /// Preserved layout metric helper (`TerminalPaneTitleInsetTests`).
    nonisolated static func trailingOverhang(titleHeight: CGFloat, trailingHeight: CGFloat) -> CGFloat {
        max(0, trailingHeight - titleHeight) / 2
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            if let title {
                HStack(spacing: Spacing.small) {
                    HStack(spacing: Spacing.xs) {
                        Text(title.uppercased())
                            .font(Typography.termXs)
                            .fontWeight(.semibold)
                            .tracking(Typography.labelTracking)
                            .foregroundStyle(titleAccent ? Colors.accent : Colors.textSecondary)
                            .lineLimit(1)
                            .accessibilityLabel(title)
                            .accessibilityAddTraits(.isHeader)

                        if let info, !info.isEmpty {
                            InfoTip(info, accessibilityLabel: "About \(title)")
                        }
                    }

                    Spacer(minLength: Spacing.xs)

                    if let headerTrailing {
                        headerTrailing
                    }
                }
                .padding(.horizontal, Spacing.xxs)
                .frame(maxWidth: .infinity, alignment: .leading)
                // Scoped strictly to the floating header row so `NSScrollView` editors inside
                // `content()` never re-render when the cursor hovers over a card header.
                .infoTipHoverScope()
            }

            content()
                .padding(.horizontal, horizontalContentPadding ?? contentPadding)
                .padding(.vertical, contentPadding)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(fill)
                .overlay(
                    Rectangle()
                        .strokeBorder(
                            isFocused ? Colors.borderStrong : Colors.borderSubtle.opacity(0.55),
                            lineWidth: Spacing.hairline
                        )
                )
        }
    }
}

// MARK: - Dot-grid canvas background

/// The dot-grid graph canvas surface. Intentionally faint — depth comes from
/// the node borders, not the grid. Tune `dotColor` to taste; the design ships
/// it nearly invisible.
struct DotGridBackground: View {
    var spacing: CGFloat = 18
    var dotColor: Color = Colors.borderSubtle
    var dotRadius: CGFloat = 0.7

    var body: some View {
        Canvas { ctx, size in
            let d = dotRadius * 2
            var y: CGFloat = spacing
            while y < size.height {
                var x: CGFloat = spacing
                while x < size.width {
                    let rect = CGRect(x: x - dotRadius, y: y - dotRadius, width: d, height: d)
                    ctx.fill(Path(ellipseIn: rect), with: .color(dotColor))
                    x += spacing
                }
                y += spacing
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

// MARK: - TerminalDivider

/// A 1px hairline rule — the DS replacement for native `Divider()`.
struct TerminalDivider: View {
    enum Axis { case horizontal, vertical }
    var axis: Axis = .horizontal
    var strong: Bool = false
    var verticalPadding: CGFloat = 0

    var body: some View {
        Rectangle()
            .fill(strong ? Colors.borderStrong : Colors.borderSubtle.opacity(0.55))
            .frame(
                width: axis == .vertical ? Spacing.hairline : nil,
                height: axis == .horizontal ? Spacing.hairline : nil
            )
            .padding(.vertical, verticalPadding)
            .accessibilityHidden(true)
    }
}

#Preview("TerminalPane") {
    VStack(spacing: Spacing.large) {
        TilingPaneBar(title: "Watchtower", subtitle: "2 needs you") {
            Text("23:42")
                .font(Typography.termXs)
                .foregroundStyle(Colors.textSecondary)
                .monospacedDigit()
        }
        TerminalPane(title: "Activity feed", headerTrailing: AnyView(
            Text("RUN #4").font(Typography.termXs).foregroundStyle(Colors.textSecondary).monospacedDigit()
        )) {
            VStack(alignment: .leading, spacing: Spacing.small) {
                Text("read_file Calculator.swift → ok").font(Typography.termSm)
                Text("engineer is working…").font(Typography.termSm).foregroundStyle(Colors.accent)
            }
        }
        TerminalPane(title: "Team", titleAccent: true) {
            Text("Engineering · 4 members").font(Typography.termBase)
        }
    }
    .padding(Spacing.xl)
    .frame(width: 420)
    .background(Colors.surfacePrimary)
    .fontDesign(.monospaced)
}
