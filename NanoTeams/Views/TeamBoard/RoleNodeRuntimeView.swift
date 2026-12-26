import SwiftUI

// MARK: - Role Node Runtime View

/// A flat Phosphor Tiling role node in the runtime graph showing role icon, name, and execution status.
struct RoleNodeRuntimeView: View {
    let roleID: String
    let roleName: String
    let roleIcon: String
    let status: RoleExecutionStatus
    let isSelected: Bool
    let position: CGPoint
    let onSelect: () -> Void
    var onRestart: (() -> Void)? = nil
    var onFinish: (() -> Void)? = nil
    var onCorrect: (() -> Void)? = nil
    var isPaused: Bool = false
    var isEngineRunning: Bool = true
    var isInMeeting: Bool = false
    /// Ready to run, but waiting for a concurrency slot (`RoleConcurrencyMode.single`).
    var isQueued: Bool = false
    var isReviewNode: Bool = false
    var roleTintColor: Color = Colors.neutral

    @State private var isHovered = false
    @Environment(\.windowResizeMonitor) private var resizeMonitor
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var canRestart: Bool { onRestart != nil && status.canRestart }
    private var canCorrect: Bool {
        guard onCorrect != nil, isPaused else { return false }
        switch status {
        case .idle, .ready, .working, .revisionRequested:
            return true
        case .needsAcceptance, .accepted, .done, .failed, .skipped:
            return false
        }
    }

    private static let nodeMaxWidth: CGFloat = GraphTokens.nodeMaxWidth

    private var statusDisplayName: String {
        if isReviewNode { return "Review" }
        if isQueued { return "Queued" }
        return status.displayName(isInMeeting: isInMeeting, isPaused: isPaused)
    }
    private var statusDisplayColor: Color {
        if isReviewNode { return Colors.purple }
        if isQueued { return Colors.neutral }
        return status.displayColor(isInMeeting: isInMeeting, isPaused: isPaused)
    }

    private func effectiveBorderColor(for style: RoleNodeStyle) -> Color {
        if isSelected { return Colors.accent }
        if status == .idle { return Colors.borderSubtle }
        return style.borderColor
    }

    private var cardFill: Color {
        if isSelected { return Colors.accentTint }
        if isHovered { return Colors.surfaceHover }
        return Colors.surfaceCard
    }

    private var stateAnimation: Animation? {
        if resizeMonitor.isResizing { return nil }
        if reduceMotion { return Animations.reducedMotion }
        return Animations.quick
    }

