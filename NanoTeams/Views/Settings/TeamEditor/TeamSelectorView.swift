import SwiftUI

// MARK: - Team Selector Logic (pure, testable)

/// Pure presentation helpers for `TeamSelectorView`: team partitioning, compact
/// metadata formatting, scroll threshold, and accessibility copy. Kept
/// `nonisolated` so unit tests can exercise every branch without standing up a
/// SwiftUI view or main-actor host.
nonisolated enum TeamSelectorLogic {
    /// Maximum team rows rendered directly before the teams section switches to
    /// a fixed-height `ScrollView`.
    static let maxUnscrolledTeams = 8

    struct Partition: Equatable {
        let regular: [Team]
        let singletons: [Team]
    }

    static func activeTeam(in teams: [Team], activeTeamID: NTMSID) -> Team? {
        teams.first { $0.id == activeTeamID }
    }

    static func partition(_ teams: [Team]) -> Partition {
        var regular: [Team] = []
        var singletons: [Team] = []
        regular.reserveCapacity(teams.count)
        for team in teams {
            if team.isManagedSingleton {
                singletons.append(team)
            } else {
                regular.append(team)
            }
        }
        return Partition(regular: regular, singletons: singletons)
    }

    static func statsBadge(for team: Team?) -> String {
        "\(team?.memberCount ?? 0)m · \(team?.artifacts.count ?? 0)a"
    }

    static func memberCountLabel(for count: Int) -> String {
        count == 1 ? "1 member" : "\(count) members"
    }

    static func accessibilityLabel(for team: Team?) -> String {
        "Team: \(team?.name ?? "Select Team")"
    }

    static func accessibilityValue(for team: Team?) -> String {
        let members = memberCountLabel(for: team?.memberCount ?? 0)
        let artifactCount = team?.artifacts.count ?? 0
        let artifacts = artifactCount == 1 ? "1 artifact" : "\(artifactCount) artifacts"
        return "\(members), \(artifacts)"
    }

    static func shouldScrollTeamList(totalCount: Int) -> Bool {
        totalCount > maxUnscrolledTeams
    }
}

// MARK: - Team Selector View

/// Prominent team selector with a square terminal popover for switching,
/// creating, and managing teams.
///
/// Built with a pure SwiftUI `Button` (`.buttonStyle(.plain)`) +
/// `.terminalPopover(isPresented:arrowEdge:)` instead of `Menu` +
/// `.menuStyle(.borderlessButton)`. On macOS, `BorderlessButtonMenuStyle`
/// bridges through AppKit `NSPopUpButton`, which extracts at most one `Image` +
/// one `Text` and silently drops the metadata counts, trailing picker chevron,
/// background fill, border, and custom foreground styling (`CLAUDE.md` #30).
struct TeamSelectorView: View {
    let teams: [Team]
    let activeTeamID: NTMSID
    let canDelete: Bool
    let canDuplicate: Bool
    let onSelect: (NTMSID) -> Void
    let onAdd: () -> Void
    let onGenerate: () -> Void
    let onDuplicate: () -> Void
    let onDelete: () -> Void

    @State private var isPresented = false
    @State private var isHovered = false

    var body: some View {
        let active = TeamSelectorLogic.activeTeam(in: teams, activeTeamID: activeTeamID)
        Button {
            isPresented.toggle()
        } label: {
            TeamSelectorTriggerLabel(
                teamName: active?.name ?? "Select Team",
                statsText: TeamSelectorLogic.statsBadge(for: active),
                isHovered: isHovered,
                isPresented: isPresented
            )
        }
        .buttonStyle(.plain)
        .trackHover($isHovered)
        .animationWithReduceMotion(Animations.quick, value: isHovered)
        .animationWithReduceMotion(Animations.quick, value: isPresented)
        .help("Switch or manage teams")
        .accessibilityLabel(TeamSelectorLogic.accessibilityLabel(for: active))
        .accessibilityValue(TeamSelectorLogic.accessibilityValue(for: active))
        .accessibilityHint("Opens team selector menu")
        .terminalPopover(isPresented: $isPresented, arrowEdge: .bottom) {
            TeamSelectorPopoverContent(
                teams: teams,
                activeTeamID: activeTeamID,
                canDelete: canDelete,
                canDuplicate: canDuplicate,
                onSelect: { id in
                    isPresented = false
                    onSelect(id)
                },
                onAdd: {
                    isPresented = false
                    onAdd()
                },
                onGenerate: {
                    isPresented = false
                    onGenerate()
                },
                onDuplicate: {
                    isPresented = false
                    onDuplicate()
                },
                onDelete: {
                    isPresented = false
                    onDelete()
                }
            )
        }
    }
}

// MARK: - Trigger Label

private struct TeamSelectorTriggerLabel: View {
    let teamName: String
    let statsText: String
    let isHovered: Bool
    let isPresented: Bool

