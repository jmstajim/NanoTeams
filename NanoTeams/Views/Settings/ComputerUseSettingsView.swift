import SwiftUI

// MARK: - Computer Use Settings View

/// Settings for the computer-use tools (screenshot + mouse/keyboard control of the desktop).
/// Manual approval by default; the mode decides who approves each action. Advanced knobs
/// (allowlist, blocked patterns) sit behind a disclosure so the default surface stays short.
struct ComputerUseSettingsView: View {
    @Environment(StoreConfiguration.self) var config

    @State private var showAdvanced = false

    private var mode: ComputerUseMode { config.computerUseMode }

    var body: some View {
        ScrollView {
            VStack(spacing: Spacing.s) {
                introCard
                executionCard
                if config.computerUseMode != .off {
                    // The judge only rules in Auto mode — omit the card entirely
                    // outside Auto so it never renders an unused toggle.
                    if Self.showsJudgeCard(mode: mode) {
                        judgeCard
                    }
                    behaviorCard
                    advancedCard
                }
            }
            .padding(Spacing.m)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Colors.surfacePrimary)
    }

    // MARK: - Intro

    private var introCard: some View {
        HStack(spacing: Spacing.xs) {
            Text("Screen control")
                .font(Typography.subheadlineSemibold)
                .foregroundStyle(Colors.textPrimary)
                .accessibilityAddTraits(.isHeader)
            InfoTip(
                "These tools let a role take a screenshot and then click, type, and scroll to operate other apps. The **Assistant, Coding Assistant, and Autovisor** roles have them by default; grant other roles in the Team Editor (Tools → Computer Use). By default every action asks for **your approval**. The app detects whether your main model can see screenshots — when it can't, the **Vision model** (Settings → Vision) describes them instead. macOS will ask for Screen Recording and Accessibility permission the first time.",
                accessibilityLabel: "About screen control"
            )
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Spacing.xs)
        .padding(.bottom, Spacing.xs)
        .infoTipHoverScope()
    }

    // MARK: - Execution

    private var executionCard: some View {
        @Bindable var config = config
        return SettingsCard(
            header: "Approval",
            info: config.computerUseMode.settingDescription
        ) {
            TerminalSegmentedPicker(
                selection: $config.computerUseMode,
                options: ComputerUseMode.allCases.map { ($0, $0.displayName) })
        }
    }

    // MARK: - Judge

    static func showsJudgeCard(mode: ComputerUseMode) -> Bool {
        mode == .auto
    }

    static func showsJudgeDetails(mode: ComputerUseMode, judgeEnabled: Bool) -> Bool {
        mode == .auto && judgeEnabled
    }

