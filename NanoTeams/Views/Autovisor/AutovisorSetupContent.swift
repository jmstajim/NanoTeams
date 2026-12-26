import SwiftUI

/// What the Autovisor's start page draws: who drives, what that means, the goal and Enable.
/// Every fact comes in as `AutovisorSetupPresentation`, every action goes out through
/// `Actions`; the goal composer is the one part that reads the store itself (its attachments
/// and clips persist to the folder's goal store).
///
/// The driver sits above the goal because it decides what the goal is for: the built-in
/// manager's system prompt, or what an external agent reads from the folder's status.
struct AutovisorSetupContent: View {
    let presentation: AutovisorSetupPresentation
    let actions: Actions

    struct Actions {
        let selectDriver: @MainActor (AutovisorDriver) -> Void
        let openExternalAgents: @MainActor () -> Void
        let toggleMacOSIntegration: @MainActor (MacOSIntegrationKind, Bool) -> Void
        let setMacOSIntegrationAccess: @MainActor (MacOSIntegrationKind, MacOSIntegrationQuickAccess) -> Void
        let requestMacOSPermission: @MainActor (MacOSIntegrationKind) async -> Void
        let openMacOSPrivacySettings: @MainActor (MacOSIntegrationKind) -> Void
        let openMacOSIntegrationsSettings: @MainActor () -> Void
        /// Persists the goal, then turns the Autovisor on.
        let enable: @MainActor (String) async -> Void

        static let inert = Actions(
            selectDriver: { _ in },
            openExternalAgents: {},
            toggleMacOSIntegration: { _, _ in },
            setMacOSIntegrationAccess: { _, _ in },
            requestMacOSPermission: { _ in },
            openMacOSPrivacySettings: { _ in },
            openMacOSIntegrationsSettings: {},
            enable: { _ in }
        )
    }

