import SwiftUI

struct ExploratorySearchIndexStatusCard: View {
    var coordinator: SearchIndexCoordinator?
    /// Why the index files survived the last disable. Rendered in the disabled branch
    /// because that is where the user who flipped the toggle is standing — the app's only
    /// error banner lives on the main window, not on Settings. See
    /// `NTMSOrchestrator.searchIndexClearFailure`.
    var clearFailure: String?
    var onRebuild: () -> Void

    var body: some View {
        SettingsCard(
            header: "Index Status",
            info: "Indexing watches the work folder and auto-rebuilds when files change."
        ) {
            if let coordinator {
                VStack(spacing: Spacing.xs) {
                    statusRow(
                        label: "Files indexed",
                        value: coordinator.fileCount.map { String($0) } ?? "—"
                    )
                    statusRow(
                        label: "Unique tokens",
                        value: coordinator.tokenCount.map { String($0) } ?? "—"
                    )
                    statusRow(
                        label: "Last built",
                        value: coordinator.lastBuiltAt.map { lastBuiltString(for: $0) } ?? "—"
                    )
                    HStack {
                        Text("Status")
                            .font(Typography.subheadline)
                            .foregroundStyle(Colors.textSecondary)
                        Spacer()
                        let presentation = statusPresentation(for: coordinator)
                        StatusGlyph(
                            glyph: presentation.glyph,
                            color: presentation.color,
                            animatesWork: coordinator.isBuilding
                        )
                        Text(coordinator.isBuilding ? "Indexing…" : "Idle (auto-updating)")
                            .font(Typography.subheadlineMedium)
                            .foregroundStyle(Colors.textPrimary)
                    }
                    .frame(minHeight: Spacing.barHeight)
                    .padding(.vertical, Spacing.xs)
                }
                if let error = coordinator.lastError {
                    Text(error)
                        .font(Typography.caption)
                        .foregroundStyle(Colors.error)
                }
                HStack {
                    Spacer()
                    SettingsPillButton(title: "Rebuild", icon: "arrow.clockwise") {
                        onRebuild()
                    }
                    .disabled(coordinator.isBuilding)
                }
            } else {
                Text("Exploratory Search is disabled. Enable it above to build an index.")
                    .font(Typography.caption)
                    .foregroundStyle(Colors.textSecondary)
                if let clearFailure {
                    Text("\(clearFailure) The index files are still on disk.")
                        .font(Typography.caption)
                        .foregroundStyle(Colors.error)
                }
            }
        }
    }

    private func statusPresentation(for coordinator: SearchIndexCoordinator) -> (glyph: String, color: Color) {
        if coordinator.isBuilding { return (TerminalGlyph.working, Colors.accent) }
        if coordinator.lastError != nil { return (TerminalGlyph.failed, Colors.error) }
        return (TerminalGlyph.idle, Colors.neutral)
    }

    private func statusRow(label: String, value: String) -> some View {
        HStack {
            Text(label)
                .font(Typography.subheadline)
                .foregroundStyle(Colors.textSecondary)
            Spacer()
            Text(value)
                .font(Typography.subheadlineMedium)
                .monospacedDigit()
                .foregroundStyle(Colors.textPrimary)
        }
        .frame(minHeight: Spacing.barHeight)
        .padding(.vertical, Spacing.xs)
    }

    private func lastBuiltString(for date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .short
        formatter.timeStyle = .medium
        return formatter.string(from: date)
    }
}

#Preview("Index Status – disabled") {
    ExploratorySearchIndexStatusCard(coordinator: nil, onRebuild: {})
        .padding()
        .background(Colors.surfacePrimary)
}
