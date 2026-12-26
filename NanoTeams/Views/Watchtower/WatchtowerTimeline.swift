import SwiftUI

/// The per-body-pass watch key for the timeline memo: a store WRITE counter plus the
/// two view-local filters. Deliberately a named `Equatable` struct rather than a tuple
/// — `onChange(of:)` needs `Equatable`, and a named type is where the reason the key
/// is CHEAP (and therefore over-fires) can live next to the fields.
private struct TimelineWatchKey: Equatable {
    let storeWrites: Int
    let taskFilter: Int?
    let clearedUpTo: Date?
}

// MARK: - Watchtower Timeline

/// Collapsible bottom activity tail of Watchtower showing flat hairline mono activity rows.
struct WatchtowerTimeline: View {
    @Environment(NTMSOrchestrator.self) var store
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let onTaskSelect: (Int) -> Void
    /// When `true` (e.g. `NEEDS YOU` is empty), expands to fill remaining vertical space.
    /// When `false`, stays compact (`140...220pt`) below the urgent notifications list.
    var fillsAvailableHeight: Bool = false

    @State private var selectedTaskFilter: Int? = nil
    @State private var visibleCount: Int = 30
    @AppStorage(UserDefaultsKeys.watchtowerTimelineExpanded) private var isExpanded: Bool = true
    @Binding var clearedUpToDate: Date?

    /// The built timeline, refreshed only when `WatchtowerTimelineBuilder.inputsVersion`
    /// moves. Memoized rather than computed: `body` references it five times, this
    /// pane is the Watchtower's default detail, and every reference used to walk
    /// every run and step of the task, allocate an event per step, sort, and filter
    /// twice — on every `mutateTask`.
    @State private var cachedEvents: [TimelineEvent] = []

    /// The `inputsVersion` the cached timeline was built from, so the fold that
    /// used to run per body pass now runs once per store write — see
    /// `timelineWatchKey`.
    @State private var builtInputsVersion: Int?
    @State private var headerWidth: CGFloat? = nil

    /// Below this width (e.g. 240pt Watchtower beside a 200pt sidebar), collapse the
    /// filter menu to icon-only and the toggle to `▴`/`▾` so nothing clips.
    nonisolated static let compactHeaderBreakpoint: CGFloat = 360