    var body: some View {
        HStack(spacing: Spacing.small) {
            Image(systemName: "person.3")
                .font(Typography.subheadline)
                .foregroundStyle(Colors.accent)
                .fixedSize()
                .accessibilityHidden(true)

            Text(teamName)
                .font(Typography.subheadlineMedium)
                .foregroundStyle(Colors.textPrimary)
                .lineLimit(1)
                .truncationMode(.tail)

            Text(statsText)
                .font(Typography.term2xs)
                .lineLimit(1)
                .monospacedDigit()
                .foregroundStyle(Colors.textSecondary)
                .fixedSize()

            Image(systemName: "chevron.up.chevron.down")
                .font(Typography.termXs.weight(.semibold))
                .foregroundStyle(Colors.accent)
                .fixedSize()
                .accessibilityHidden(true)
        }
        .padding(.horizontal, Spacing.small)
        .padding(.vertical, Spacing.xs)
        // 28pt height matches sibling `.navbarIconCell()` (`⋯`) in `TeamEditorTopBar`.
        .frame(minHeight: Spacing.large + Spacing.small)
        .background(
            RoundedRectangle.squircle(CornerRadius.small)
                .fill(isHovered ? Colors.surfaceHover : Colors.surfaceElevated)
        )
        .overlay(
            RoundedRectangle.squircle(CornerRadius.small)
                .strokeBorder(
                    isPresented ? Colors.accent : Colors.borderStrong,
                    lineWidth: Spacing.hairline
                )
        )
        .contentShape(RoundedRectangle.squircle(CornerRadius.small))
    }
}

// MARK: - Popover Content

private struct TeamSelectorPopoverContent: View {
    let teams: [Team]
    let activeTeamID: NTMSID
    let canDelete: Bool
    let canDuplicate: Bool
    let onSelect: (NTMSID) -> Void
    let onAdd: () -> Void
    let onGenerate: () -> Void
    let onDuplicate: () -> Void
    let onDelete: () -> Void

    private static let popoverWidth: CGFloat = 280
    private static let scrolledListHeight: CGFloat = 260

    var body: some View {
        let partitioned = TeamSelectorLogic.partition(teams)
        let hasTeams = !partitioned.regular.isEmpty || !partitioned.singletons.isEmpty

        VStack(alignment: .leading, spacing: 0) {
            // Generate Team — separate first section
            TeamSelectorActionRow(
                title: "Generate Team...",
                systemImage: "square.grid.2x2",
                isDestructive: false,
                action: onGenerate
            )

            if hasTeams {
                TerminalDivider(verticalPadding: Spacing.xs)
                teamsSection(regular: partitioned.regular, singletons: partitioned.singletons)
            }

            TerminalDivider(verticalPadding: Spacing.xs)

            // Management actions
            TeamSelectorActionRow(
                title: "New Team...",
                systemImage: "plus",
                isDestructive: false,
                action: onAdd
            )

            if canDuplicate {
                TeamSelectorActionRow(
                    title: "Duplicate Team",
                    systemImage: "doc.on.doc",
                    isDestructive: false,
                    action: onDuplicate
                )
            }

            if canDelete {
                TerminalDivider(verticalPadding: Spacing.xs)

                TeamSelectorActionRow(
                    title: "Delete Team...",
                    systemImage: "trash",
                    isDestructive: true,
                    action: onDelete
                )
            }
        }
        .padding(.vertical, Spacing.xs)
        .frame(width: Self.popoverWidth)
        .fontDesign(.monospaced)
    }

    @ViewBuilder
    private func teamsSection(regular: [Team], singletons: [Team]) -> some View {
        let totalCount = regular.count + singletons.count
        if TeamSelectorLogic.shouldScrollTeamList(totalCount: totalCount) {
            ScrollView {
                teamRowsStack(regular: regular, singletons: singletons)
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(height: Self.scrolledListHeight)
        } else {
            teamRowsStack(regular: regular, singletons: singletons)
        }
    }

    private func teamRowsStack(regular: [Team], singletons: [Team]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(regular) { team in
                TeamSelectorTeamRow(
                    team: team,
                    isSelected: team.id == activeTeamID,
                    onSelect: { onSelect(team.id) }
                )
            }

            if !singletons.isEmpty {
                if !regular.isEmpty {
                    TerminalDivider(verticalPadding: Spacing.xs)
                }
                ForEach(singletons) { team in
                    TeamSelectorTeamRow(
                        team: team,
                        isSelected: team.id == activeTeamID,
                        onSelect: { onSelect(team.id) }
                    )
                }
            }
        }
    }
}

// MARK: - Popover Rows

