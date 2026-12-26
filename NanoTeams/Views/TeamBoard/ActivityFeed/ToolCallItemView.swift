import SwiftUI

/// Renders a single tool call card. Tap opens full untruncated arguments and
/// result in a standalone window — there is no inline expansion or chevron.
struct ToolCallItemView: View {
    let call: StepToolCall
    let role: Role
    let roleDefinition: TeamRoleDefinition?
    let showHeader: Bool
    let teamRoles: [TeamRoleDefinition]
    var onAvatarTap: (() -> Void)? = nil
    /// Override role display name. `nil` falls back to roleDefinition.name.
    var roleLabelOverride: String? = nil
    /// Optional ` from <Team>` suffix in secondary gray for delegated
    /// child-team items.
    var roleTeamSuffix: String? = nil
    /// The step this call belongs to, for the build-gate caption: while `resultJSON == nil`
    /// the card spins whether the tool is building or merely queued behind another build,
    /// and `StreamingPreviewManager.toolWaitCaption[waitKey]` is the one fact that tells
    /// the two apart. `nil` for a surface with no step (previews).
    var waitKey: TaskStepKey? = nil

    @Environment(\.openWindow) private var openWindow

    // MARK: - Derived

    private var roleName: String { roleLabelOverride ?? roleDefinition?.name ?? role.displayName }
    private var tintColor: Color { roleDefinition?.resolvedTintColor ?? role.tintColor }

    // MARK: - Body

    var body: some View {
        // Derived ONCE per body pass. `canonicalName` / `isExploratorySearch` /
        // `hasCustomSummary` / the argument summary were computed properties, so each
        // reference re-ran `resolveToolName` and, on a `search` card, a second
        // `JSONSerialization` pass over the same `argumentsJSON`.
        let model = ToolCallCardModel.make(
            call: call, resolveRoleName: { teamRoles.roleName(for: $0) })
        return content(model: model)
    }

    @ViewBuilder
    private func content(model: ToolCallCardModel) -> some View {
        if showHeader {
            VStack(alignment: .leading, spacing: Spacing.xxs) {
                HStack(spacing: Spacing.xs) {
                    ActivityFeedRoleAvatar(
                        role: role,
                        roleDefinition: roleDefinition,
                        size: 14,
                        onTap: onAvatarTap
                    )
                    roleNameText(roleName: roleName, teamSuffix: roleTeamSuffix, tintColor: tintColor)
                    Spacer()
                    Text(call.createdAt.formatted(date: .omitted, time: .shortened))
                        .font(Typography.term2xs.monospacedDigit())
                        .lineLimit(1)
                        .foregroundStyle(Colors.textSecondary)
                }
                toolCard(model)
            }
        } else {
            toolCard(model)
        }
    }

    // MARK: - Tool Card