    @State private var goalDraft: String = ""
    @State private var isEnabling = false
    /// Mirrored from `AutovisorGoalComposer`'s improve stream — blocks Enable so a
    /// half-improved goal can't be persisted + activate the manager.
    @State private var isImprovingGoal = false
    /// Goal-preset disclosure — collapsed by default, same as Settings.
    @State private var showPresets = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: Spacing.small) {
                Image(systemName: AutovisorConstants.symbolName)
                    .font(Typography.termMd)
                    .foregroundStyle(Colors.accent)
                Text("Autovisor Setup")
                    .font(Typography.termLg)
                    .foregroundStyle(Colors.textPrimary)
                    .lineLimit(1)
                Spacer(minLength: Spacing.small)
            }
            .padding(.horizontal, Spacing.medium)
            .frame(height: 40)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Colors.surfacePrimary)
            .overlay(alignment: .bottom) {
                Rectangle()
                    .fill(Colors.borderSubtle.opacity(0.55))
                    .frame(height: Spacing.hairline)
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    driverSection
                    goalSection
                    if let integrations = presentation.macOSIntegrations {
                        macOSIntegrationsSection(integrations)
                    }
                    TerminalDivider()
                    enableButton
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Colors.surfaceCard)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(NTMSBackground())
        }
        .navigationTitle("")
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        .onAppear {
            guard goalDraft.isEmpty else { return }
            goalDraft = AutovisorSetupPresentation.initialGoalDraft(persisted: presentation.persistedGoal)
        }
    }

    // MARK: - Sections

    private var driverSection: some View {
        VStack(alignment: .leading, spacing: Spacing.small) {
            // Sibling of MonoLabel, never inside it — MonoLabel combines its
            // subtree for accessibility, which would drop the button's action.
            HStack(spacing: Spacing.xs) {
                MonoLabel(text: "Driver")
                InfoTip(
                    presentation.driverCaption,
                    accessibilityLabel: "About driver"
                )
                Spacer(minLength: 0)
            }
            .infoTipHoverScope()

            AutovisorDriverPicker(
                selection: presentation.driver,
                isDisabled: isEnabling || isImprovingGoal,
                fillsWidth: true,
                onSelect: actions.selectDriver
            )

            if let line = presentation.externalAgents {
                externalAgentsRow(line)
            }
        }
        .padding(Spacing.medium)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Whether an agent can connect yet, and the way to Settings → External Agents, where agents
    /// are added and their tokens issued.
    private func externalAgentsRow(_ line: AutovisorSetupPresentation.ExternalAgentsLine) -> some View {
        HStack(alignment: .center, spacing: Spacing.small) {
            StatusGlyph(
                glyph: TerminalGlyph.bullet,
                color: line.isReady ? Colors.success : Colors.warning,
                font: Typography.term2xs)
            Text(line.text)
                .font(Typography.termXs)
                .foregroundStyle(Colors.textSecondary)
                .monospacedDigit()
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: Spacing.small)
            // Caption-sized, as on the agent's pane: a way out of the line, not a third driver
            // button — at the picker's size it squeezed the line onto two.
            Button(action: actions.openExternalAgents) {
                Text("External Agents…")
                    .font(Typography.termXs)
            }
            .buttonStyle(.terminalSecondary)
        }
        .padding(.horizontal, Spacing.medium)
        .padding(.vertical, Spacing.xsPlus)
        .background(Colors.surfaceElevatedSubtle)
        .overlay(alignment: .leading) {
            Rectangle()
                .fill(line.isReady ? Colors.success : Colors.warning)
                .frame(width: 2)
        }
        .overlay(
            Rectangle()
                .strokeBorder(Colors.borderSubtle.opacity(0.55), lineWidth: Spacing.hairline)
        )
        .padding(.top, Spacing.xxs)
    }

    private var goalSection: some View {
        VStack(alignment: .leading, spacing: Spacing.small) {
            // The tip is a SIBLING of MonoLabel, never inside it — MonoLabel
            // combines its subtree for accessibility, which would drop the
            // button's action.
            HStack(spacing: Spacing.xs) {
                MonoLabel(text: "Goal")
                AutovisorGoalLintTip(goal: goalDraft, extraNote: presentation.goalCaption)
                Spacer(minLength: 0)
            }
            .infoTipHoverScope()

            // Same collapsed control as Settings → Autovisor's goal card — the
            // grid stays out of the way until asked for.
            SettingsDisclosureRow(
                title: "Start from a preset",
                icon: "terminal",
                isExpanded: $showPresets
            ) {
                // The seeded draft is the defaultGoal placeholder, so the common
                // first-run tap applies silently (goalIsUnset) — no dialog.
                AutovisorGoalPresetPicker(goalText: $goalDraft, isDisabled: isImprovingGoal)
                    .padding(.top, Spacing.xs)
            }

            // Quick Capture-style composer (attach / skills / gear / improve /
            // dictate) minus the send button. Return inserts a newline, files
            // attach with cards, and `isImprovingGoal` still gates Enable.
            AutovisorGoalComposer(
                text: $goalDraft,
                isImproving: $isImprovingGoal,
                autofocus: true
            )
        }
        .padding(Spacing.medium)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func macOSIntegrationsSection(
        _ state: AutovisorSetupPresentation.MacOSIntegrationsSectionState
    ) -> some View {
        VStack(alignment: .leading, spacing: Spacing.small) {
            // Sibling of MonoLabel, never inside it — MonoLabel combines its
            // subtree for accessibility, which would drop the button's action.
            // Scoped strictly to this header HStack (CLAUDE.md #50).
            HStack(spacing: Spacing.xs) {
                MonoLabel(text: "macOS Integrations")
                InfoTip(
                    Self.macOSIntegrationsInfoCopy,
                    accessibilityLabel: "About macOS integrations"
                )
                Spacer(minLength: Spacing.small)
                Button("Settings…", action: actions.openMacOSIntegrationsSettings)
                    .buttonStyle(.terminalGhostCompact)
                    .fixedSize()
                    .help("Configure per-action rules, allowlists, and Auto Judge in Settings → Autovisor")
            }
            .infoTipHoverScope()

            VStack(alignment: .leading, spacing: Spacing.xxs) {
                ForEach(state.rows) { row in
                    MacOSIntegrationSetupRow(
                        row: row,
                        isDisabled: isEnabling,
                        onToggle: { enabled in
                            actions.toggleMacOSIntegration(row.kind, enabled)
                        },
                        onSelectAccess: { access in
                            actions.setMacOSIntegrationAccess(row.kind, access)
                        },
                        onRequestPermission: {
                            Task { await actions.requestMacOSPermission(row.kind) }
                        },
                        onOpenPrivacySettings: {
                            actions.openMacOSPrivacySettings(row.kind)
                        },
                        onOpenSettings: actions.openMacOSIntegrationsSettings
                    )
                }
            }
        }
        .padding(Spacing.medium)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private static let macOSIntegrationsInfoCopy =
        "App-wide settings for the built-in Autovisor — worker roles and external agents never receive them.\n\n"
            + "**Read** allows reading automatically. **Read & Write** allows reading and asks for your approval "
            + "before creating or editing (deletions stay off). Configure per-action rules, allowlists, and "
            + "Auto Judge in **Settings → Autovisor**."

    private var enableButton: some View {
        HStack(spacing: Spacing.small) {
            Button(action: enable) {
                HStack(spacing: Spacing.xs) {
                    if isEnabling {
                        NTMSLoader(
                            font: Typography.subheadlineMedium,
                            color: Colors.textOnAccent
                        )
                    } else {
                        Image(systemName: "power")
                            .font(Typography.subheadlineMedium)
                    }
                    Text(isEnabling ? "Enabling…" : "Enable Autovisor")
                        .font(Typography.subheadlineMedium)
                }
            }
            .buttonStyle(.terminalPrimary)
            .disabled(isEnabling || isImprovingGoal)
            .keyboardShortcut(.return, modifiers: .command)
            .help("Enable Autovisor (⌘↩)")

            Spacer()

            Text("⌘↩")
                .font(Typography.termXs)
                .foregroundStyle(Colors.textSecondary)
        }
        .padding(.horizontal, Spacing.medium)
        .padding(.vertical, Spacing.small)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Colors.surfacePrimary)
    }

    // MARK: - Actions

    private func enable() {
        isEnabling = true
        Task {
            await actions.enable(goalDraft)
            isEnabling = false
        }
    }
}

