import SwiftUI

/// Pure data + presentation for Watchtower's "Setup" shelf.
///
/// Owns the per-tip predicates that decide which tip cards are visible, plus the
/// visual SwiftUI shelf. Lives in its own subview so its inputs don't churn the rest
/// of `WatchtowerView`: the `LLMStatusMonitor` reachability poll, and the
/// Autovisor tip's `autovisorEnabled`. The latter is snapshot-derived, so it
/// re-reads on every manager snapshot reassignment while "Reviewing…" — even though
/// the flag's value is unchanged (observation is per stored property, not per value).
/// See CLAUDE.md #11.
struct WatchtowerSetupSection: View {
    @Environment(NTMSOrchestrator.self) private var store
    @Environment(StoreConfiguration.self) private var config
    @Environment(LLMStatusMonitor.self) private var monitor
    @Environment(\.openWindow) private var openWindow
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @AppStorage(UserDefaultsKeys.watchtowerSetupExpanded) private var isExpanded = false
    @State private var isDismissAllHovered = false

    var body: some View {
        let visible = Self.visibleTips(
            llmReachable: monitor.isReachable,
            exploratorySearchEnabled: config.exploratorySearchEnabled,
            visionConfigured: config.isVisionAvailable,
            dictationLocalesEmpty: config.dictationLocaleIdentifiers.isEmpty,
            autovisorEnabled: store.workFolder?.settings.autovisorEnabled ?? false,
            hasWorkFolder: store.hasRealWorkFolder,
            dismissed: config.dismissedFeatureTipIDs
        )

        if !visible.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                stripSummaryBar(visible: visible)

                if isExpanded {
                    TerminalDivider()

                    LazyVGrid(
                        columns: [GridItem(.adaptive(minimum: 260), spacing: Spacing.xs)],
                        spacing: Spacing.xs
                    ) {
                        ForEach(visible, id: \.self) { tip in
                            tipCard(for: tip)
                        }
                    }
                    .padding(.horizontal, Spacing.medium)
                    .padding(.vertical, Spacing.small)
                    .background(Colors.surfacePrimary)
                }
            }
            .background(Colors.surfacePrimary)
            .overlay(alignment: .bottom) {
                TerminalDivider()
            }
        }
    }

    private func stripSummaryBar(visible: [FeatureTipID]) -> some View {
        let countLabel = visible.count == 1 ? "1 optional tip" : "\(visible.count) optional tips"
        return HStack(spacing: Spacing.xsPlus) {
            Text("Setup")
                .font(Typography.termXs.weight(.medium))
                .foregroundStyle(Colors.textSecondary)
                .lineLimit(1)
                .fixedSize()
                .accessibilityAddTraits(.isHeader)

            Text("·")
                .font(Typography.termXs)
                .foregroundStyle(Colors.textSecondary)
                .lineLimit(1)
                .fixedSize()

            Text(countLabel)
                .font(Typography.termXs)
                .foregroundStyle(Colors.textSecondary)
                .monospacedDigit()
                .lineLimit(1)
                .truncationMode(.tail)

            Spacer(minLength: Spacing.small)

            Button {
                withAnimation(reduceMotion ? nil : Animations.quick) {
                    isExpanded.toggle()
                }
            } label: {
                Text(isExpanded ? "Hide ▴" : "Show ▾")
                    .font(Typography.termXs)
                    .foregroundStyle(Colors.textSecondary)
                    .lineLimit(1)
                    .fixedSize()
            }
            .buttonStyle(.plain)
            .contentShape(Rectangle())

            Button {
                for tip in visible {
                    config.dismiss(tip)
                }
            } label: {
                Image(systemName: "xmark")
                    .font(Typography.term2xs.weight(.semibold))
                    .foregroundStyle(isDismissAllHovered ? Colors.textPrimary : Colors.textSecondary)
                    .frame(width: 22, height: 22)
                    .background(isDismissAllHovered ? Colors.surfaceHover : Color.clear)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .help("Dismiss all setup tips")
            .accessibilityLabel("Dismiss all setup tips")
            .trackHover($isDismissAllHovered)
        }
        .padding(.horizontal, Spacing.medium)
        .frame(height: 30)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Colors.surfacePrimary)
    }

    @ViewBuilder
    private func tipCard(for tip: FeatureTipID) -> some View {
        let copy = Self.copy(for: tip)
        WatchtowerFeatureTipCard(
            icon: copy.icon,
            title: copy.title,
            description: copy.description,
            tint: copy.tint,
            action: { openSettings(tab: copy.tab) },
            onDismiss: { config.dismiss(tip) }
        )
    }

    private func openSettings(tab: SettingsView.SettingsTab) {
        SettingsNavigation.open(tab: tab, using: openWindow)
    }

    // MARK: - Pure helpers (unit-testable)

    /// Returns the ordered list of tips that should currently be shown.
    /// Order matches `FeatureTipID.allCases` (LLM first, per design).
    nonisolated static func visibleTips(
        llmReachable: Bool,
        exploratorySearchEnabled: Bool,
        visionConfigured: Bool,
        dictationLocalesEmpty: Bool,
        autovisorEnabled: Bool,
        hasWorkFolder: Bool,
        dismissed: Set<String>
    ) -> [FeatureTipID] {
        FeatureTipID.allCases.filter { tip in
            guard !dismissed.contains(tip.rawValue) else { return false }
            switch tip {
            case .llm: return !llmReachable
            case .exploratorySearch: return !exploratorySearchEnabled
            case .vision: return !visionConfigured
            case .dictation: return dictationLocalesEmpty
            case .autovisor: return hasWorkFolder && !autovisorEnabled
            case .bash: return true   // always offered until dismissed; Bash is on by default
            case .computerUse: return true   // always offered until dismissed; Manual approval by default
            }
        }
    }

    nonisolated struct Copy {
        let icon: String
        let title: String
        let description: String
        let tint: Color
        let tab: SettingsView.SettingsTab
    }

    nonisolated static func copy(for tip: FeatureTipID) -> Copy {
        switch tip {
        case .llm:
            return Copy(
                icon: "brain.head.profile",
                title: "LLM",
                description: "Connect to a local LLM server (\(LLMProvider.displayNameList)) and pick a model — every role uses it.",
                tint: Colors.accent,
                tab: .llm
            )
        case .exploratorySearch:
            return Copy(
                icon: "binoculars",
                title: "Exploratory Search",
                description: "Index your work folder so roles can find code and docs by meaning, not just keywords.",
                tint: Colors.purple,
                tab: .exploratorySearch
            )
        case .vision:
            return Copy(
                icon: "eye",
                title: "Vision",
                description: "Let roles analyze screenshots and images using a vision-capable LLM.",
                tint: Colors.info,
                tab: .vision
            )
        case .dictation:
            return Copy(
                icon: "mic",
                title: "Dictation",
                description: "Speak tasks and answers — transcription runs entirely on-device.",
                tint: Colors.success,
                tab: .dictation
            )
        case .autovisor:
            return Copy(
                icon: AutovisorConstants.symbolName,
                title: "Autovisor",
                description: "Let an automated supervisor watch this folder's tasks, answer their questions, and advance a goal on its own.",
                tint: Colors.cyan,
                tab: .autovisor
            )
        case .bash:
            return Copy(
                icon: "terminal",
                title: "Bash",
                description: "Let roles run shell commands with sandbox confinement and the allow/ask/deny rules you control.",
                tint: Colors.warning,
                tab: .bash
            )
        case .computerUse:
            return Copy(
                icon: "cursorarrow.rays",
                title: "Computer Use",
                description: "Let roles see the screen and control the mouse and keyboard — with per-action approval.",
                tint: Colors.warning,
                tab: .computerUse
            )
        }
    }
}


// MARK: - Preview

/// A fresh install: nothing reachable, nothing configured, nothing dismissed. The settings are an
/// in-memory store — `StoreConfiguration()` is the developer's own, whose dismissed tips left this
/// canvas empty — and the width is given, because the shelf's flexible grid has none of its own
/// (it rendered 2 pt wide, 2026-11-30).
#Preview {
    @Previewable @State var store = PreviewStore.make()
    @Previewable @State var config = PreviewStore.configuration()
    @Previewable @State var monitor = LLMStatusMonitor()
    WatchtowerSetupSection()
        .environment(store)
        .environment(config)
        .environment(monitor)
        .padding(Spacing.medium)
        .frame(width: 720)
        .background(Colors.surfacePrimary)
}
