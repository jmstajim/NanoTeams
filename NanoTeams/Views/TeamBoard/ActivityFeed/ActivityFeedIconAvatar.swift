import SwiftUI

/// Icon-based avatar for activity feed items (notifications, change requests).
/// For role-based avatars, use ``ActivityFeedRoleAvatar`` instead.
struct ActivityFeedIconAvatar: View {
    let icon: String
    let color: Color
    var size: CGFloat = ActivityCardTokens.avatarSize

    private var iconFont: Font {
        switch size {
        case ..<16: Typography.termXs.weight(.semibold)
        case ..<21: Typography.termMd.weight(.semibold)
        case ..<32: Typography.termLg
        default: Typography.term2xl
        }
    }

    var body: some View {
        // Inline tinted glyph — zero squircle card box (Phosphor Tiling).
        Image(systemName: icon)
            .font(iconFont)
            .symbolRenderingMode(.monochrome)
            .foregroundStyle(color)
            .frame(width: size, height: size)
            .fixedSize()
    }
}

#Preview("Status Variants") {
    let items: [(String, String, Color)] = [
        ("questionmark.bubble", "Question", Colors.warning),
        ("exclamationmark.triangle", "Error", Colors.error),
        ("arrow.triangle.2.circlepath", "Change", Colors.info),
        ("checkmark.circle", "Done", Colors.success),
    ]
    HStack(spacing: 16) {
        ForEach(items, id: \.0) { icon, label, color in
            VStack(spacing: 6) {
                ActivityFeedIconAvatar(icon: icon, color: color)
                Text(label).font(Typography.caption2).lineLimit(1).foregroundStyle(Colors.textSecondary)
            }
        }
    }
    .padding()
    .background(Colors.surfacePrimary)
}

#Preview("Size Variants") {
    HStack(spacing: 16) {
        VStack(spacing: 6) {
            ActivityFeedIconAvatar(icon: "bell", color: Colors.info, size: 20)
            Text("20pt").font(Typography.caption2).lineLimit(1).foregroundStyle(Colors.textSecondary)
        }
        VStack(spacing: 6) {
            ActivityFeedIconAvatar(icon: "exclamationmark.triangle", color: Colors.warning)
            Text("Default").font(Typography.caption2).lineLimit(1).foregroundStyle(Colors.textSecondary)
        }
        VStack(spacing: 6) {
            ActivityFeedIconAvatar(icon: "checkmark.seal", color: Colors.success, size: 40)
            Text("40pt").font(Typography.caption2).lineLimit(1).foregroundStyle(Colors.textSecondary)
        }
    }
    .padding()
    .background(Colors.surfacePrimary)
}