// MARK: - Simplified macOS Integration Row

/// One flat, 28pt-minimum terminal row for Calendar, Reminders, or Contacts on
/// `AutovisorSetupContent`. Owns its own hover state so pointer movement never
/// re-evaluates sibling sections or the `NSScrollView`-backed goal composer.
private struct MacOSIntegrationSetupRow: View {
    let row: AutovisorSetupPresentation.MacOSIntegrationRow
    let isDisabled: Bool
    let onToggle: @MainActor (Bool) -> Void
    let onSelectAccess: @MainActor (MacOSIntegrationQuickAccess) -> Void
    let onRequestPermission: @MainActor () -> Void
    let onOpenPrivacySettings: @MainActor () -> Void
    let onOpenSettings: @MainActor () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false

    private static let nameColumnWidth: CGFloat = 84

    var body: some View {
        HStack(alignment: .top, spacing: Spacing.medium) {
            toggleButton

            if row.isEnabled {
                enabledControls
            }
        }
        .frame(maxWidth: .infinity, minHeight: Spacing.paneHeaderHeight, alignment: .leading)
        .padding(.horizontal, Spacing.xs)
        .padding(.vertical, Spacing.xxs)
        .background(
            isHovered ? Colors.surfaceHover : .clear,
            ignoresSafeAreaEdges: []
        )
        .trackHover($isHovered)
        .animationWithReduceMotion(Animations.quick, value: isHovered)
    }