    var body: some View {
        let style = nodeStyle
        let effectiveBorderColor = effectiveBorderColor(for: style)
        let effectiveBorderWidth: CGFloat = isSelected ? 2 : max(Spacing.hairline, style.borderWidth)

        Button(action: onSelect) {
            VStack(alignment: .leading, spacing: Spacing.xs) {
                HStack(alignment: .top, spacing: Spacing.xs) {
                    Image(systemName: roleIcon)
                        .font(Typography.termSm.weight(.semibold))
                        .foregroundStyle(roleTintColor)
                        .frame(width: 16, height: 16)
                        .fixedSize()

                    Text(roleName)
                        .font(Typography.termXs.weight(.semibold))
                        .foregroundStyle(Colors.textPrimary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)

                    Spacer(minLength: 0)
                }

                HStack(spacing: Spacing.xs) {
                    StatusGlyph(
                        glyph: isQueued
                            ? TerminalGlyph.queued
                            : status.glyph(isInMeeting: isInMeeting, isPaused: isPaused),
                        color: statusDisplayColor,
                        animatesWork: isEngineRunning && !isPaused && !isInMeeting && !isQueued
                            && status == .working,
                        font: Typography.term2xs
                    )
                    Text(statusDisplayName.uppercased())
                        .font(Typography.term2xs.weight(.medium))
                        .tracking(Typography.labelTracking)
                        .lineLimit(1)
                        .foregroundStyle(statusDisplayColor)
                }
            }
            .padding(.horizontal, Spacing.small)
            .padding(.vertical, Spacing.xsPlus)
            .frame(minWidth: 108, maxWidth: Self.nodeMaxWidth, minHeight: 54, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .background {
                ZStack {
                    Rectangle()
                        .fill(cardFill)
                    Rectangle()
                        .strokeBorder(effectiveBorderColor, lineWidth: effectiveBorderWidth)
                }
            }
            .opacity(style.opacity)
        }
        .buttonStyle(.plain)
        .trackHover($isHovered)
        .position(position)
        .contextMenu {
            Button {
                onSelect()
            } label: {
                Label("View Details", systemImage: "info.circle")
            }

            if canCorrect {
                Divider()

                Button {
                    onCorrect?()
                } label: {
                    Label("Correct Role…", systemImage: "arrow.uturn.backward.circle")
                }
            }

            if canRestart {
                if !canCorrect { Divider() }

                Button {
                    onRestart?()
                } label: {
                    Label("Restart Role", systemImage: "arrow.counterclockwise.circle")
                }
            }

            if onFinish != nil {
                Button {
                    onFinish?()
                } label: {
                    Label("Finish Role", systemImage: "checkmark.circle")
                }
            }

            Divider()

            Button {
                let info = "\(roleName) (\(roleID))\nStatus: \(status.displayName)"
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(info, forType: .string)
            } label: {
                Label("Copy Role Info", systemImage: "doc.on.doc")
            }
        }
        .accessibilityLabel("\(roleName), \(statusDisplayName)")
        .accessibilityHint("Tap to view role details. Right-click for more actions.")
        .animation(stateAnimation, value: isSelected)
        .animation(stateAnimation, value: isHovered)
    }

    // MARK: - Node Style

    private var nodeStyle: RoleNodeStyle {
        var style = status.nodeStyle

        if isReviewNode {
            return RoleNodeStyle(
                borderColor: Colors.purple,
                borderWidth: 2,
                backgroundColor: Colors.purpleTint,
                opacity: 1.0
            )
        }

        if isPaused && status == .working {
            style = RoleNodeStyle(
                borderColor: Colors.warning,
                borderWidth: style.borderWidth,
                backgroundColor: Colors.warningTint,
                opacity: 1.0
            )
        }

        if isSelected {
            return RoleNodeStyle(
                borderColor: Colors.accent,
                borderWidth: 2,
                backgroundColor: style.backgroundColor,
                opacity: 1.0
            )
        }

        return style
    }
}

// MARK: - Preview

#Preview("Core States") {
    ZStack {
        RoleNodeRuntimeView(
            roleID: "swe", roleName: "Software Engineer", roleIcon: "laptopcomputer",
            status: .working, isSelected: false, position: CGPoint(x: 100, y: 80),
            onSelect: {}
        )
        RoleNodeRuntimeView(
            roleID: "pm", roleName: "Product Manager", roleIcon: "chart.bar.doc.horizontal",
            status: .done, isSelected: true, position: CGPoint(x: 260, y: 80),
            onSelect: {}
        )
        RoleNodeRuntimeView(
            roleID: "cr", roleName: "Code Reviewer", roleIcon: "magnifyingglass",
            status: .idle, isSelected: false, position: CGPoint(x: 100, y: 200),
            onSelect: {}
        )
        RoleNodeRuntimeView(
            roleID: "tl", roleName: "Tech Lead", roleIcon: "wrench.and.screwdriver",
            status: .needsAcceptance, isSelected: false, position: CGPoint(x: 260, y: 200),
            onSelect: {}, isInMeeting: true
        )
    }
    .frame(width: 380, height: 300)
    .background(Colors.surfacePrimary)
}

#Preview("Paused · Failed · Skipped") {
    ZStack {
        RoleNodeRuntimeView(
            roleID: "swe", roleName: "Software Engineer", roleIcon: "laptopcomputer",
            status: .working, isSelected: false, position: CGPoint(x: 100, y: 80),
            onSelect: {}, isPaused: true
        )
        RoleNodeRuntimeView(
            roleID: "pm", roleName: "Product Manager", roleIcon: "chart.bar.doc.horizontal",
            status: .failed, isSelected: false, position: CGPoint(x: 260, y: 80),
            onSelect: {}
        )
        RoleNodeRuntimeView(
            roleID: "cr", roleName: "Code Reviewer", roleIcon: "magnifyingglass",
            status: .skipped, isSelected: false, position: CGPoint(x: 100, y: 200),
            onSelect: {}
        )
        RoleNodeRuntimeView(
            roleID: "tpm", roleName: "TPM", roleIcon: "list.clipboard",
            status: .revisionRequested, isSelected: false, position: CGPoint(x: 260, y: 200),
            onSelect: {}
        )
    }
    .frame(width: 380, height: 300)
    .background(Colors.surfacePrimary)
}

#Preview("Review · Ready") {
    ZStack {
        RoleNodeRuntimeView(
            roleID: "sre", roleName: "SRE", roleIcon: "server.rack",
            status: .working, isSelected: false, position: CGPoint(x: 100, y: 80),
            onSelect: {}
        )
        RoleNodeRuntimeView(
            roleID: "sup", roleName: "Supervisor", roleIcon: "person.circle",
            status: .needsAcceptance, isSelected: false, position: CGPoint(x: 260, y: 80),
            onSelect: {}, isReviewNode: true
        )
        RoleNodeRuntimeView(
            roleID: "tl", roleName: "Tech Lead", roleIcon: "wrench.and.screwdriver",
            status: .ready, isSelected: false, position: CGPoint(x: 100, y: 200),
            onSelect: {}, isQueued: true
        )
        RoleNodeRuntimeView(
            roleID: "uxd", roleName: "UX Designer", roleIcon: "paintbrush",
            status: .accepted, isSelected: false, position: CGPoint(x: 260, y: 200),
            onSelect: {}
        )
    }
    .frame(width: 380, height: 300)
    .background(Colors.surfacePrimary)
}