    nonisolated static func isCompactHeader(forWidth width: CGFloat?) -> Bool {
        WatchtowerLayout.isWidthBelow(width, breakpoint: compactHeaderBreakpoint)
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar

            if isExpanded {
                if cachedEvents.isEmpty {
                    emptyState
                } else {
                    expandedTimelineContent
                }
            }
        }
        .frame(
            maxWidth: .infinity,
            maxHeight: fillsAvailableHeight ? .infinity : nil,
            alignment: .top
        )
        .background(Colors.surfacePrimary)
        .onAppear { rebuildEvents() }
        .onChange(of: timelineWatchKey) { _, _ in rebuildEvents() }
    }

    // MARK: - Components

    private var headerBar: some View {
        let compact = Self.isCompactHeader(forWidth: headerWidth)
        return HStack(spacing: compact ? Spacing.xs : Spacing.small) {
            Text("RECENT ACTIVITY")
                .font(Typography.termXs.weight(.semibold))
                .tracking(Typography.labelTracking)
                .foregroundStyle(Colors.textSecondary)
                .lineLimit(1)
                .fixedSize()
                .accessibilityLabel("Recent Activity")
                .accessibilityAddTraits(.isHeader)

            Text("\(cachedEvents.count)")
                .font(Typography.termXs)
                .foregroundStyle(Colors.textSecondary)
                .monospacedDigit()
                .lineLimit(1)
                .fixedSize()

            ActivityFilterBar(
                options: availableTasks.map { ActivityFilterBar.Option(id: $0.id, title: $0.title) },
                selection: selectedTaskFilter,
                onSelect: { selectedTaskFilter = $0 },
                isHideDisabled: cachedEvents.isEmpty,
                onHide: { clearedUpToDate = MonotonicClock.shared.now() },
                compact: compact
            )

            Button {
                withAnimation(reduceMotion ? nil : Animations.quick) {
                    isExpanded.toggle()
                }
            } label: {
                let toggleLabel: String = if compact {
                    isExpanded ? "▴" : "▾"
                } else {
                    isExpanded ? "Hide ▴" : "Show ▾"
                }
                Text(toggleLabel)
                    .font(Typography.termXs)
                    .foregroundStyle(Colors.textSecondary)
                    .lineLimit(1)
                    .fixedSize()
                    .frame(minWidth: compact ? 20 : nil, minHeight: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(isExpanded ? "Hide recent activity" : "Show recent activity")
            .accessibilityLabel(isExpanded ? "Hide recent activity" : "Show recent activity")
        }
        .padding(.horizontal, compact ? Spacing.small : Spacing.medium)
        .frame(height: Spacing.paneHeaderHeight)
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .clipped()
        .background(Colors.surfacePrimary)
        .overlay(alignment: .bottom) {
            if isExpanded || fillsAvailableHeight {
                TerminalDivider()
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { newWidth in
            guard newWidth.isFinite, newWidth > 0 else { return }
            if abs((headerWidth ?? 0) - newWidth) > 0.5 {
                headerWidth = newWidth
            }
        }
    }

    @ViewBuilder
    private var expandedTimelineContent: some View {
        let scroll = ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(Array(cachedEvents.prefix(visibleCount))) { event in
                    WatchtowerTimelineItem(
                        event: event,
                        onTap: { onTaskSelect(event.taskID) }
                    )
                }

                if cachedEvents.count > visibleCount {
                    showMoreButton
                }
            }
        }

        if fillsAvailableHeight {
            scroll
                .frame(maxWidth: .infinity, minHeight: 120, maxHeight: .infinity)
        } else {
            scroll
                .frame(maxWidth: .infinity, minHeight: 140, maxHeight: 220)
        }
    }

    private var showMoreButton: some View {
        Button {
            withAnimation(reduceMotion ? nil : Animations.quick) {
                visibleCount += 30
            }
        } label: {
            HStack {
                Spacer()
                Text("Show more (\(cachedEvents.count - visibleCount) remaining)")
                    .font(Typography.termXs)
                    .foregroundStyle(Colors.accent)
                    .monospacedDigit()
                Spacer()
            }
            .padding(.vertical, Spacing.xsPlus)
            .background(Colors.accentTint)
            .overlay(alignment: .bottom) {
                Rectangle()
                    .fill(Colors.borderSubtle.opacity(0.55))
                    .frame(height: Spacing.hairline)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var emptyState: some View {
        HStack(spacing: Spacing.small) {
            Text("No recent activity")
                .font(Typography.termSm)
                .foregroundStyle(Colors.textSecondary)
            Spacer()
        }
        .padding(.horizontal, Spacing.medium)
        .padding(.vertical, Spacing.small)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - Data

    private var availableTasks: [NTMSTask] {
        if let activeTask = store.activeTask {
            return [activeTask]
        }
        return []
    }

    /// What this view evaluates on EVERY body pass: two view-local filters and a
    /// store WRITE counter. All three are O(1) to read and to compare.
    ///
    /// `timelineInputsVersion` below is the real question — "did anything the builder
    /// reads move" — and answering it is Theta(runs x steps) with three `String`
    /// hashes per step. It used to sit here, in the `onChange` KEY, which SwiftUI
    /// evaluates on every pass whether or not the handler fires (CLAUDE.md #113), on
    /// the app's launch destination and default detail pane, whose body observes
    /// `store.activeTask` and therefore re-evaluates on every `mutateTask`
    /// (DEBTS D-26, recorded as the a6 axis's one `verdict: defect`).
    ///
    /// The split keeps BOTH properties. `storeWriteRevision` over-fires by
    /// construction — it counts writes, not changes — so the handler runs more often
    /// than the timeline changes; `rebuildEvents` then pays the exact fold ONCE and
    /// returns early when it matches. Net: O(1) per body pass, one fold per store
    /// write, one rebuild per real change. A cheaper KEY that tried to answer the
    /// real question directly would risk the one failure a memo must never have —
    /// a key that fails to move when the built timeline would differ — which is what
    /// `WatchtowerTimelineInputsVersionTests` exists to prevent, field by field.
    private var timelineWatchKey: TimelineWatchKey {
        TimelineWatchKey(
            storeWrites: store.storeWriteRevision,
            taskFilter: selectedTaskFilter,
            clearedUpTo: clearedUpToDate
        )
    }

    /// The exact change-detector `buildTimeline` needs, evaluated once per store
    /// write from `rebuildEvents` rather than once per body pass.
    private var timelineInputsVersion: Int {
        let team = store.activeTask.map { store.resolvedTeam(for: $0) }
        return WatchtowerTimelineBuilder.inputsVersion(
            task: store.activeTask,
            teamID: team?.id,
            teamUpdatedAt: team?.updatedAt,
            taskFilter: selectedTaskFilter,
            clearedUpTo: clearedUpToDate
        )
    }

    private func rebuildEvents() {
        // The fold the `onChange` key used to carry. Paid here, once per store write,
        // and it is what makes the over-firing watch key harmless.
        let version = timelineInputsVersion
        guard version != builtInputsVersion else { return }
        builtInputsVersion = version

        let roles = store.activeTask.map { store.resolvedTeam(for: $0).roles } ?? []
        cachedEvents = WatchtowerTimelineBuilder.buildTimeline(
            task: store.activeTask,
            roleDefinitions: roles,
            taskFilter: selectedTaskFilter,
            clearedUpTo: clearedUpToDate
        )
    }
}

// MARK: - Preview

#Preview {
    @Previewable @State var previewStore = PreviewStore.make()
    WatchtowerTimeline(
        onTaskSelect: { _ in },
        fillsAvailableHeight: true,
        clearedUpToDate: .constant(nil)
    )
    .environment(previewStore)
    .frame(width: 500, height: 600)
}