    private var toggleButton: some View {
        Button {
            withAnimation(reduceMotion ? nil : Animations.quick) {
                onToggle(!row.isEnabled)
            }
        } label: {
            HStack(spacing: Spacing.small) {
                MonoCell(font: Typography.choiceMark, reference: TerminalGlyph.uncheckedBox) {
                    Text(row.isEnabled ? TerminalGlyph.checkedBox : TerminalGlyph.uncheckedBox)
                        .font(Typography.choiceMark)
                        .foregroundStyle(row.isEnabled ? Colors.accent : Colors.textTertiary)
                        .contentTransition(.identity)
                }

                Text(row.kind.displayName)
                    .font(Typography.subheadline)
                    .foregroundStyle(row.isEnabled ? Colors.textPrimary : Colors.textSecondary)
                    .lineLimit(1)
                    .frame(width: Self.nameColumnWidth, alignment: .leading)
            }
            .frame(
                maxWidth: row.isEnabled ? nil : .infinity,
                minHeight: Spacing.paneHeaderHeight,
                alignment: .leading
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .accessibilityLabel(row.kind.displayName)
        .accessibilityValue(row.isEnabled ? "On" : "Off")
        .accessibilityAddTraits(row.isEnabled ? [.isSelected] : [])
    }

    private var enabledControls: some View {
        let hasTrailing = row.hasEmptyAllowlist || row.needsPermissionAttention
        return Group {
            if hasTrailing {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .center, spacing: Spacing.small) {
                        modeControl
                        if row.hasEmptyAllowlist {
                            emptyAllowlistNotice
                        }
                        Spacer(minLength: Spacing.small)
                        if row.needsPermissionAttention {
                            permissionNotice
                        }
                    }
                    .frame(minHeight: Spacing.paneHeaderHeight)

                    VStack(alignment: .leading, spacing: Spacing.xs) {
                        HStack(alignment: .center, spacing: Spacing.small) {
                            modeControl
                            Spacer(minLength: 0)
                        }
                        .frame(minHeight: Spacing.paneHeaderHeight)

                        HStack(alignment: .center, spacing: Spacing.small) {
                            if row.hasEmptyAllowlist {
                                emptyAllowlistNotice
                            }
                            if row.needsPermissionAttention {
                                permissionNotice
                            }
                        }
                    }
                }
            } else {
                HStack(alignment: .center, spacing: Spacing.small) {
                    modeControl
                    Spacer(minLength: 0)
                }
                .frame(minHeight: Spacing.paneHeaderHeight)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var modeControl: some View {
        if row.access == .custom {
            Button("Custom…", action: onOpenSettings)
                .buttonStyle(.terminalGhostCompact)
                .fixedSize()
                .help("Custom rules configured in Settings → Autovisor")
        } else if row.kind == .contacts {
            Text("Read-only")
                .font(Typography.termXs)
                .foregroundStyle(Colors.textSecondary)
                .lineLimit(1)
                .fixedSize()
        } else {
            TerminalSegmentedPicker(
                selection: Binding(
                    get: { row.access },
                    set: { next in
                        guard next != row.access else { return }
                        onSelectAccess(next)
                    }
                ),
                options: [
                    (.readOnly, "Read"),
                    (.readAndAskWrite, "Read & Write"),
                ],
                fillsWidth: false
            )
            .disabled(isDisabled)
            .help("Read allows reading automatically. Read & Write also asks before creating or editing; deletions stay off.")
        }
    }

    private var emptyAllowlistNotice: some View {
        Button(action: onOpenSettings) {
            HStack(spacing: Spacing.xs) {
                StatusGlyph(
                    glyph: TerminalGlyph.review,
                    color: Colors.warning,
                    font: Typography.term2xs
                )
                Text("0 selected")
            }
        }
        .buttonStyle(.terminalGhostCompact)
        .fixedSize()
        .help("Selected-only allowlist is empty — pick items in Settings → Autovisor")
    }

    @ViewBuilder
    private var permissionNotice: some View {
        switch row.permissionStatus {
        case .authorized:
            EmptyView()

        case .notDetermined:
            if row.isRequestingPermission {
                requestingLabel
            } else {
                Button("Grant access", action: onRequestPermission)
                    .buttonStyle(.terminalGhostCompact)
                    .fixedSize()
                    .disabled(isDisabled)
                    .help("Request macOS \(row.kind.displayName) permission now")
            }

        case .writeOnly:
            if row.isRequestingPermission {
                requestingLabel
            } else {
                HStack(spacing: Spacing.xs) {
                    StatusGlyph(
                        glyph: TerminalGlyph.review,
                        color: Colors.warning,
                        font: Typography.term2xs
                    )
                    Text("Write-only")
                        .font(Typography.termXs)
                        .foregroundStyle(Colors.warning)
                        .lineLimit(1)
                    Button("Full access", action: onRequestPermission)
                        .buttonStyle(.terminalGhostCompact)
                        .fixedSize()
                        .disabled(isDisabled)
                        .help("Write-only permission — grant full access so Autovisor can read \(row.kind.displayName)")
                }
                .fixedSize()
            }

        case .denied:
            HStack(spacing: Spacing.xs) {
                StatusGlyph(
                    glyph: TerminalGlyph.failed,
                    color: Colors.error,
                    font: Typography.term2xs
                )
                Text("Denied")
                    .font(Typography.termXs)
                    .foregroundStyle(Colors.error)
                    .lineLimit(1)
                Button("System Settings…", action: onOpenPrivacySettings)
                    .buttonStyle(.terminalGhostCompact)
                    .fixedSize()
                    .help("Open System Settings → Privacy & Security → \(row.kind.displayName)")
            }
            .fixedSize()

        case .restricted, .unavailable:
            HStack(spacing: Spacing.xs) {
                StatusGlyph(
                    glyph: TerminalGlyph.paused,
                    color: Colors.textSecondary,
                    font: Typography.term2xs
                )
                Text(row.permissionStatus.displayName)
                    .font(Typography.termXs)
                    .foregroundStyle(Colors.textSecondary)
                    .lineLimit(1)
            }
            .fixedSize()
        }
    }

    private var requestingLabel: some View {
        HStack(spacing: Spacing.xs) {
            NTMSLoader(.inline)
            Text("Requesting…")
                .font(Typography.termXs)
                .foregroundStyle(Colors.textSecondary)
                .lineLimit(1)
        }
        .fixedSize()
    }
}
