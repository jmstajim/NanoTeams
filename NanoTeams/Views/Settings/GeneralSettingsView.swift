import SwiftUI

// MARK: - General Settings View

struct GeneralSettingsView: View {
    @AppStorage(UserDefaultsKeys.activeTheme) private var activeThemeRaw: String = Theme.defaultTheme.rawValue
    @AppStorage(UserDefaultsKeys.spinnerGlitchEnabled) private var spinnerGlitchEnabled: Bool = false
    @Environment(NTMSOrchestrator.self) var store
    @Environment(StoreConfiguration.self) var config
    @State private var isShowingResetAppConfirmation = false

    var body: some View {
        ScrollView {
            VStack(spacing: Spacing.small) {
                inputCard
                globalContextCard
                dangerZoneCard
            }
            .padding(Spacing.medium)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Colors.surfacePrimary)
        .confirmationDialog(
            "Reset All Application Settings?",
            isPresented: $isShowingResetAppConfirmation,
            titleVisibility: .visible
        ) {
            Button("Reset Everything", role: .destructive) {
                Task {
                    config.resetToDefaults()
                    activeThemeRaw = Theme.defaultTheme.rawValue
                    spinnerGlitchEnabled = false
                    await store.resetAllData()
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This will remove all settings, close the work folder, and restore the application to its initial state. Data in work folders is preserved. This action cannot be undone.")
        }
    }

    // Theme picker moved to the dedicated `ThemeSettingsView` tab (Settings → Theme).

    // MARK: - Input Card

    private var inputCard: some View {
        @Bindable var config = config
        return SettingsCard(
            header: "Input"
        ) {
            settingsToggleRow(
                "Enter sends message",
                icon: "return",
                isOn: $config.enterSendsMessage,
                info: "When enabled, Enter sends the message. Use Shift+Enter for a new line."
            )
        }
    }

    // MARK: - Global Context Card

    private var globalContextCard: some View {
        @Bindable var config = config
        return GlobalContextCard(config: config)
    }

    // MARK: - Danger Zone Card

    private var dangerZoneCard: some View {
        VStack(alignment: .leading, spacing: Spacing.small) {
            MonoLabel(text: "Danger Zone", rule: true)

            VStack(alignment: .leading, spacing: Spacing.small) {
                Button("Reset All Application Settings") {
                    isShowingResetAppConfirmation = true
                }
                .buttonStyle(.terminalDanger)

                Text("Removes all settings, closes the work folder, and restores the application to its initial state. Data in work folders is preserved.")
                    .font(Typography.caption)
                    .foregroundStyle(Colors.textSecondary)
            }
            .padding(Spacing.medium)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Colors.errorTint)
        }
    }

    // MARK: - Helpers

    private func settingsToggleRow(
        _ title: String,
        icon: String,
        isOn: Binding<Bool>,
        info: String? = nil
    ) -> some View {
        SettingsToggleRow(title: title, icon: icon, isOn: isOn, info: info)
    }

}

// MARK: - Settings Toggle Row

struct SettingsToggleRow: View {
    let title: String
    let icon: String
    @Binding var isOn: Bool
    var info: String? = nil
    var isMuted: Bool = false
    @State private var isHovered = false

    var body: some View {
        HStack(spacing: Spacing.small) {
            Image(systemName: icon)
                .font(Typography.caption)
                .foregroundStyle(Colors.textSecondary)
                .frame(width: 16)
            // First claim on the row's width: an HStack offers its flexible children equal
            // shares, and a title a little longer than its share wrapped beside a wide empty
            // Spacer ("Allowed in this / work folder" under an indented row, 2026-09-24).
            HStack(spacing: Spacing.xs) {
                Text(title)
                    .font(Typography.subheadline)
                    .foregroundStyle(isMuted ? Colors.textSecondary : Colors.textPrimary)
                if let info, !info.isEmpty {
                    InfoTip(info, accessibilityLabel: "About \(title)")
                }
            }
            .layoutPriority(1)
            Spacer()
            // Terminal toggle propagates through the environment; pin `.terminal`
            // explicitly so this shared settings row never falls back to an AppKit capsule.
            Toggle("", isOn: $isOn)
                .toggleStyle(.terminal)
                .labelsHidden()
        }
        .frame(minHeight: Spacing.barHeight)
        .padding(.vertical, Spacing.xs)
        .padding(.horizontal, Spacing.xs)
        .contentShape(Rectangle())
        .background(isHovered ? Colors.surfaceHover : .clear)
        .environment(\.infoTipContainerHovered, isHovered)
        .trackHover($isHovered)
        .animationWithReduceMotion(Animations.quick, value: isHovered)
    }
}

// MARK: - Previews

#Preview("General Settings") {
    @Previewable @State var previewDefaults: UserDefaults = {
        let suiteName = "com.nanoteams.preview.general"
        let storage = UserDefaults(suiteName: suiteName) ?? UserDefaults()
        storage.removePersistentDomain(forName: suiteName)
        return storage
    }()
    @Previewable @State var store = PreviewStore.make()
    @Previewable @State var config = PreviewStore.configuration()
    GeneralSettingsView()
        .defaultAppStorage(previewDefaults)
        .environment(store)
        .environment(config)
        .fontDesign(.monospaced)
        .background(Colors.surfacePrimary)
        .frame(width: 500, height: 600)
}
