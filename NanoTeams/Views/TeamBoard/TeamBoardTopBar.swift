import SwiftUI

// MARK: - Team Board Top Bar

/// Compact 38pt Phosphor Tiling header bar for the Team Board:
/// status glyph + `<title>` + `<team>` subtitle on the left,
/// run control + toolbar actions on the right.
struct TeamBoardTopBar<Actions: View>: View {
    let taskTitle: String
    let teamName: String
    let engineState: TeamEngineState?
    let isHistoricalRun: Bool
    var isChatMode: Bool = false
    /// A run start is claimed but has not reached `engine.start()` yet — the navbar
    /// offers `pause` instead of a `start` that would be refused. Defaulted so the
    /// previews and any future host that has no access to the fact keep compiling into
    /// the pre-2026-08-27 behaviour rather than silently claiming "not initializing".
    var isInitializingRun: Bool = false
    let onPause: () -> Void
    let onResume: () -> Void
    let onStart: () -> Void
    @ViewBuilder let actions: Actions

    @State private var barWidth: CGFloat? = nil

    /// Below this width (e.g. 240pt detail beside a 200pt sidebar at `WindowLayout.mainMinWidth`),
    /// tighten spacing/padding and switch the run control to `.compact` so the task title stays
    /// visible and a 4-icon action cluster never clips.
    nonisolated static var compactBreakpoint: CGFloat { 340 }

    nonisolated static func isCompact(forWidth width: CGFloat?) -> Bool {
        guard let width, width.isFinite else { return false }
        return width < compactBreakpoint
    }

    var body: some View {
        let display = TeamEngineState.display(for: engineState, isChatMode: isChatMode)
        let compact = Self.isCompact(forWidth: barWidth)
        HStack(alignment: .center, spacing: compact ? Spacing.xs : Spacing.small) {
            StatusGlyph(
                glyph: display.glyph,
                color: display.color,
                animatesWork: engineState == .running,
                font: Typography.termSm
            )
            .help(display.label)

            titleRow
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

            playPauseControl(compact: compact)
                .layoutPriority(1)
            NavbarActionsCluster { actions }
                .layoutPriority(1)
        }
        .padding(.horizontal, compact ? Spacing.small : Spacing.medium)
        .frame(height: 38)
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .clipped()
        .background(Colors.surfacePrimary)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Colors.borderSubtle.opacity(0.55))
                .frame(height: Spacing.hairline)
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { newWidth in
            guard newWidth.isFinite, newWidth > 0 else { return }
            if abs((barWidth ?? 0) - newWidth) > 0.5 {
                barWidth = newWidth
            }
        }
    }

    // MARK: - Title row

    private var titleRow: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(taskTitle)
                .font(Typography.termMd.weight(.semibold))
                .foregroundStyle(Colors.textPrimary)
                .lineLimit(1)
                .truncationMode(.tail)

            if !subtitle.isEmpty {
                Text(subtitle)
                    .font(Typography.termXs)
                    .foregroundStyle(Colors.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
        .help(subtitle.isEmpty ? taskTitle : "\(taskTitle) — \(subtitle)")
        .accessibilityElement(children: .combine)
    }

    private var subtitle: String {
        let trimmedTeam = teamName.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedTitle = taskTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmedTeam.caseInsensitiveCompare(trimmedTitle) == .orderedSame ? "" : trimmedTeam
    }

    // MARK: - Pause / Resume control

    @ViewBuilder
    private func playPauseControl(compact: Bool) -> some View {
        let buttonSize: TerminalButtonStyle.Size = compact ? .compact : .regular
        switch TeamBoardRunControl.select(
            engineState: engineState,
            isHistoricalRun: isHistoricalRun,
            isInitializingRun: isInitializingRun
        ) {
        case .pause:
            Button("pause", action: onPause)
                .buttonStyle(TerminalButtonStyle(variant: .secondary, size: buttonSize))
                .fixedSize()
                .accessibilityLabel("Pause Run")
        case .resume:
            Button("resume", action: onResume)
                .buttonStyle(TerminalButtonStyle(variant: .secondary, size: buttonSize))
                .fixedSize()
                .accessibilityLabel("Resume Run")
        case .start:
            Button("start", action: onStart)
                .buttonStyle(TerminalButtonStyle(variant: .secondary, size: buttonSize))
                .fixedSize()
                .accessibilityLabel("Start Run")
        case nil:
            EmptyView()
        }
    }
}