    private func toolCard(_ model: ToolCallCardModel) -> some View {
        VStack(alignment: .leading, spacing: Spacing.xxs) {
            HStack(spacing: Spacing.xs) {
                // Terminal command line: `$ tool args`. While in flight, a gray spinner
                // occupies the `$` cell (identical MonoCell width → zero horizontal shift);
                // the tool name carries semantic status color (gray / green / red) with no
                // trailing `→ ok` / `→ error` indicator.
                StatusGlyph(
                    glyph: "$",
                    color: model.status.leadingGlyphColor,
                    animatesWork: model.status.isInFlight,
                    font: Typography.termXs
                )
                Text(model.canonicalName)
                    .font(Typography.termXs.weight(.medium))
                    .foregroundStyle(model.status.color)
                    .lineLimit(1)
                if model.isExploratorySearch && call.isExploratorySearchDisabled == false {
                    Image(systemName: "binoculars")
                        .font(Typography.term2xs)
                        .foregroundStyle(Colors.textTertiary)
                        .accessibilityLabel("Exploratory search")
                }
                if !model.argumentSummary.isEmpty {
                    Text(model.argumentSummary)
                        .font(Typography.termXs)
                        .foregroundStyle(Colors.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: Spacing.xs)
            }

            if let summary = model.customSummary {
                ToolCallCustomSummaryView(summary: summary)
            }
            if call.resultJSON == nil, let waitKey {
                ToolWaitCaptionLabel(key: waitKey)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            openToolDetail(model)
        }
        .accessibilityElement(children: .combine)
        .accessibilityValue(model.status.accessibilityStatusText)
        .accessibilityAddTraits(.isButton)
        .accessibilityHint("Opens full tool call arguments and result")
        .accessibilityAction {
            openToolDetail(model)
        }
    }

    private func openToolDetail(_ model: ToolCallCardModel) {
        openWindow(value: ActivityDetailWindow.toolCall(
            id: call.id,
            toolName: model.canonicalName,
            argumentsJSON: call.argumentsJSON,
            resultJSON: call.resultJSON,
            isError: call.isError == true,
            createdAt: call.createdAt
        ))
    }

}

// MARK: - Status Colors

extension ToolCallCardModel.Status {
    /// Theme-calibrated status ink for tool names (in-flight gray / success green / error red).
    var color: Color {
        switch self {
        case .inFlight: Colors.toolPending
        case .success: Colors.toolSuccess
        case .error: Colors.toolError
        }
    }

    /// Ink for the leading `$` / spinner cell: gray spinner when running, quiet `$` once finished.
    var leadingGlyphColor: Color {
        isInFlight ? Colors.toolPending : Colors.textTertiary
    }
}

// MARK: - Custom Summary

/// Inline summary rendered next to the tool name in the card header.
/// Handles `ask_teammate` (shows question) and `request_team_meeting` (shows topic + participants).
/// Returns an empty view for tools without a custom summary. Tap on the card
/// (handled by the parent) opens full args + result in a standalone window.
/// Takes pre-resolved display values, not JSON. A `[String: Any]` stored in a `View` is
/// neither `Sendable` nor `Equatable` and is COW-boxed, so it would be a new box every
/// pass and SwiftUI's structural comparison would never match.
private struct ToolCallCustomSummaryView: View {
    let summary: ToolCallCustomSummary

    var body: some View {
        switch summary {
        case let .question(question):
            Text(question)
                .font(Typography.captionSemibold)
                .foregroundStyle(Colors.textPrimary)
                .lineLimit(3)
        case let .meeting(topic, names):
            VStack(alignment: .leading, spacing: 3) {
                if !topic.isEmpty {
                    Text(topic)
                        .font(Typography.captionSemibold)
                        .foregroundStyle(Colors.textPrimary)
                        .lineLimit(2)
                }
                if !names.isEmpty {
                    HStack(spacing: 4) {
                        Image(systemName: "person.3")
                            .font(Typography.term2xs)
                            .foregroundStyle(Colors.textSecondary)
                        Text(names.joined(separator: ", "))
                            .font(Typography.caption)
                            .foregroundStyle(Colors.textSecondary)
                            .lineLimit(1)
                    }
                }
            }
        }
    }
}

// MARK: - Wait caption

/// The one reader of `StreamingPreviewManager.toolWaitCaption`, isolated in its own leaf
/// (View Conventions #11) so the queue's rare changes re-evaluate this label and not the
/// card: the card is `.equatable()` on its inputs, and the caption is not one of them —
/// Observation invalidates the view whose body read the property, which is this one.
/// Renders nothing while the step is not queued, so the row does not reserve space for it.
private struct ToolWaitCaptionLabel: View {
    let key: TaskStepKey
    @Environment(StreamingPreviewManager.self) private var previews

    var body: some View {
        if let caption = previews.toolWaitCaption[key] {
            HStack(spacing: Spacing.xs) {
                Image(systemName: "hourglass")
                    .font(Typography.term2xs)
                Text(caption)
                    .font(Typography.term2xs)
                    .lineLimit(1)
            }
            .foregroundStyle(Colors.textSecondary)
            .accessibilityLabel(caption)
        }
    }
}

// MARK: - Equatable

/// See `MessageBubbleView`'s Equatable extension for the full rationale —
/// `.equatable()` lets the timeline dispatcher skip diffing this card when
/// nothing observable has changed. `onAvatarTap` excluded (closure; captures
/// only props that are themselves in `==`).
///
/// `teamRoles` is compared element-wise on `renderIdentity`, non-allocating.
/// Two corrections to what stood here until 2026-08-25, and each was
/// load-bearing:
///   - it read `lhs.teamRoles.map(\.id) == rhs.teamRoles.map(\.id)`, which
///     allocates two `[String]` on EVERY comparison of every tool-call row —
///     the one `==` in the app that allocated;
///   - it justified the id-array with "`TeamRoleDefinition` is `Identifiable`
///     but not `Hashable`", which is false (it has been `Hashable` since
///     `01d21001`), and with "identity is the right granularity", which is
///     wrong for what this array is FOR: it exists only to resolve names via
///     `roleName(for:)`, which reads `.name` and `.systemRoleID`. A roster
///     rename therefore left a resolved name stale on screen.
/// Swapping in `TeamRoleDefinition.==` would not have helped — that is itself
/// `lhs.id == rhs.id` (CLAUDE.md #42), i.e. exactly as blind.
extension ToolCallItemView: Equatable {
    static func == (lhs: ToolCallItemView, rhs: ToolCallItemView) -> Bool {
        lhs.call == rhs.call
            && lhs.role == rhs.role
            && lhs.roleDefinition?.renderIdentity == rhs.roleDefinition?.renderIdentity
            && lhs.showHeader == rhs.showHeader
            && lhs.teamRoles.elementsEqual(rhs.teamRoles) { $0.renderIdentity == $1.renderIdentity }
            && lhs.roleLabelOverride == rhs.roleLabelOverride
            && lhs.roleTeamSuffix == rhs.roleTeamSuffix
            && lhs.waitKey == rhs.waitKey
    }
}

// MARK: - Preview

#if DEBUG
// periphery:ignore - used in #Preview macros below
private struct ToolCallStatusPreviewGallery: View {
    private static let sampleGroup: TeamActivityFeedView.ToolCallGroup = {
        let now = Date(timeIntervalSince1970: 1_794_178_400)
        let first = ActivityFeedBuilder.TaggedItem(
            item: .toolCall(
                call: StepToolCall(
                    createdAt: now,
                    name: "search",
                    argumentsJSON: "{\"query\": \"spawnLoot(\"}",
                    resultJSON: "{\"matches\": []}",
                    isError: false
                ),
                role: .softwareEngineer,
                stepID: "swe",
                originTaskID: 1
            ),
            showSectionHeader: false,
            boundary: nil
        )
        let second = ActivityFeedBuilder.TaggedItem(
            item: .toolCall(
                call: StepToolCall(
                    createdAt: now.addingTimeInterval(2),
                    name: "read_lines",
                    argumentsJSON: "{\"path\": \"game/js/entities.js\", \"start_line\": 455, \"end_line\": 495}",
                    resultJSON: "{\"content\": \"...\"}",
                    isError: false
                ),
                role: .softwareEngineer,
                stepID: "swe",
                originTaskID: 1
            ),
            showSectionHeader: false,
            boundary: nil
        )
        return TeamActivityFeedView.ToolCallGroup(
            id: "preview-tool-group",
            firstItem: first,
            items: [first, second],
            role: .softwareEngineer,
            stepID: "swe",
            originTaskID: 1,
            createdAt: now,
            toolSummary: "search · read_lines"
        )
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ToolCallGroupRow(
                group: Self.sampleGroup,
                roleDefinition: nil,
                showHeader: true,
                roleLabelOverride: nil,
                roleTeamSuffix: nil,
                onAvatarTap: nil,
                isExpanded: false,
                onToggle: {}
            ) {
                EmptyView()
            }
            ToolCallItemView(
                call: StepToolCall(
                    name: "search",
                    argumentsJSON: "{\"query\": \"spawnLoot(\", \"paths\": [\"game/js\"]}",
                    resultJSON: "{\"matches\": []}",
                    isError: false
                ),
                role: .softwareEngineer,
                roleDefinition: nil,
                showHeader: false,
                teamRoles: []
            )
            ToolCallItemView(
                call: StepToolCall(
                    name: "read_lines",
                    argumentsJSON: "{\"path\": \"game/js/entities.js\", \"start_line\": 455, \"end_line\": 495}",
                    resultJSON: "{\"content\": \"...\"}",
                    isError: false
                ),
                role: .softwareEngineer,
                roleDefinition: nil,
                showHeader: false,
                teamRoles: []
            )
            ToolCallItemView(
                call: StepToolCall(
                    name: "write_file",
                    argumentsJSON: "{\"path\": \"Sources/Sorting.swift\", \"content\": \"...\"}",
                    resultJSON: "{\"error\": \"Permission denied\"}",
                    isError: true
                ),
                role: .softwareEngineer,
                roleDefinition: nil,
                showHeader: false,
                teamRoles: []
            )
            ToolCallItemView(
                call: StepToolCall(
                    name: "run_xcodebuild",
                    argumentsJSON: "{\"action\": \"build\"}",
                    resultJSON: nil,
                    isError: nil
                ),
                role: .softwareEngineer,
                roleDefinition: nil,
                showHeader: false,
                teamRoles: []
            )
        }
        .padding()
        .frame(width: 500)
        .background(Colors.surfacePrimary)
        .fontDesign(.monospaced)
    }
}

#Preview("Variants — Dark") {
    let _ = PreviewFixtures.applyTheme(.terminal)
    ToolCallStatusPreviewGallery()
        .preferredColorScheme(.dark)
}

