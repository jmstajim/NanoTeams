import SwiftUI

// MARK: - Updates Settings View

/// Tab for app-update status + cadence configuration. Always surfaces the
/// latest fetched release regardless of skip status.
struct UpdatesSettingsView: View {
    @Environment(AppUpdateState.self) private var appUpdateState
    @Environment(StoreConfiguration.self) private var config
    @Environment(NTMSOrchestrator.self) private var store
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var isNotesExpanded = false

    private static let defaultVisibleNoteLines = 6

    var body: some View {
        @Bindable var bindableConfig = config

        ScrollView {
            VStack(spacing: Spacing.small) {
                StarOnGitHubBanner()

                versionStatusCard

                backgroundCheckCard(interval: $bindableConfig.appUpdateCheckInterval)
            }
            .padding(Spacing.medium)
        }
        .scrollContentBackground(.hidden)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Colors.surfacePrimary)
        .onChange(of: appUpdateState.latestRelease?.tag) { _, _ in
            isNotesExpanded = false
        }
    }

    // MARK: - Version Status Card

    private var versionStatusCard: some View {
        SettingsCard(header: "Version") {
            VStack(alignment: .leading, spacing: Spacing.xsPlus) {
                HStack {
                    Text("Installed")
                        .font(Typography.subheadline)
                        .foregroundStyle(Colors.textSecondary)
                    Spacer()
                    Text(AppVersion.current)
                        .font(Typography.termBase.weight(.medium))
                        .foregroundStyle(Colors.textPrimary)
                        .monospacedDigit()
                }
                .frame(minHeight: Spacing.barHeight)

                HStack {
                    Text("Latest")
                        .font(Typography.subheadline)
                        .foregroundStyle(Colors.textSecondary)
                    Spacer()
                    latestVersionLabel
                }
                .frame(minHeight: Spacing.barHeight)

                if let last = appUpdateState.lastCheckedAt {
                    HStack {
                        Text("Last checked")
                            .font(Typography.subheadline)
                            .foregroundStyle(Colors.textSecondary)
                        Spacer()
                        Text(last.formatted(.relative(presentation: .named)))
                            .font(Typography.caption)
                            .foregroundStyle(Colors.textSecondary)
                            .monospacedDigit()
                    }
                    .frame(minHeight: Spacing.barHeight)
                }

                statusLine

                actionRow
            }
        }
    }

    @ViewBuilder
    private var latestVersionLabel: some View {
        if let latest = appUpdateState.latestRelease {
            Text(latest.tag)
                .font(Typography.termBase.weight(.medium))
                .foregroundStyle(appUpdateState.hasNewerRelease ? Colors.accent : Colors.textPrimary)
                .monospacedDigit()
        } else if appUpdateState.lastCheckedAt == nil {
            Text("Not checked yet")
                .font(Typography.caption)
                .foregroundStyle(Colors.textSecondary)
        } else {
            Text("Unknown")
                .font(Typography.caption)
                .foregroundStyle(Colors.textSecondary)
        }
    }

    @ViewBuilder
    private var statusLine: some View {
        if let failure = appUpdateState.lastCheckFailure {
            HStack(spacing: Spacing.small) {
                StatusGlyph(glyph: TerminalGlyph.failed, color: Colors.error)
                Text(failure)
                    .font(Typography.caption)
                    .foregroundStyle(Colors.error)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(Spacing.small)
            .background(Colors.errorTint)
        } else if appUpdateState.hasNewerRelease, let latest = appUpdateState.latestRelease {
            let lines = WatchtowerAppUpdateCard.displayBodyLines(latest.body)
            let visibleLines = isNotesExpanded ? lines : Array(lines.prefix(Self.defaultVisibleNoteLines))
            VStack(alignment: .leading, spacing: Spacing.xs) {
                HStack(spacing: Spacing.small) {
                    StatusGlyph(glyph: TerminalGlyph.bullet, color: Colors.accent)
                    Text("New version \(latest.tag) is available")
                        .font(Typography.subheadlineMedium)
                        .foregroundStyle(Colors.accent)
                        .monospacedDigit()
                }
                if let title = latest.displayTitle {
                    Text(title)
                        .font(Typography.termSm.weight(.semibold))
                        .foregroundStyle(Colors.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !visibleLines.isEmpty {
                    Text(visibleLines.joined(separator: "\n"))
                        .font(Typography.termXs)
                        .foregroundStyle(Colors.textSecondary)
                        .lineSpacing(Spacing.xxs)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    if lines.count > Self.defaultVisibleNoteLines {
                        Button {
                            withAnimation(reduceMotion ? nil : Animations.quick) {
                                isNotesExpanded.toggle()
                            }
                        } label: {
                            Text(isNotesExpanded ? "Show less ▴" : "Show all \(lines.count) lines ▾")
                                .font(Typography.termXs.weight(.medium))
                                .foregroundStyle(Colors.accent)
                                .monospacedDigit()
                                .lineLimit(1)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                if appUpdateState.isLatestSkipped {
                    Text("Previously dismissed in the Watchtower banner.")
                        .font(Typography.caption)
                        .foregroundStyle(Colors.textSecondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(Spacing.small)
            .background(Colors.accentTint)
        } else if appUpdateState.lastCheckedAt != nil, !appUpdateState.isChecking {
            HStack(spacing: Spacing.small) {
                StatusGlyph(glyph: TerminalGlyph.done, color: Colors.success)
                Text("You're on the latest version")
                    .font(Typography.subheadline)
                    .foregroundStyle(Colors.success)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(Spacing.small)
            .background(Colors.successTint)
        }
    }

    @ViewBuilder
    private var actionRow: some View {
        HStack(spacing: Spacing.small) {
            if let latest = appUpdateState.latestRelease, appUpdateState.hasNewerRelease {
                Button {
                    URLOpener.open(latest.htmlURL) { store.lastErrorMessage = $0 }
                } label: {
                    HStack(spacing: Spacing.xs) {
                        Image(systemName: "arrow.up.right")
                        Text("Update Now")
                    }
                }
                .buttonStyle(.terminalPrimary)

                if appUpdateState.isLatestSkipped {
                    SettingsPillButton(title: "Show in Watchtower", icon: "eye") {
                        appUpdateState.unskip(latest.tag)
                    }
                }
            }

            Spacer()

            SettingsPillButton(
                title: appUpdateState.isChecking ? "Checking…" : "Check for Updates",
                icon: "arrow.clockwise",
                isLoading: appUpdateState.isChecking
            ) {
                Task { await appUpdateState.refresh(force: true) }
            }
        }
    }

    // MARK: - Background Check Card

    private func backgroundCheckCard(interval: Binding<AppUpdateCheckInterval>) -> some View {
        SettingsCard(
            header: "Background Check",
            info: "The \"Check for Updates\" button always queries GitHub regardless of this setting."
        ) {
            HStack {
                Text("Check automatically")
                    .font(Typography.subheadline)
                Spacer()
                TerminalPicker(
                    selection: interval,
                    options: AppUpdateCheckInterval.allCases.map { ($0, $0.displayName) }
                )
            }
        }
    }
}

#Preview("Default") {
    @Previewable @State var config = PreviewStore.configuration()
    @Previewable @State var store = PreviewStore.make()
    @Previewable @State var defaults: UserDefaults = {
        let suiteName = "com.nanoteams.preview.updates.default"
        let storage = UserDefaults(suiteName: suiteName) ?? UserDefaults()
        storage.removePersistentDomain(forName: suiteName)
        return storage
    }()
    UpdatesSettingsView()
        .environment(AppUpdateState(config: config))
        .environment(config)
        .environment(store)
        .defaultAppStorage(defaults)
        .fontDesign(.monospaced)
        .frame(width: 520, height: 600)
        .background(Colors.surfacePrimary)
}

#Preview("Update Available") {
    @Previewable @State var store = PreviewStore.make()
    @Previewable @State var config: StoreConfiguration = {
        let config = PreviewStore.configuration()
        config.lastAppUpdateCheckAt = Date().addingTimeInterval(-300)
        config.cachedAppUpdateRelease = AppUpdateChecker.Release(
            tag: "v9.2.0",
            name: "v9.2.0 — Phosphor Terminal & Faster Search",
            htmlURL: AppURLs.githubRepository,
            body: """
            ### Highlights
            - Redesigned Watchtower and Team Board headers for tighter hierarchy
            - Faster local exploratory search index rebuilds with progress tracking
            - Blush light theme calibrated for WCAG AA contrast across all surfaces
            - Compact underlined Quick Capture switcher for Tasks and Autovisor
            - Spinner glitch bursts now default off and stay opt-in under Theme settings
            - Release titles and upfront notes now appear directly on Watchtower
            - Fixed double-chevron menus in Team Editor and Exploratory Search
            """
        )
        return config
    }()
    @Previewable @State var defaults: UserDefaults = {
        let suiteName = "com.nanoteams.preview.updates.available"
        let storage = UserDefaults(suiteName: suiteName) ?? UserDefaults()
        storage.removePersistentDomain(forName: suiteName)
        return storage
    }()
    UpdatesSettingsView()
        .environment(AppUpdateState(config: config))
        .environment(config)
        .environment(store)
        .defaultAppStorage(defaults)
        .fontDesign(.monospaced)
        .frame(width: 520, height: 660)
        .background(Colors.surfacePrimary)
}
