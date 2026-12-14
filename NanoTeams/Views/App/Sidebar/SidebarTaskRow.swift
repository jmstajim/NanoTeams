import SwiftUI

/// Flat task ledger row: `StatusGlyph` carries status, `2pt` accent bar marks selection,
/// non-done rows show up to 2 title lines + a compact metadata micro-line derived strictly
/// from `SidebarTaskItem`; completed rows stay strictly 1 dimmed line.
struct SidebarTaskRow: View {
    let task: SidebarTaskItem
    /// The row's live stamp, read by the caller from `TaskFactsProjection.updatedAtByTaskID`
    /// rather than carried inside `task` — a cached item must not freeze "just now".
    let updatedAt: Date
    var isSelected: Bool = false

    @State private var isHovered = false

    /// The External Agents symbol: "this came in through External Agents".
    static let externalAgentSymbol = HostedMCPConstants.symbolName

    /// Matches the 16pt icon slot on `watchtower`, `autovisor`, and the work-folder card
    /// so every leading title in the sidebar rail shares one vertical axis.
    private static let leadingSlotWidth: CGFloat = 16

    private var isDone: Bool { task.status == .done }

    private var rowBackground: Color {
        if isSelected { return Colors.accentTint }
        if isHovered { return Colors.surfaceHover }
        return .clear
    }

    private var statusColor: Color {
        if task.hasUnreadInput { return Colors.info }
        return task.status.tintColor(isChatMode: task.isChatMode)
    }

    private var statusLabel: String { task.status.displayLabel(isChatMode: task.isChatMode) }
    private var statusGlyph: String { task.status.glyph(isChatMode: task.isChatMode) }

    private var animatesWork: Bool {
        (task.isEngineRunning || task.isInitializing) && !task.hasUnreadInput
    }

    @ViewBuilder
    private var statusIconView: some View {
        // Rotating stick via `MonoCell` when live (kept monochrome even when the user opts
        // into glitch bursts in Settings); static terminal glyph otherwise.
        if animatesWork {
            NTMSLoader(font: Typography.termSm, color: statusColor, allowGlitch: false)
        } else {
            StatusGlyph(
                glyph: statusGlyph,
                color: statusColor,
                animatesWork: false,
                font: Typography.termSm
            )
        }
    }

    private var timestampView: some View {
        Text(updatedAt.relativeTimestamp)
            .font(Typography.termXs)
            .foregroundStyle(Colors.textSecondary)
            .monospacedDigit()
            .lineLimit(1)
            .fixedSize()
    }

    @ViewBuilder
    private var doneInlineMarks: some View {
        if task.isRecurring {
            Image(systemName: "repeat")
                .font(Typography.termXs)
                .foregroundStyle(Colors.textSecondary)
                .accessibilityLabel("Recurring")
        }
        // An origin MARK: stays strictly inline so a completed agent task never grows the row.
        if let agentLabel = task.externalAgentLabel {
            Image(systemName: Self.externalAgentSymbol)
                .font(Typography.termXs)
                .foregroundStyle(Colors.textSecondary)
                .help("Created by \(agentLabel)")
                .accessibilityLabel("Created by \(agentLabel)")
        }
    }

