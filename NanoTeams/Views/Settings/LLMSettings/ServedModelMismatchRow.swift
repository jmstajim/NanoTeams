import SwiftUI

// MARK: - Row

/// "Splash serves 'Y' now — [Use this model]" under a model field whose server chose another
/// model (`ServedModelMismatch`), or nothing.
///
/// A LEAF, and the only view on its screen that observes `LLMStatusMonitor` (View Conventions
/// #11): the monitor polls on a timer, and every reading it publishes would otherwise re-evaluate
/// the whole settings card around the field. What it reads is the monitor's `servedModel(
/// baseURL:provider:)` for the server the monitor polls — and only that, even when it is `nil`, a
/// silent server (`ServedModelMismatch.reading`) — and, for any other, such as a role's
/// override or the Vision slot on their own Splash — the reading the field asked for when it
/// appeared, on an address commit and on Refresh (`ModelCatalog.loadModelField` /
/// `refreshModelField`). Neither says anything about a server nobody asked.
///
/// `target` is the field's own (`ModelFieldTarget`): `nil` for a field that names nothing of its
/// own, which renders no row.
///
/// Optional environment: the role editor and previews may be shown without a monitor or a
/// catalog, and a missing one is "nothing is known", which renders no row.
struct ServedModelMismatchRow: View {
    @Environment(LLMStatusMonitor.self) private var monitor: LLMStatusMonitor?
    @Environment(ModelCatalog.self) private var catalog: ModelCatalog?

    let target: ModelFieldTarget?
    /// Writes `notice.suggestedModel` into the slot this row sits under, through that slot's own
    /// setter — `Notice.apply(to:)` — and nothing else.
    let onUse: (ServedModelMismatch.Notice) -> Void

    private var notice: ServedModelMismatch.Notice? {
        guard let target else { return nil }
        return ServedModelMismatch.notice(
            provider: target.provider,
            configuredModel: target.model,
            served: ServedModelMismatch.reading(
                monitorPolls: monitor?.polls(baseURL: target.baseURL, provider: target.provider) ?? false,
                monitor: monitor?.servedModel(baseURL: target.baseURL, provider: target.provider),
                catalog: catalog?.servedModel(for: target.baseURL, provider: target.provider)))
    }

    var body: some View {
        if let notice {
            ServedModelMismatchNoticeView(notice: notice) { onUse(notice) }
        }
    }
}

// MARK: - Notice

/// The row's visual: the editor's warning-row style (`LLMEndpointEditor.statusRow`) with the one
/// action beside it. The sentence names the model ONCE and takes the width; the action is a short
/// fixed label whose tooltip carries the full name and where it is written.
struct ServedModelMismatchNoticeView: View {
    let notice: ServedModelMismatch.Notice
    let onUse: () -> Void

    var body: some View {
        HStack(spacing: Spacing.s) {
            Image(systemName: "exclamationmark.triangle")
                .foregroundStyle(Colors.warning)
                .font(Typography.caption)
            (Text(notice.lead)
                + Text("'\(notice.suggestedModel)'").foregroundStyle(Colors.textPrimary)
                + Text(notice.tail))
                .font(Typography.caption)
                .foregroundStyle(Colors.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
            SettingsPillButton(title: notice.actionTitle, icon: "arrow.down.circle", action: onUse)
                .fixedSize()
                .help(notice.actionHelp)
        }
    }
}

// MARK: - Previews

/// A real served name (the one Splash 1.7.4 serves on the owner's machine), and one at the long
/// end of what a model registry holds — the widths the sentence has to carry.
// periphery:ignore - used in #Preview macros
private let servedModelPreviewName = "unsloth/Qwen3.6-35B-A3B-GGUF:UD-Q4_K_M"
// periphery:ignore - used in #Preview macros
private let servedModelPreviewLongName =
    "mlx-community/Qwen3-Coder-480B-A35B-Instruct-GGUF:UD-Q4_K_XL-00001-of-00006"

// periphery:ignore - used in #Preview macros
@MainActor
private func servedModelPreviewNotice(configured: String, served: String) -> ServedModelMismatch.Notice {
    ServedModelMismatch.notice(
        provider: .splash, configuredModel: configured,
        served: ServedModel(names: [served], contextLength: 131_072))!
}

/// The Settings → LLM card's content width at the window's minimum (900 − 231 sidebar − 2 × 24
/// detail padding − 2 × 16 card padding ≈ 590) and the role editor's LLM tab at its minimum
/// (720 − 2 × 20 ≈ 680): the two widths the row ships at.
#Preview("Served model — mismatch, Settings card width") {
    ServedModelMismatchNoticeView(
        notice: servedModelPreviewNotice(
            configured: "prism-ml/Ternary-Bonsai-2-27B-gguf:PQ2_0", served: servedModelPreviewName),
        onUse: {})
        .frame(width: 590)
        .padding(Spacing.standard)
        .background(Colors.surfaceCard)
}

#Preview("Served model — ~70-character name, Settings card width") {
    ServedModelMismatchNoticeView(
        notice: servedModelPreviewNotice(configured: "org/old:Q4", served: servedModelPreviewLongName),
        onUse: {})
        .frame(width: 590)
        .padding(Spacing.standard)
        .background(Colors.surfaceCard)
}

#Preview("Served model — ~70-character name, role editor width") {
    ServedModelMismatchNoticeView(
        notice: servedModelPreviewNotice(configured: "org/old:Q4", served: servedModelPreviewLongName),
        onUse: {})
        .frame(width: 680)
        .padding(Spacing.standard)
        .background(Colors.surfacePrimary)
}

#Preview("Served model — nothing selected") {
    ServedModelMismatchNoticeView(
        notice: servedModelPreviewNotice(configured: "", served: servedModelPreviewName),
        onUse: {})
        .frame(width: 590)
        .padding(Spacing.standard)
        .background(Colors.surfaceCard)
}

/// Nothing is known about what the server serves — a monitor that has not probed — so the row
/// renders nothing, and the card around it closes up.
#Preview("Served model — none") {
    @Previewable @State var monitor = LLMStatusMonitor()
    VStack(alignment: .leading, spacing: Spacing.s) {
        Text("Model field above")
            .font(Typography.caption)
            .foregroundStyle(Colors.textTertiary)
        ServedModelMismatchRow(
            target: ModelFieldTarget(
                provider: .splash, baseURL: LLMProvider.splash.defaultBaseURL, model: "org/model:Q4"),
            onUse: { _ in })
        Text("Next row")
            .font(Typography.caption)
            .foregroundStyle(Colors.textTertiary)
    }
    .environment(monitor)
    .padding(Spacing.l)
    .frame(width: 590)
    .background(Colors.surfaceCard)
}
