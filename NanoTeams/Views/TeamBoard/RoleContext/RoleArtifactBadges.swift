import SwiftUI

/// Compact row of flat tiling artifact tags for a step's produced artifacts.
struct RoleArtifactBadges: View {
    let artifacts: [Artifact]

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: Spacing.xs) {
                ForEach(artifacts, id: \.id) { artifact in
                    Label(artifact.name, systemImage: artifact.icon)
                        .font(Typography.term2xs.weight(.medium))
                        .lineLimit(1)
                        .padding(.horizontal, Spacing.xsPlus)
                        .padding(.vertical, 2)
                        .background(Colors.artifactTint)
                        .overlay(
                            Rectangle()
                                .strokeBorder(Colors.borderSubtle.opacity(0.55), lineWidth: Spacing.hairline)
                        )
                        .foregroundStyle(Colors.artifact)
                }
            }
        }
        .scrollIndicators(.never)
    }
}