    private var activeMetadataLine: some View {
        HStack(spacing: Spacing.xs) {
            if task.hasUnreadInput {
                Circle()
                    .fill(Colors.info)
                    .frame(width: 5, height: 5)
                    .accessibilityLabel("Unread input")
            }

            Text(statusLabel)
                .font(Typography.termXs)
                .foregroundStyle(Colors.textSecondary)
                .lineLimit(1)
                .truncationMode(.tail)

            if task.isRecurring {
                metaDot
                Image(systemName: "repeat")
                    .font(Typography.termXs)
                    .foregroundStyle(Colors.textSecondary)
                    .accessibilityLabel("Recurring")
            }

            if task.hasPendingBashApproval {
                metaDot
                HStack(spacing: Spacing.xxs) {
                    Image(systemName: "terminal")
                        .font(Typography.termXs)
                    Text("Approve")
                        .font(Typography.termXs.weight(.medium))
                        .lineLimit(1)
                        .fixedSize()
                }
                .foregroundStyle(Colors.warning)
                .layoutPriority(1)
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Awaiting command approval")
            }

            // Same glyph, colour, and threshold as the composer's `N WAITING` badge.
            if let waitingQuestionCount = task.waitingQuestionCount {
                metaDot
                Text("\(TerminalGlyph.review) \(waitingQuestionCount) waiting")
                    .font(Typography.termXs.weight(.medium))
                    .foregroundStyle(Colors.warning)
                    .monospacedDigit()
                    .lineLimit(1)
                    .fixedSize()
                    .layoutPriority(1)
                    .accessibilityLabel("\(waitingQuestionCount) questions waiting")
            }

            if let agentLabel = task.externalAgentLabel {
                metaDot
                HStack(spacing: Spacing.xxs) {
                    Image(systemName: Self.externalAgentSymbol)
                        .font(Typography.termXs)
                    Text(agentLabel)
                        .font(Typography.termXs)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .foregroundStyle(Colors.textSecondary)
                .help("Created by \(agentLabel)")
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Created by \(agentLabel)")
            }
        }
    }

    private var metaDot: some View {
        Text("·")
            .font(Typography.termXs)
            .foregroundStyle(Colors.textSecondary)
            .lineLimit(1)
            .fixedSize()
            .accessibilityHidden(true)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xxs) {
            HStack(alignment: isDone ? .center : .firstTextBaseline, spacing: Spacing.xsPlus) {
                statusIconView
                    .frame(width: Self.leadingSlotWidth, alignment: .center)

                Text(task.title)
                    // Fixed weight across active / inactive so the row
                    // height + glyph metrics don't reflow on selection —
                    // DS signals active state through the row fill + 2pt accent bar.
                    .font(Typography.termRow)
                    .foregroundStyle(isDone ? Colors.textSecondary : Colors.textPrimary)
                    .lineLimit(isDone ? 1 : 2)
                    .truncationMode(.tail)
                    .fixedSize(horizontal: false, vertical: true)
                    .help("\(task.title) — \(statusLabel)")

                Spacer(minLength: Spacing.xs)

                if isDone {
                    doneInlineMarks
                }

                timestampView
            }

            if !isDone {
                activeMetadataLine
                    .padding(.leading, Self.leadingSlotWidth + Spacing.xsPlus)
            }
        }
        .padding(.vertical, Spacing.xsPlus)
        .padding(.horizontal, Spacing.s)
        // Flat DS row — 2pt leading accent bar only on selection; StatusGlyph carries status.
        .background(rowBackground, ignoresSafeAreaEdges: [])
        .overlay(alignment: .leading) {
            Rectangle()
                .fill(isSelected ? Colors.accent : Color.clear)
                .frame(width: 2)
        }
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .accessibilityValue(statusLabel)
    }
}

// MARK: - Relative Timestamp

private extension Date {
    var relativeTimestamp: String {
        let interval = -timeIntervalSinceNow
        switch interval {
        case ..<60:          return "now"
        case ..<3600:        return "\(Int(interval / 60))m"
        case ..<86400:       return "\(Int(interval / 3600))h"
        case ..<604800:      return "\(Int(interval / 86400))d"
        default:
            let formatter = DateFormatter()
            formatter.dateStyle = .short
            formatter.timeStyle = .none
            return formatter.string(from: self)
        }
    }
}

// MARK: - Previews

