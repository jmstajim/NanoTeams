import SwiftUI

struct ExploratorySearchToggleCard: View {
    @Bindable var config: StoreConfiguration
    var onChanged: () -> Void

    var body: some View {
        SettingsCard(
            header: "Exploratory Search",
            info: "When ON, the `search` tool can broaden your query with synonyms, translations, and camelCase/snake_case variants via a local vocabulary vector index of all tokens in the work folder. Costs one local embedding call per exploratory search."
        ) {
            VStack(alignment: .leading, spacing: Spacing.standard) {
                HStack(spacing: Spacing.xs) {
                    Text("Enable exploratory search")
                        .font(Typography.subheadline)
                        .foregroundStyle(Colors.textPrimary)
                        .layoutPriority(1)
                        .onTapGesture {
                            config.exploratorySearchEnabled.toggle()
                            onChanged()
                        }
                    InfoTip(
                        "Indexes the work folder in `.nanoteams/internal/search_index.json` and updates on file changes.",
                        accessibilityLabel: "About enable exploratory search"
                    )
                    Spacer(minLength: Spacing.small)
                    Toggle("", isOn: Binding(
                        get: { config.exploratorySearchEnabled },
                        set: { newValue in
                            config.exploratorySearchEnabled = newValue
                            onChanged()
                        }
                    ))
                    .toggleStyle(.terminal)
                    .labelsHidden()
                    .accessibilityLabel("Enable exploratory search")
                }
                .infoTipHoverScope()

                HStack(spacing: Spacing.xs) {
                    Text("Default `search` calls to exploratory")
                        .font(Typography.subheadline)
                        .foregroundStyle(config.exploratorySearchEnabled ? Colors.textPrimary : Colors.textSecondary)
                        .layoutPriority(1)
                        .onTapGesture {
                            guard config.exploratorySearchEnabled else { return }
                            config.searchExploratoryByDefault.toggle()
                        }
                    InfoTip(
                        "When ON, `search(...)` calls without an explicit `exploratory` argument run in exploratory mode. OFF by default — the LLM has to opt in per call.",
                        accessibilityLabel: "About default search calls to exploratory"
                    )
                    Spacer(minLength: Spacing.small)
                    Toggle("", isOn: $config.searchExploratoryByDefault)
                        .toggleStyle(.terminal)
                        .labelsHidden()
                        .disabled(!config.exploratorySearchEnabled)
                        .accessibilityLabel("Default `search` calls to exploratory")
                }
                .infoTipHoverScope()
            }
        }
    }
}

#Preview("Exploratory Search toggle") {
    ScrollView {
        ExploratorySearchToggleCard(config: StoreConfiguration(), onChanged: {})
            .padding()
    }
    .background(Colors.surfacePrimary)
}
