import SwiftUI

// MARK: - Previews

/// The benchmark's own target, as a newer build stored it with a provider this one does not
/// know: the screen runs on a seed in memory, and the line says a pick here replaces the stored
/// one (`UnreadableSettingNoticeRow`, DEBTS D-B41). 669 pt: the Settings detail at the window's
/// minimum.
#Preview("Run — kept newer target") {
    @Previewable @State var target = BenchmarkTarget(
        provider: .lmStudio, baseURLString: LLMProvider.lmStudio.defaultBaseURL, modelName: "qwen3.6-35b-a3b")
    @Previewable @State var repeats = 3
    ScrollView {
        BenchmarkRunCard(
            target: $target,
            repeats: $repeats,
            availableModels: ["qwen3.6-35b-a3b"],
            isFetchingModels: false,
            onRefreshModels: {},
            onUseAppSettings: {},
            wireConfig: LLMConfig(),
            phase: .idle,
            summary: nil,
            blockReason: nil,
            keptTargetProvider: "mlx-server",
            onRun: {},
            onCancel: {})
            .padding(Spacing.xl)
    }
    .frame(width: 669, height: 640)
    .background(Colors.surfacePrimary)
}
