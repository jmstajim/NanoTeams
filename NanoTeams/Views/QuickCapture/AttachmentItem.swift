import SwiftUI

// MARK: - Clip Cell Presentation

/// Pure resolver deciding how a `clippedTexts` entry renders. A single branch
/// point shared by every clip cell (`MessageComposer.clipCell`,
/// `ReadOnlyAttachmentGrid.ClipCell`, `ClipPopoverContent`) so skill vs
/// source-enriched vs plain clips look consistent everywhere. `SkillClip`
/// is tried first (distinct sentinel prefix), then `SourceContext`.
nonisolated enum ClipCellPresentation {
    enum Kind: Equatable {
        case skill(SkillClip)
        case sourced(source: String, body: String)
        case plain(String)
    }

    static func resolve(_ text: String) -> Kind {
        if let skill = SkillClip.parse(text) { return .skill(skill) }
        if let parsed = SourceContext.parse(text) { return .sourced(source: parsed.source, body: parsed.body) }
        return .plain(text)
    }
}

// MARK: - Clip Popover Content

/// Shared popover for displaying a clipped text / skill with its header.
struct ClipPopoverContent: View {
    let text: String
    @State private var contentHeight: CGFloat? = nil

    private static let maxHeight: CGFloat = 200

    private var estimatedInitialHeight: CGFloat {
        let sample = text.prefix(512)
        let approxLines = max(1, sample.split(separator: "\n", omittingEmptySubsequences: false).reduce(0) { total, line in
            total + max(1, (line.count + 31) / 32)
        })
        return min(max(CGFloat(approxLines) * 18 + Spacing.medium * 2 + 24, 48), Self.maxHeight)
    }

    var body: some View {
        let targetHeight = contentHeight ?? estimatedInitialHeight
        ScrollView {
            VStack(alignment: .leading, spacing: Spacing.xs) {
                switch ClipCellPresentation.resolve(text) {
                case .skill(let skill):
                    HStack(spacing: Spacing.xs) {
                        Label("/\(skill.name)", systemImage: "terminal")
                            .font(Typography.caption)
                            .foregroundStyle(Colors.accent)
                            .lineLimit(1)
                        if let origin = skill.origin {
                            TerminalStatusBadge(
                                glyph: TerminalGlyph.prompt,
                                label: origin.badgeLabel,
                                color: origin == .project ? Colors.accent : Colors.info,
                                bordered: false
                            )
                        }
                    }
                    if let agent = skill.agentLabel {
                        Text(agent)
                            .font(Typography.caption2)
                            .lineLimit(1)
                            .foregroundStyle(Colors.textSecondary)
                    }
                    Text(skill.body)
                        .font(Typography.termBase)
                        .foregroundStyle(Colors.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                case .sourced(let source, let body):
                    Label(source, systemImage: "doc.text")
                        .font(Typography.caption)
                        .foregroundStyle(Colors.accent)
                        .lineLimit(2)
                    Text(body)
                        .font(Typography.termBase)
                        .foregroundStyle(Colors.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                case .plain(let body):
                    Text(body)
                        .font(Typography.termBase)
                        .foregroundStyle(Colors.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
            }
            .padding(Spacing.medium)
            .frame(width: 280, alignment: .leading)
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.height
            } action: { newHeight in
                guard newHeight.isFinite, newHeight > 0 else { return }
                if abs(newHeight - (contentHeight ?? 0)) > 1 { contentHeight = newHeight }
            }
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(height: min(max(targetHeight, 40), Self.maxHeight))
        .fontDesign(.monospaced)
    }
}

// MARK: - Remove Badge Button

/// Shared dismiss badge for attachment/clip cells. Neutral `surfaceElevated`
/// `14×14pt` square centered inside an `18×18pt` hit target so per-tile remove
/// buttons never compete visually with the single accent Send CTA; shifts to
/// `errorTint` / `error` on hover to signal single-item removal.
struct RemoveBadgeButton: View {
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .font(Typography.term2xs.weight(.semibold))
                .foregroundStyle(isHovered ? Colors.error : Colors.textSecondary)
                .frame(width: 14, height: 14)
                .background(isHovered ? Colors.errorTint : Color.clear, ignoresSafeAreaEdges: [])
                .background(Colors.surfaceElevated, ignoresSafeAreaEdges: [])
                .overlay(
                    Rectangle()
                        .strokeBorder(
                            isHovered ? Colors.errorBorder : Colors.borderStrong,
                            lineWidth: Spacing.hairline
                        )
                )
                .frame(width: 18, height: 18)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .offset(x: 6, y: -6)
        .accessibilityLabel("Remove attachment")
    }
}
