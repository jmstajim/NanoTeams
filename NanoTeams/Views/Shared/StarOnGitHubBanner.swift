import SwiftUI

// MARK: - Star on GitHub Banner

/// Star-on-GitHub prompt shown on the Watchtower app-update card and in Settings →
/// Updates. Message on the left, secondary terminal "Star on GitHub" CTA on the right
/// so primary actions ("Update Now") retain the sole accent fill. Tapping opens the repo.
struct StarOnGitHubBanner: View {
    /// Pass `false` when nested inside an already-bordered container (e.g. `WatchtowerAppUpdateCard`).
    var bordered: Bool = true

    @Environment(NTMSOrchestrator.self) private var store

    var body: some View {
        HStack(spacing: Spacing.medium) {
            VStack(alignment: .leading, spacing: Spacing.xxs) {
                Text("Enjoying NanoTeams? Give it a star")
                    .font(Typography.subheadlineSemibold)
                    .foregroundStyle(Colors.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)

                Text("The easiest way to support a free app and it helps others find it.")
                    .font(Typography.caption)
                    .foregroundStyle(Colors.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .layoutPriority(1)

            Button {
                URLOpener.open(AppURLs.githubRepository) { store.lastErrorMessage = $0 }
            } label: {
                HStack(spacing: Spacing.xs) {
                    Image(systemName: "star")
                        .font(Typography.caption)
                    Text("Star on GitHub")
                        .lineLimit(1)
                }
            }
            .buttonStyle(.terminalSecondary)
            .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.horizontal, bordered ? Spacing.standard : 0)
        .padding(.vertical, bordered ? Spacing.medium : Spacing.xs)
        .background(bordered ? Colors.surfaceCard : Color.clear, ignoresSafeAreaEdges: [])
        .overlay {
            if bordered {
                Rectangle()
                    .strokeBorder(Colors.borderSubtle.opacity(0.55), lineWidth: Spacing.hairline)
            }
        }
    }
}

// MARK: - Preview

#Preview("Star on GitHub Banner") {
    @Previewable @State var store = PreviewStore.make()
    VStack(spacing: Spacing.medium) {
        StarOnGitHubBanner()
        StarOnGitHubBanner(bordered: false)
    }
    .padding()
    .frame(width: 600)
    .background(Colors.surfacePrimary)
    .fontDesign(.monospaced)
    .environment(store)
}
