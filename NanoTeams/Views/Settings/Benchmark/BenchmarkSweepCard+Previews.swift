import SwiftUI

// MARK: - Previews

/// One row of each standing: LM Studio at an address the settings name (scanned, two models),
/// Ollama at an address the person typed and has not confirmed, and Splash at its usual address,
/// which nothing names. The two unconfirmed rows show their address, the note and "Use this
/// address", list no models and add nothing to the run — the plan holds LM Studio's two alone.
#Preview("All models — named, typed and proposed rows") {
    @Previewable @State var repeats = 3
    let servers = [
        BenchmarkSweepServer(
            provider: .lmStudio, baseURLString: LLMProvider.lmStudio.defaultBaseURL,
            standing: .named, outcome: .answered(["qwen3.6-35b-a3b", "gemma-4-12b"])),
        BenchmarkSweepServer(
            provider: .ollama, baseURLString: "http://127.0.0.1:11500", standing: .typed),
        BenchmarkSweepServer(
            provider: .splash, baseURLString: LLMProvider.splash.defaultBaseURL, standing: .proposed),
    ]
    ScrollView {
        BenchmarkSweepCard(
            servers: servers,
            entries: BenchmarkSweepPlan.entries(from: servers),
            phase: .idle,
            targetPhase: .idle,
            isMeasuring: false,
            isScanning: false,
            canResume: false,
            blockReason: nil,
            repeats: $repeats,
            wireConfig: LLMConfig(),
            onSetIncluded: { _, _ in },
            onSetEndpoint: { _, _ in },
            onConfirmEndpoint: { _ in },
            onSetSelected: { _, _ in },
            onSetAllSelected: { _ in },
            onRescan: {},
            onRunAll: {},
            onResume: {},
            onCancel: {})
            .padding(Spacing.xl)
    }
    .frame(width: 640, height: 720)
    .background(Colors.surfacePrimary)
}

/// A fresh install on Splash: the one provider the settings name is asked, the other two are
/// proposals, and nothing found means the status line asks the person to check the endpoints.
#Preview("All models — nothing confirmed but the active provider") {
    @Previewable @State var repeats = 3
    let servers = [
        BenchmarkSweepServer(
            provider: .lmStudio, baseURLString: LLMProvider.lmStudio.defaultBaseURL, standing: .proposed),
        BenchmarkSweepServer(
            provider: .ollama, baseURLString: LLMProvider.ollama.defaultBaseURL, standing: .proposed),
        BenchmarkSweepServer(
            provider: .splash, baseURLString: LLMProvider.splash.defaultBaseURL,
            standing: .named, outcome: .noAnswer(detail: "connection refused")),
    ]
    ScrollView {
        BenchmarkSweepCard(
            servers: servers,
            entries: BenchmarkSweepPlan.entries(from: servers),
            phase: .idle,
            targetPhase: .idle,
            isMeasuring: false,
            isScanning: false,
            canResume: false,
            blockReason: nil,
            repeats: $repeats,
            wireConfig: LLMConfig(provider: .splash),
            onSetIncluded: { _, _ in },
            onSetEndpoint: { _, _ in },
            onConfirmEndpoint: { _ in },
            onSetSelected: { _, _ in },
            onSetAllSelected: { _ in },
            onRescan: {},
            onRunAll: {},
            onResume: {},
            onCancel: {})
            .padding(Spacing.xl)
    }
    .frame(width: 640, height: 720)
    .background(Colors.surfacePrimary)
}