#Preview("Task Row — All States") {
    VStack(alignment: .leading, spacing: 0) {
        SidebarTaskRow(
            task: SidebarTaskItem(id: 0, title: "Implement sorting algorithms", status: .running, isEngineRunning: true),
            updatedAt: Date()
        )
        SidebarTaskRow(
            task: SidebarTaskItem(id: 0, title: "Refactor auth module", status: .running, isEngineRunning: true),
            updatedAt: Date()
        )
        SidebarTaskRow(
            task: SidebarTaskItem(id: 0, title: "Add dark mode support", status: .paused),
            updatedAt: Date()
        )
        SidebarTaskRow(
            task: SidebarTaskItem(id: 0, title: "Database migration", status: .waiting),
            updatedAt: Date()
        )
        SidebarTaskRow(
            task: SidebarTaskItem(id: 0, title: "Design API endpoints", status: .needsSupervisorInput),
            updatedAt: Date()
        )
        SidebarTaskRow(
            task: SidebarTaskItem(
                id: 0, title: "Three roles waiting", status: .running,
                isEngineRunning: true, waitingQuestionCount: 3),
            updatedAt: Date()
        )
        SidebarTaskRow(
            task: SidebarTaskItem(id: 0, title: "Build notification system", status: .needsSupervisorAcceptance),
            updatedAt: Date()
        )
        SidebarTaskRow(
            task: SidebarTaskItem(
                id: 0, title: "linecount.py", status: .done,
                origin: .externalAgent(AgentIdentity(label: "Claude Code live"))),
            updatedAt: Date()
        )
        SidebarTaskRow(
            task: SidebarTaskItem(id: 0, title: "Fix login bug", status: .done),
            updatedAt: Date()
        )
        SidebarTaskRow(
            task: SidebarTaskItem(id: 0, title: "Deploy to production", status: .failed),
            updatedAt: Date()
        )
    }
    .padding(.horizontal, Spacing.s)
    .padding(.vertical, Spacing.xs)
    .frame(width: WindowLayout.sidebarIdealWidth)
    .background(Colors.surfaceBackground)
}

#Preview("Task Row — Selected vs Normal") {
    VStack(alignment: .leading, spacing: Spacing.xxs) {
        SidebarTaskRow(
            task: SidebarTaskItem(id: 0, title: "Selected task (active)", status: .running, isEngineRunning: true),
            updatedAt: Date(),
            isSelected: true
        )
        SidebarTaskRow(
            task: SidebarTaskItem(id: 0, title: "Selected task (not active)", status: .paused),
            updatedAt: Date(),
            isSelected: true
        )
        SidebarTaskRow(
            task: SidebarTaskItem(id: 0, title: "Normal task", status: .running, isEngineRunning: true),
            updatedAt: Date(),
            isSelected: false
        )
        SidebarTaskRow(
            task: SidebarTaskItem(id: 0, title: "Normal task (active)", status: .done),
            updatedAt: Date(),
            isSelected: false
        )
    }
    .padding(.horizontal, Spacing.s)
    .padding(.vertical, Spacing.xs)
    .frame(width: WindowLayout.sidebarIdealWidth)
    .background(Colors.surfaceBackground)
}

#Preview("Task Row — Long Title") {
    VStack(alignment: .leading, spacing: 0) {
        SidebarTaskRow(
            task: SidebarTaskItem(
                id: 0,
                title: "Implement comprehensive user authentication system with OAuth2 and JWT token refresh",
                status: .running,
                isEngineRunning: true
            ),
            updatedAt: Date(),
            isSelected: true
        )
        SidebarTaskRow(
            task: SidebarTaskItem(
                id: 0,
                title: "A",
                status: .done
            ),
            updatedAt: Date()
        )
    }
    .padding(.horizontal, Spacing.s)
    .padding(.vertical, Spacing.xs)
    .frame(width: WindowLayout.sidebarIdealWidth)
    .background(Colors.surfaceBackground)
}

#Preview("Task Row — Time Variations") {
    VStack(alignment: .leading, spacing: 0) {
        SidebarTaskRow(
            task: SidebarTaskItem(id: 0, title: "Just created", status: .running, isEngineRunning: true),
            updatedAt: Date()
        )
        SidebarTaskRow(
            task: SidebarTaskItem(id: 0, title: "Updated 15 min ago", status: .paused),
            updatedAt: Date(timeIntervalSinceNow: -900)
        )
        SidebarTaskRow(
            task: SidebarTaskItem(id: 0, title: "Updated 3 hours ago", status: .waiting),
            updatedAt: Date(timeIntervalSinceNow: -10800)
        )
        SidebarTaskRow(
            task: SidebarTaskItem(id: 0, title: "Updated 2 days ago", status: .done),
            updatedAt: Date(timeIntervalSinceNow: -172800)
        )
        SidebarTaskRow(
            task: SidebarTaskItem(id: 0, title: "Updated 2 weeks ago", status: .done),
            updatedAt: Date(timeIntervalSinceNow: -1_209_600)
        )
    }
    .padding(.horizontal, Spacing.s)
    .padding(.vertical, Spacing.xs)
    .frame(width: WindowLayout.sidebarIdealWidth)
    .background(Colors.surfaceBackground)
}