#Preview("Variants — Blush") {
    let _ = PreviewFixtures.applyTheme(.blush)
    ToolCallStatusPreviewGallery()
        .preferredColorScheme(.light)
}

#Preview("Collaboration variants") {
    let _ = PreviewFixtures.applyTheme(.terminal)
    VStack(spacing: 16) {
        ToolCallItemView(
            call: StepToolCall(
                name: "ask_teammate",
                argumentsJSON: "{\"teammate\":\"tech_lead\",\"question\":\"Should we use Combine or async/await for the new networking layer?\"}",
                resultJSON: "{\"ok\": true}",
                isError: false
            ),
            role: .softwareEngineer,
            roleDefinition: nil,
            showHeader: true,
            teamRoles: []
        )
        ToolCallItemView(
            call: StepToolCall(
                name: "request_team_meeting",
                argumentsJSON: "{\"topic\":\"Architecture review for storage layer\",\"participants\":[\"tech_lead\",\"software_engineer\",\"code_reviewer\"]}",
                resultJSON: "{\"ok\": true}",
                isError: false
            ),
            role: .softwareEngineer,
            roleDefinition: nil,
            showHeader: false,
            teamRoles: []
        )
        ToolCallItemView(
            call: StepToolCall(
                name: "search",
                argumentsJSON: "{\"query\":\"refactor authentication\",\"exploratory\":true}",
                resultJSON: "{\"matches\": []}",
                isError: false
            ),
            role: .codeReviewer,
            roleDefinition: nil,
            showHeader: true,
            teamRoles: []
        )
    }
    .padding()
    .frame(width: 520)
    .background(Colors.surfacePrimary)
    .fontDesign(.monospaced)
    .preferredColorScheme(.dark)
}
#endif