// MARK: - Previews

#if DEBUG
#Preview("Top Bar Variants") {
    VStack(spacing: 0) {
        TeamBoardTopBar(
            taskTitle: "Implement dark mode",
            teamName: "FAANG Team",
            engineState: .running,
            isHistoricalRun: false,
            onPause: {}, onResume: {}, onStart: {}
        ) {
            Button { } label: { Label("Automation", systemImage: "arrow.triangle.2.circlepath") }
            Button { } label: { Label("More", systemImage: "ellipsis") }
            Button { } label: { Label("Side Panel", systemImage: "sidebar.right") }
        }
        TeamBoardTopBar(
            taskTitle: "Tune embedding thresholds",
            teamName: "Engineering Team",
            engineState: .paused,
            isHistoricalRun: false,
            onPause: {}, onResume: {}, onStart: {}
        ) {
            Button { } label: { Label("Automation", systemImage: "arrow.triangle.2.circlepath") }
            Button { } label: { Label("More", systemImage: "ellipsis") }
            Button { } label: { Label("Side Panel", systemImage: "sidebar.right") }
        }
        TeamBoardTopBar(
            taskTitle: "Migration to Swift 6",
            teamName: "FAANG Team",
            engineState: .needsAcceptance,
            isHistoricalRun: false,
            onPause: {}, onResume: {}, onStart: {}
        ) {
            Button { } label: { Label("Review", systemImage: "eye.circle") }
                .tint(Colors.purple)
            Button { } label: { Label("Automation", systemImage: "arrow.triangle.2.circlepath") }
            Button { } label: { Label("More", systemImage: "ellipsis") }
            Button { } label: { Label("Side Panel", systemImage: "sidebar.right") }
        }
        TeamBoardTopBar(
            taskTitle: "Build failing on CI",
            teamName: "Engineering Team",
            engineState: .failed,
            isHistoricalRun: false,
            onPause: {}, onResume: {}, onStart: {}
        ) {
            Button { } label: { Label("Automation", systemImage: "arrow.triangle.2.circlepath") }
            Button { } label: { Label("More", systemImage: "ellipsis") }
            Button { } label: { Label("Side Panel", systemImage: "sidebar.right") }
        }
    }
    .frame(width: 800)
    .background(Colors.surfacePrimary)
    .fontDesign(.monospaced)
}

#Preview("Top Bar — Narrow 240pt (Blush)") {
    let _ = PreviewFixtures.applyTheme(.blush)
    VStack(spacing: 0) {
        TeamBoardTopBar(
            taskTitle: "Sprite pipeline integration",
            teamName: "FAANG Team",
            engineState: .running,
            isHistoricalRun: false,
            onPause: {}, onResume: {}, onStart: {}
        ) {
            Button { } label: { Label("Automation", systemImage: "arrow.triangle.2.circlepath") }
            Button { } label: { Label("More", systemImage: "ellipsis") }
            Button { } label: { Label("Side Panel", systemImage: "sidebar.right") }
        }
        TeamBoardTopBar(
            taskTitle: "Migration to Swift 6",
            teamName: "FAANG Team",
            engineState: .needsAcceptance,
            isHistoricalRun: false,
            onPause: {}, onResume: {}, onStart: {}
        ) {
            Button { } label: { Label("Review", systemImage: "eye.circle") }
                .foregroundStyle(Colors.purple)
            Button { } label: { Label("Automation", systemImage: "arrow.triangle.2.circlepath") }
            Button { } label: { Label("More", systemImage: "ellipsis") }
            Button { } label: { Label("Side Panel", systemImage: "sidebar.right") }
        }
    }
    .frame(width: 240)
    .background(Colors.surfacePrimary)
    .fontDesign(.monospaced)
    .preferredColorScheme(.light)
}
#endif
