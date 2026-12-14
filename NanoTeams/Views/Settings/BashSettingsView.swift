import SwiftUI

// MARK: - Bash Settings View

/// Settings for the `bash` shell-command tool. Organized around independent layers:
/// the **execution mode** decides who approves a command, the **LLM judge** acts as
/// an optional AI advisor/auto-reviewer, and the **Seatbelt sandbox** acts as an
/// orthogonal OS confinement layer. Controls that can't bite in the current mode or
/// when a layer is turned off are collapsed, and power-user knobs (custom rules,
/// unsandboxed fallback, dedicated judge model) sit behind disclosures so the
/// default surface stays short. `BashSettingsVisibility` owns the gating.
struct BashSettingsView: View {
    @Environment(StoreConfiguration.self) var config
    @Environment(NTMSOrchestrator.self) private var store

    @State private var showJudgePreview = false
    @State private var showCustomRules: Bool
    @State private var showJudgeAdvanced = false
    @State private var showSandboxAdvanced = false

    /// `customRulesExpanded` opens the custom-rules disclosure on first show — for a test that
    /// reads what the Rules card draws (E1 review R6).
    init(customRulesExpanded: Bool = false) {
        _showCustomRules = State(initialValue: customRulesExpanded)
    }

    private var mode: BashExecutionMode { config.bashMode }

    var body: some View {
        ScrollView {
            VStack(spacing: Spacing.s) {
                introCard
                executionCard
                if BashSettingsVisibility.showsPolicySections(mode: mode) {
                    llmJudgeCard
                    sandboxCard
                    rulesCard
                }
            }
            .padding(Spacing.m)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Colors.surfacePrimary)
        .sheet(isPresented: $showJudgePreview) {
            BashJudgePreviewSheet()
        }
    }

    private func describe(_ error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }

    // MARK: - Intro

    private var introCard: some View {
        HStack(spacing: Spacing.xs) {
            Text("Shell command execution")
                .font(Typography.subheadlineSemibold)
                .foregroundStyle(Colors.textPrimary)
                .accessibilityAddTraits(.isHeader)
            InfoTip(
                "The `bash` tool lets a role run shell commands through your login shell. It is **off for every role by default** — grant it per-role in the Team Editor (Tools → Shell). Every command is then checked against the policy below before it runs.",
                accessibilityLabel: "About shell command execution"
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
            header: "Execution",
            info: config.bashMode.settingDescription
        ) {
            TerminalSegmentedPicker(
                selection: $config.bashMode,
                options: BashExecutionMode.allCases.map { ($0, $0.displayName) })
        }
    }

    // MARK: - LLM Judge

    /// Independent LLM judge configuration: an on/off toggle plus (when enabled)
    /// strictness, prompt preview, and optional dedicated model override.
    private var llmJudgeCard: some View {
        @Bindable var config = config
        return SettingsCard(header: "LLM Judge") {
            VStack(alignment: .leading, spacing: Spacing.s) {
                SettingsToggleRow(
                    title: "Enable LLM judge",
                    icon: "checkmark.seal",
                    isOn: $config.bashJudgeEnabled)

                Text(config.bashJudgeEnabled
                    ? "Applies to Auto verdicts; when enabled, strictness and the model override also apply to “Ask AI” while you approve a command."
                    : "LLM judge is off — in Auto mode, every command not blocked by a deny rule runs without AI review. Manual and Semi-automatic still ask you, and “Ask AI” stays available using the role's model.")
                    .font(Typography.caption)
                    .foregroundStyle(config.bashJudgeEnabled ? Colors.textSecondary : Colors.warning)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, 16 + Spacing.s + Spacing.xs)

                if BashSettingsVisibility.showsJudgeDetails(mode: mode, judgeEnabled: config.bashJudgeEnabled) {
                    VStack(alignment: .leading, spacing: Spacing.xs) {
                        HStack(spacing: Spacing.xs) {
                            Text("Judge strictness")
                                .font(Typography.caption.weight(.medium))
                                .foregroundStyle(Colors.textSecondary)
                            InfoTip(
                                config.bashRestrictionLevel.settingDescription,
                                accessibilityLabel: "About judge strictness")
                            Spacer(minLength: 0)
                        }
                        .infoTipHoverScope()
                        TerminalSegmentedPicker(
                            selection: $config.bashRestrictionLevel,
                            options: BashRestrictionLevel.allCases.map { ($0, $0.displayName) })
                    }

                    SettingsPillButton(title: "View judge prompt", icon: "doc.text.magnifyingglass") {
                        showJudgePreview = true
                    }

                    SettingsDisclosureRow(title: "Advanced", icon: "gearshape.2", isExpanded: $showJudgeAdvanced) {
                        VStack(alignment: .leading, spacing: Spacing.xs) {
                            HStack(spacing: Spacing.xs) {
                                Text("Judge model override")
                                    .font(Typography.caption.weight(.medium))
                                    .foregroundStyle(Colors.textSecondary)
                                InfoTip(
                                    Self.judgeModelOverrideHelpText,
                                    accessibilityLabel: "About judge model override")
                                Spacer(minLength: 0)
                            }
                            .infoTipHoverScope()
                            LLMOverrideEditor(
                                config: config,
                                keyPath: \.bashJudgeLLMOverride,
                                onTokenSaveError: { store.lastErrorMessage = describe($0) },
                                onTokenLoadError: { store.lastErrorMessage = describe($0) })
                        }
                        .padding(.top, Spacing.xs)
                    }
                }
            }
        }
    }

