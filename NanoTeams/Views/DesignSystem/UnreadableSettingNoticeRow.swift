import SwiftUI

/// The calm line a settings surface shows above the slot it edits while that slot holds a setting
/// a newer NanoTeams wrote with a provider this version does not know — or nothing. The text is
/// `UnreadableSettingNotice.text(keptProvider:)`'s; this view only draws it, the same way on every
/// surface (Settings → LLM, Vision, a role's LLM tab, the judge and team-generation overrides, the
/// Autovisor's model, the benchmark target).
///
/// Informational, not a warning: nothing is wrong and nothing is lost yet — the line exists so
/// the person's first change there is made knowing what it replaces.
struct UnreadableSettingNoticeRow: View {
    /// The provider the kept setting was stored with, or `nil` when the slot keeps nothing.
    let keptProvider: String?

    var body: some View {
        if let text = UnreadableSettingNotice.text(keptProvider: keptProvider) {
            HStack(alignment: .firstTextBaseline, spacing: Spacing.small) {
                Image(systemName: "info.circle")
                    .foregroundStyle(Colors.info)
                    .font(Typography.caption)
                Text(text)
                    .font(Typography.caption)
                    .foregroundStyle(Colors.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

// MARK: - Previews

#Preview("Kept setting — named provider") {
    UnreadableSettingNoticeRow(keptProvider: "mlx-server")
        .frame(width: 590)
        .padding(Spacing.standard)
        .background(Colors.surfaceCard)
}

#Preview("Kept setting — provider not nameable") {
    UnreadableSettingNoticeRow(keptProvider: "")
        .frame(width: 590)
        .padding(Spacing.standard)
        .background(Colors.surfaceCard)
}

/// A provider this build knows: no line at all.
#Preview("Kept setting — none") {
    VStack(alignment: .leading, spacing: Spacing.small) {
        Text("Row above").font(Typography.caption).foregroundStyle(Colors.textTertiary)
        UnreadableSettingNoticeRow(keptProvider: "splash")
        UnreadableSettingNoticeRow(keptProvider: nil)
        Text("Row below").font(Typography.caption).foregroundStyle(Colors.textTertiary)
    }
    .frame(width: 590, alignment: .leading)
    .padding(Spacing.standard)
    .background(Colors.surfaceCard)
}