private struct TeamSelectorTeamRow: View {
    let team: Team
    let isSelected: Bool
    let onSelect: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: Spacing.small) {
                Group {
                    if isSelected {
                        Image(systemName: "checkmark")
                            .font(Typography.term2xs.weight(.semibold))
                            .foregroundStyle(Colors.accent)
                    } else {
                        Color.clear
                    }
                }
                .frame(width: 14, height: 14, alignment: .center)
                .accessibilityHidden(true)

                Text(team.name)
                    .font(Typography.termSm.weight(isSelected ? .semibold : .regular))
                    .foregroundStyle(Colors.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: Spacing.small)

                Text(TeamSelectorLogic.memberCountLabel(for: team.memberCount))
                    .font(Typography.termXs)
                    .monospacedDigit()
                    .foregroundStyle(Colors.textSecondary)
                    .lineLimit(1)
                    .fixedSize()
            }
            .padding(.horizontal, Spacing.medium)
            .padding(.vertical, Spacing.xsPlus)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                InteractiveRowColors.background(isSelected: isSelected, isHovered: isHovered),
                ignoresSafeAreaEdges: []
            )
            .overlay(alignment: .leading) {
                if isSelected {
                    Rectangle()
                        .fill(Colors.accent)
                        .frame(width: 2)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .trackHover($isHovered)
        .animationWithReduceMotion(Animations.quick, value: isHovered)
        .help(team.name)
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }
}

private struct TeamSelectorActionRow: View {
    let title: String
    let systemImage: String
    let isDestructive: Bool
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: Spacing.small) {
                Image(systemName: systemImage)
                    .font(Typography.termXs)
                    .foregroundStyle(iconColor)
                    .frame(width: 14, alignment: .center)
                    .accessibilityHidden(true)

                Text(title)
                    .font(Typography.termSm)
                    .foregroundStyle(isDestructive ? Colors.error : Colors.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 0)
            }
            .padding(.horizontal, Spacing.medium)
            .padding(.vertical, Spacing.xsPlus)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(rowBackground, ignoresSafeAreaEdges: [])
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .trackHover($isHovered)
        .animationWithReduceMotion(Animations.quick, value: isHovered)
    }

    private var iconColor: Color {
        if isDestructive { return Colors.error }
        return isHovered ? Colors.textPrimary : Colors.textSecondary
    }

    private var rowBackground: Color {
        guard isHovered else { return Color.clear }
        return isDestructive ? Colors.errorTint : Colors.surfaceHover
    }
}

// MARK: - Previews

#if DEBUG
// periphery:ignore - used in #Preview macros below
private struct TeamSelectorPreviewGallery: View {
    private static func sampleTeams() -> [Team] {
        let codingAssistant = TeamTemplateFactory.codingAssistant()
        let faang = TeamTemplateFactory.faang()
        let startup = TeamTemplateFactory.startup()
        let longTeam = Team(
            name: "Distributed Systems & Platform Reliability Team",
            roles: startup.roles,
            artifacts: startup.artifacts,
            settings: .default,
            graphLayout: .default
        )
        let autovisor = TeamTemplateFactory.autovisor()
        return [codingAssistant, faang, startup, longTeam, autovisor]
    }

    var body: some View {
        let teams = Self.sampleTeams()
        let active = teams[0]

        VStack(alignment: .leading, spacing: Spacing.large) {
            VStack(alignment: .leading, spacing: Spacing.xs) {
                MonoLabel(text: "Top bar — closed trigger", size: .xs)
                TeamEditorTopBar(issues: []) {
                    TeamSelectorView(
                        teams: teams,
                        activeTeamID: active.id,
                        canDelete: true,
                        canDuplicate: true,
                        onSelect: { _ in },
                        onAdd: {},
                        onGenerate: {},
                        onDuplicate: {},
                        onDelete: {}
                    )
                } actions: {
                    Button {} label: {
                        Label("More", systemImage: "ellipsis")
                    }
                    .navbarIconCell()
                }
            }

            VStack(alignment: .leading, spacing: Spacing.xs) {
                MonoLabel(text: "Open state — trigger + popover", size: .xs)
                TeamSelectorTriggerLabel(
                    teamName: active.name,
                    statsText: TeamSelectorLogic.statsBadge(for: active),
                    isHovered: false,
                    isPresented: true
                )
                TerminalPopoverChrome {
                    TeamSelectorPopoverContent(
                        teams: teams,
                        activeTeamID: active.id,
                        canDelete: true,
                        canDuplicate: true,
                        onSelect: { _ in },
                        onAdd: {},
                        onGenerate: {},
                        onDuplicate: {},
                        onDelete: {}
                    )
                }
                .background {
                    Rectangle()
                        .fill(Colors.surfaceElevated)
                        .shadow(.elevated)
                }
            }
        }
        .padding(Spacing.large)
        .frame(width: 560, alignment: .leading)
        .background(Colors.surfacePrimary)
        .fontDesign(.monospaced)
    }
}

#Preview("Team Selector") {
    let _ = PreviewFixtures.applyTheme(.terminal)
    TeamSelectorPreviewGallery()
        .tint(Colors.accent)
        .preferredColorScheme(.dark)
}

#Preview("Team Selector — Closed & Open (Blush)") {
    let _ = PreviewFixtures.applyTheme(.blush)
    TeamSelectorPreviewGallery()
        .tint(Colors.accent)
        .preferredColorScheme(.light)
}
#endif