    // MARK: - Sandbox

    /// Independent Seatbelt sandbox configuration: an on/off toggle plus (when
    /// enabled) the folder access table and unsandboxed fallback disclosure.
    private var sandboxCard: some View {
        @Bindable var config = config
        return SettingsCard(header: "Sandbox") {
            VStack(alignment: .leading, spacing: Spacing.s) {
                SettingsToggleRow(
                    title: "Confine commands in a sandbox",
                    icon: "shield",
                    isOn: $config.bashSandboxEnabled)

                Text(config.bashSandboxEnabled
                    ? "Wraps each command in a macOS Seatbelt profile that enforces the folder access rules below. Reads, process spawning, and network stay available."
                    : "Commands run without Seatbelt confinement — folder access rules are not enforced at runtime.")
                    .font(Typography.caption)
                    .foregroundStyle(config.bashSandboxEnabled ? Colors.textSecondary : Colors.warning)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, 16 + Spacing.s + Spacing.xs)

                if BashSettingsVisibility.showsSandboxDetails(mode: mode, sandboxEnabled: config.bashSandboxEnabled) {
                    SettingsItemHeader(
                        icon: "folder",
                        title: "Folder access",
                        subtitle: "Enforced by the Seatbelt sandbox")
                        .padding(.top, Spacing.xs)

                    BashAccessRulesTable(permissions: $config.bashSandboxPermissions)

                    Text("Credential writes are always blocked; turning a read off can stop most commands — the shell needs broad reads.")
                        .font(Typography.caption)
                        .foregroundStyle(Colors.textSecondary)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    SettingsDisclosureRow(title: "Advanced", icon: "gearshape.2", isExpanded: $showSandboxAdvanced) {
                        VStack(alignment: .leading, spacing: Spacing.s) {
                            SettingsToggleRow(
                                title: "Allow unsandboxed fallback",
                                icon: "exclamationmark.shield",
                                isOn: $config.bashAllowUnsandboxedFallback)

                            Text("If the sandbox wrapper fails to launch, run the command without confinement instead of denying it. Off by default — a sandbox failure should fail safe.")
                                .font(Typography.caption)
                                .foregroundStyle(Colors.textSecondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.leading, 16 + Spacing.s + Spacing.xs)
                        }
                        .padding(.top, Spacing.xs)
                    }
                }
            }
        }
    }

    // MARK: - Rules

    static let judgeModelOverrideHelpText =
        "Use a different model only for the command judge. Empty fields fall back to the model of the role executing the command."

    static let rulesHelpText = "Each rule is a command pattern and what to do with it. A bare word matches a command's program (`rm` matches `rm -rf x`, not `rmdir`); add `*` for a prefix glob (`git push*`); a phrase matches by prefix (`npm run build`); for commands outside PATH, specify the full path (like with `jsc`). Precedence: **deny → ask → allow**. In a command joined with `;`, `&&`, `||`, `|` or `&`, deny and ask fire on any part, but allow needs every part covered by a rule or read-only — or the whole line saved as one rule."

    /// The help as it is shown: its Markdown parsed here, once, with the inline syntax a
    /// `LocalizedStringKey` reads — so what the card draws is what a test can read. Until
    /// 2026-11-12 (F6 T12) the card built the key inline and its test searched the source text.
    static let rulesHelp: AttributedString =
        (try? AttributedString(
            markdown: rulesHelpText,
            options: AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
        ?? AttributedString(rulesHelpText)

    private var rulesCard: some View {
        @Bindable var config = config
        return SettingsCard(header: "Rules") {
            SettingsDisclosureRow(title: "Custom command rules", icon: "slider.horizontal.3", isExpanded: $showCustomRules) {
                VStack(alignment: .leading, spacing: Spacing.s) {
                    Text(Self.rulesHelp)
                        .font(Typography.caption)
                        .foregroundStyle(Colors.textSecondary)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    BashRulesTable(
                        denyRules: $config.bashDenyRules,
                        askRules: $config.bashAskRules,
                        allowRules: $config.bashAllowRules)
                }
                .padding(.top, Spacing.xs)
            }
        }
    }

}

// MARK: - Preview

#Preview("Bash Settings") {
    @Previewable @State var config = StoreConfiguration()
    @Previewable @State var catalog = PreviewStore.catalog()
    @Previewable @State var previewStore = PreviewStore.make()
    BashSettingsView()
        .environment(config)
        .environment(catalog)
        .environment(previewStore)
        .frame(width: 560, height: 800)
}
