import SwiftUI

// MARK: - Final Review Header

/// Header bar for the Supervisor final review sheet — modelled on
/// `TeamBoardTopBar`'s terminal-style navbar. Plain task title on the left,
/// unified progress badge + Close/Accept controls on the right.
struct FinalReviewHeader: View {
    let taskTitle: String
    let progress: (ready: Int, total: Int, missing: Int)
    @Binding var isAcceptingTask: Bool
    let onAcceptTask: () async -> Bool
    let onClose: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: Spacing.medium) {
            titleColumn

            Spacer(minLength: Spacing.medium)

            progressBadge

            Button {
                onClose()
            } label: {
                Text("Close")
                    .lineLimit(1)
            }
            .buttonStyle(TerminalButtonStyle(variant: .secondary, size: .compact))
            .fixedSize(horizontal: true, vertical: false)
            .keyboardShortcut(.cancelAction)
            .help("Close without accepting")

            Button {
                Task {
                    isAcceptingTask = true
                    let success = await onAcceptTask()
                    isAcceptingTask = false
                    if success { onClose() }
                }
            } label: {
                if isAcceptingTask {
                    NTMSLoader(.small)
                } else {
                    Text("Accept Task")
                        .lineLimit(1)
                }
            }
            .buttonStyle(TerminalButtonStyle(variant: .primary, size: .compact))
            .fixedSize(horizontal: true, vertical: false)
            .disabled(isAcceptingTask || progress.missing > 0)
            .keyboardShortcut(.defaultAction)
            .help(progress.missing > 0
                ? "All required artifacts must be ready before accepting"
                : "Accept the completed task and mark as Done"
            )
        }
        .padding(.horizontal, Spacing.medium)
        .padding(.vertical, Spacing.small)
        .frame(maxWidth: .infinity, minHeight: 40)
        .background(Colors.surfacePrimary)
        .overlay(alignment: .bottom) {
            TerminalDivider()
        }
    }

    // MARK: - Title column

    private var titleColumn: some View {
        VStack(alignment: .leading, spacing: Spacing.xxs) {
            Text(taskTitle)
                .font(Typography.termMd.weight(.semibold))
                .foregroundStyle(Colors.textPrimary)
                .lineLimit(1)
                .truncationMode(.tail)

            Text("FINAL REVIEW")
                .font(Typography.term2xs)
                .tracking(Typography.labelTracking)
                .foregroundStyle(Colors.textSecondary)
                .lineLimit(1)
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: - Status badge

    /// Single unified readiness badge matching `TerminalStatusBadge` chrome without
    /// tracking on the numeric counters (`1/3`, `2`).
    private var progressBadge: some View {
        let color = progress.missing == 0 ? Colors.success : Colors.warning
        let glyph = progress.missing == 0 ? TerminalGlyph.done : TerminalGlyph.review

        return HStack(spacing: Spacing.xs) {
            Text(glyph)
                .font(Typography.termSm)
                .foregroundStyle(color)
            Text("\(progress.ready)/\(progress.total)")
                .font(Typography.term2xs.monospacedDigit())
                .lineLimit(1)
                .foregroundStyle(color)
            Text(progress.missing > 0 ? "READY · \(progress.missing) MISSING" : "READY")
                .font(Typography.term2xs.monospacedDigit())
                .lineLimit(1)
                .foregroundStyle(color)
        }
        .tintedBadgeChrome(color: color, horizontalPadding: Spacing.xsPlus)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
            progress.missing > 0
                ? "\(progress.ready) of \(progress.total) artifacts ready, \(progress.missing) missing"
                : "\(progress.ready) of \(progress.total) artifacts ready"
        )
    }
}

extension View {
    func tintedBadgeChrome(color: Color, horizontalPadding: CGFloat = Spacing.xs) -> some View {
        self
            .padding(.horizontal, horizontalPadding)
            .padding(.vertical, Spacing.xxs)
            .background(
                RoundedRectangle.squircle(CornerRadius.micro)
                    .fill(color.opacity(DynamicTintOpacity.background))
            )
            .overlay(
                RoundedRectangle.squircle(CornerRadius.micro)
                    .strokeBorder(color.opacity(DynamicTintOpacity.stroke), lineWidth: Spacing.hairline)
            )
            .fixedSize()
    }
}

#Preview("All Ready") {
    @Previewable @State var accepting = false
    FinalReviewHeader(
        taskTitle: "Implement notification system",
        progress: (ready: 3, total: 3, missing: 0),
        isAcceptingTask: $accepting,
        onAcceptTask: { true },
        onClose: {}
    )
    .background(Colors.surfacePrimary)
    .fontDesign(.monospaced)
}

#Preview("Missing Artifacts") {
    @Previewable @State var accepting = false
    FinalReviewHeader(
        taskTitle: "Implement notification system",
        progress: (ready: 1, total: 3, missing: 2),
        isAcceptingTask: $accepting,
        onAcceptTask: { true },
        onClose: {}
    )
    .background(Colors.surfacePrimary)
    .fontDesign(.monospaced)
}

#Preview("Accepting") {
    @Previewable @State var accepting = true
    FinalReviewHeader(
        taskTitle: "Implement notification system",
        progress: (ready: 3, total: 3, missing: 0),
        isAcceptingTask: $accepting,
        onAcceptTask: { try? await Task.sleep(for: .seconds(1)); return true },
        onClose: {}
    )
    .background(Colors.surfacePrimary)
    .fontDesign(.monospaced)
}
