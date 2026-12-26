import SwiftUI

// MARK: - Debug Settings View

struct DebugSettingsView: View {
    @Environment(StoreConfiguration.self) var config

    var body: some View {
        ScrollView {
            VStack(spacing: Spacing.small) {
                debugCard
            }
            .padding(Spacing.medium)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Colors.surfacePrimary)
    }

    private var debugCard: some View {
        @Bindable var config = config
        return SettingsCard(
            header: "Debug"
        ) {
            VStack(spacing: Spacing.xsPlus) {
                SettingsToggleRow(
                    title: "Debug mode",
                    icon: "ladybug",
                    isOn: $config.debugModeEnabled,
                    info: "Shows model input messages and artifacts in Team Activity view."
                )

                SettingsToggleRow(
                    title: "Network logs",
                    icon: "doc.text",
                    isOn: $config.loggingEnabled,
                    info: "Saves request and tool call logs locally for debugging. Logs are never sent anywhere — share them manually if needed."
                )
            }
        }
    }
}

// MARK: - Preview

#Preview("Debug Settings") {
    @Previewable @State var config = StoreConfiguration()
    DebugSettingsView()
        .environment(config)
        .frame(width: 500, height: 400)
}