    /// Auto-mode only (gated in `body`): independent LLM judge enablement toggle
    /// plus (when enabled) the strictness the LLM judge applies to each action.
    private var judgeCard: some View {
        @Bindable var config = config
        return SettingsCard(header: "Judge") {
            VStack(alignment: .leading, spacing: Spacing.s) {
                SettingsToggleRow(
                    title: "Enable LLM judge",
                    icon: "checkmark.seal",
                    isOn: $config.computerUseJudgeEnabled,
                    info: "Reviews each action in Auto mode using the strictness level below.")

                if !config.computerUseJudgeEnabled {
                    Text("LLM judge is off — in Auto mode, every action not blocked by your restrictions runs without AI review.")
                        .font(Typography.caption)
                        .foregroundStyle(Colors.warning)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.leading, 16 + Spacing.s + Spacing.xs)
                }

                if Self.showsJudgeDetails(mode: mode, judgeEnabled: config.computerUseJudgeEnabled) {
                    VStack(alignment: .leading, spacing: Spacing.xs) {
                        HStack(spacing: Spacing.xs) {
                            Text("Judge strictness")
                                .font(Typography.caption.weight(.medium))
                                .foregroundStyle(Colors.textSecondary)
                            InfoTip(
                                config.computerUseRestrictionLevel.settingDescription,
                                accessibilityLabel: "About judge strictness")
                            Spacer(minLength: 0)
                        }
                        .infoTipHoverScope()
                        TerminalSegmentedPicker(
                            selection: $config.computerUseRestrictionLevel,
                            options: ComputerUseRestrictionLevel.allCases.map { ($0, $0.displayName) })
                    }
                }
            }
        }
    }

    // MARK: - Behavior

    /// Tool-operation toggles orthogonal to the judge. "Raise the target window"
    /// applies in every enabled mode; the first-capture gate only changes anything
    /// in Manual (Auto and Semi-automatic auto-allow every capture — the read-only
    /// tier), so it's shown only there rather than as a silent no-op.
    private var behaviorCard: some View {
        @Bindable var config = config
        return SettingsCard(header: "Behavior") {
            VStack(alignment: .leading, spacing: Spacing.s) {
                SettingsToggleRow(
                    title: "Raise the target window before acting",
                    icon: "macwindow.on.rectangle",
                    isOn: $config.computerUseRaiseTargetWindowBeforeClick)

                if mode == .manual {
                    SettingsToggleRow(
                        title: "Only ask before the first screenshot each run",
                        icon: "camera.viewfinder",
                        isOn: $config.computerUseGateFirstCaptureOnly)
                }
            }
        }
    }

    // MARK: - Advanced

    private var advancedCard: some View {
        SettingsCard(header: "Restrictions") {
            SettingsDisclosureRow(title: "Advanced restrictions", icon: "hand.raised", isExpanded: $showAdvanced) {
                VStack(alignment: .leading, spacing: Spacing.s) {
                    listField(
                        title: "Allowed apps",
                        hint: "App names or bundle ids the tools may target. Empty = any app.",
                        keyPath: \.computerUseTargetAppAllowlist)
                    listField(
                        title: "Blocked typed text",
                        hint: "Deny typing text matching any of these (regex or substring).",
                        keyPath: \.computerUseBlockedTypingPatterns)
                    listField(
                        title: "Blocked key combos",
                        hint: "Deny these key combos, e.g. cmd+q (regex or substring).",
                        keyPath: \.computerUseBlockedKeyCombos)
                }
                .padding(.top, Spacing.s)
            }
        }
    }

    private func listField(
        title: String, hint: String,
        keyPath: ReferenceWritableKeyPath<StoreConfiguration, [String]>
    ) -> some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            HStack(spacing: Spacing.xs) {
                Text(title)
                    .font(Typography.caption)
                    .foregroundStyle(Colors.textSecondary)
                InfoTip(hint, accessibilityLabel: "About \(title)")
                Spacer(minLength: 0)
            }
            TextField("", text: csvBinding(keyPath), prompt: Text("comma-separated"))
                .textFieldStyle(.plain)
                .terminalField()
        }
        .infoTipHoverScope()
    }

    private func csvBinding(_ keyPath: ReferenceWritableKeyPath<StoreConfiguration, [String]>) -> Binding<String> {
        Binding(
            get: { config[keyPath: keyPath].joined(separator: ", ") },
            set: {
                config[keyPath: keyPath] = $0
                    .split(separator: ",")
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
            })
    }
}

// MARK: - Previews

#Preview("Computer Use Settings") {
    @Previewable @State var previewDefaults: UserDefaults = {
        let suiteName = "com.nanoteams.preview.computer-use"
        let storage = UserDefaults(suiteName: suiteName) ?? UserDefaults()
        storage.removePersistentDomain(forName: suiteName)
        return storage
    }()
    @Previewable @State var config = PreviewStore.configuration()
    ComputerUseSettingsView()
        .defaultAppStorage(previewDefaults)
        .environment(config)
        .fontDesign(.monospaced)
        .background(Colors.surfacePrimary)
        .frame(width: 680, height: 640)
}
