import SwiftUI

// MARK: - Native macOS integration approval card list

/// Held native macOS integration tool calls for `taskID` (Autovisor only).
/// Rendered in `TeamActivityFeedView` and `QuickCaptureFormView` (including `.running`).
struct MacOSApprovalCardList: View {
    let taskID: Int
    var roleDefinitions: [TeamRoleDefinition] = []

    @Environment(NTMSOrchestrator.self) private var store

    nonisolated static func sortedRequests(
        for taskID: Int, from all: [TaskStepKey: MacOSApprovalRequest]
    ) -> [MacOSApprovalRequest] {
        all.filter { $0.key.taskID == taskID }
            .map(\.value)
            .sorted { $0.createdAt < $1.createdAt }
    }

    var body: some View {
        ForEach(Self.sortedRequests(for: taskID, from: store.macOSApprovalRequests)) { request in
            MacOSApprovalCard(
                taskID: taskID,
                request: request,
                roleName: roleDefinitions.first(where: { $0.id == request.stepID })?.name ?? "Autovisor"
            )
        }
    }
}

// MARK: - What the card says

nonisolated enum MacOSApprovalCardText {

    static let argumentsMaxHeight: CGFloat = 180
    static let unmeasuredArgumentsHeight: CGFloat = .infinity
    static let allowOnceLabel = "Allow Once"

    static func argumentsHeight(measured: CGFloat) -> CGFloat {
        min(measured, argumentsMaxHeight)
    }

    static func allowInLabel(for request: MacOSApprovalRequest) -> String {
        "Allow in \(request.grantTargetName)"
    }

    static func grant(for request: MacOSApprovalRequest) -> ApprovalGrant {
        let label = allowInLabel(for: request)
        let help: String
        if let container = request.targetContainer, !container.isEmpty, request.integration.supportsAllowlist {
            help = "Always allow \(request.integration.displayName) \(request.actionKind.displayName) in \(container)"
        } else {
            help = "Always allow \(request.integration.displayName) \(request.actionKind.displayName)"
        }
        return ApprovalGrant(label: label, help: help)
    }

    static func headline(roleName: String, request: MacOSApprovalRequest) -> String {
        if let container = request.targetContainer, !container.isEmpty {
            return "\(roleName) wants to run \(request.action) in \(container)"
        }
        return "\(roleName) wants to run \(request.action) on \(request.integration.displayName)"
    }
}

// MARK: - Approval card

private struct MacOSApprovalCard: View {
    let taskID: Int
    let request: MacOSApprovalRequest
    let roleName: String

    @Environment(NTMSOrchestrator.self) private var store
    @State private var argumentsHeight: CGFloat = MacOSApprovalCardText.unmeasuredArgumentsHeight

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            header

            if request.actionKind == .delete {
                destructiveTag
            }

            if !request.reason.isEmpty {
                Text(request.reason)
                    .font(Typography.caption)
                    .foregroundStyle(Colors.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            argumentsBlock

            MacOSApprovalAdviceView(
                taskID: taskID,
                stepID: request.stepID,
                callKey: request.callKey,
                grant: MacOSApprovalCardText.grant(for: request),
                onAllow: { resolve(.allowOnce) },
                onDeny: { resolve(.deny) },
                onAlways: { resolve(.allowInContainer) }
            )
            .id(request.createdAt)
        }
        .padding(Spacing.s)
        .padding(.leading, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Colors.surfaceElevated)
        .overlay(alignment: .leading) {
            Rectangle()
                .fill(Colors.warning)
                .frame(width: 2)
        }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.xxs) {
            Image(systemName: request.integration.icon)
                .foregroundStyle(Colors.warning)
                .accessibilityHidden(true)
            Text(MacOSApprovalCardText.headline(roleName: roleName, request: request))
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(Typography.termSm.weight(.semibold))
        .foregroundStyle(Colors.textPrimary)
        .help(request.toolName)
    }

    private var destructiveTag: some View {
        Text("DESTRUCTIVE")
            .font(Typography.term2xs.weight(.semibold))
            .tracking(Typography.labelTracking)
            .foregroundStyle(Colors.error)
            .lineLimit(1)
            .padding(.horizontal, Spacing.xs)
            .padding(.vertical, Spacing.xxs)
            .background(
                RoundedRectangle.squircle(CornerRadius.micro)
                    .fill(Colors.errorTint)
            )
            .overlay(
                RoundedRectangle.squircle(CornerRadius.micro)
                    .strokeBorder(Colors.error.opacity(DynamicTintOpacity.stroke), lineWidth: Spacing.hairline)
            )
            .fixedSize()
    }

    @ViewBuilder
    private var argumentsBlock: some View {
        if request.hasNoArguments {
            Text("No arguments")
                .font(Typography.caption)
                .foregroundStyle(Colors.textSecondary)
                .padding(Spacing.xs)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Colors.surfaceOverlay)
                .overlay(
                    Rectangle()
                        .strokeBorder(Colors.borderSubtle.opacity(0.55), lineWidth: Spacing.hairline)
                )
        } else {
            let shown = request.argumentsDisplay
            if shown.hadHidden { hiddenCharactersWarning }
            ScrollView {
                Text(shown.display)
                    .font(Typography.monoCaption)
                    .foregroundStyle(Colors.textPrimary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { argumentsHeight = $0 }
            }
            .frame(height: MacOSApprovalCardText.argumentsHeight(measured: argumentsHeight))
            .padding(Spacing.xs)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Colors.surfaceOverlay)
            .overlay(
                Rectangle()
                    .strokeBorder(Colors.borderSubtle.opacity(0.55), lineWidth: Spacing.hairline)
            )
        }
    }

    private var hiddenCharactersWarning: some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.xs) {
            StatusGlyph(glyph: TerminalGlyph.review, color: Colors.warning)
            Text("These arguments contain invisible or direction-changing characters. "
                + "They are shown below as \\u{…} and will be used as written.")
                .font(Typography.caption)
                .foregroundStyle(Colors.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(Spacing.xs)
        .padding(.leading, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Colors.warningTint)
        .overlay(alignment: .leading) {
            Rectangle().fill(Colors.warning).frame(width: 2)
        }
    }

    private func resolve(_ choice: MacOSApprovalChoice) {
        store.resolveMacOSApproval(
            taskID: taskID, stepID: request.stepID, callKey: request.callKey, choice: choice)
    }
}

// MARK: - On-demand "Ask AI" advice

private struct MacOSApprovalAdviceView: View {
    let taskID: Int
    let stepID: String
    let callKey: String
    let grant: ApprovalGrant
    let onAllow: @MainActor () -> Void
    let onDeny: @MainActor () -> Void
    let onAlways: @MainActor () -> Void

    @Environment(NTMSOrchestrator.self) private var store
    @State private var verdict: MacOSJudgeService.Decision? = nil
    @State private var adviceResolvedEmpty = false
    @State private var adviceTask: Task<Void, Never>? = nil

    private var isLoading: Bool { adviceTask != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            ApprovalActionRow(
                grant: grant,
                allowLabel: MacOSApprovalCardText.allowOnceLabel,
                onAllow: onAllow,
                onDeny: onDeny,
                onAlways: onAlways
            ) {
                askAIButton
            }

            if adviceResolvedEmpty {
                Text("Nothing to review — the call was already resolved.")
                    .font(Typography.caption)
                    .foregroundStyle(Colors.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let verdict {
                verdictRow(verdict)
            }
        }
        .onDisappear { cancelAdvice() }
    }

    private var askAIButton: some View {
        Button { toggle() } label: {
            HStack(spacing: Spacing.xxs) {
                if isLoading {
                    NTMSLoader(font: Typography.termXs, color: Colors.accent)
                } else {
                    Image(systemName: "shield.lefthalf.filled").accessibilityHidden(true)
                }
                Text(isLoading ? "Stop" : "Ask AI")
                    .lineLimit(1)
            }
        }
        .buttonStyle(.terminalSecondary)
        .fixedSize()
        .layoutProbe("approval-action:Ask AI")
    }

    private func verdictRow(_ verdict: MacOSJudgeService.Decision) -> some View {
        HStack(alignment: .top, spacing: Spacing.xs) {
            StatusGlyph(
                glyph: verdict.allowed ? TerminalGlyph.done : TerminalGlyph.failed,
                color: verdict.allowed ? Colors.success : Colors.error)
            Text(verdict.reason)
                .font(Typography.caption)
                .foregroundStyle(Colors.textSecondary)
                .lineLimit(4)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func toggle() {
        if isLoading {
            cancelAdvice()
            return
        }
        adviceTask = Task {
            let result = await store.requestMacOSJudgeAdvice(
                taskID: taskID, stepID: stepID, callKey: callKey)
            if Task.isCancelled { return }
            if let result {
                verdict = result
                adviceResolvedEmpty = false
            } else {
                verdict = nil
                adviceResolvedEmpty = true
            }
            adviceTask = nil
        }
    }

    private func cancelAdvice() {
        adviceTask?.cancel()
        adviceTask = nil
    }
}

#Preview("macOS Approval — Calendar Create") {
    @Previewable @State var store = PreviewStore.make()
    let previewDate = Calendar.current.date(
        from: DateComponents(year: 2026, month: 12, day: 7, hour: 22, minute: 30)
    ) ?? Date()
    let req = MacOSApprovalRequest(
        taskID: 1,
        stepID: "software_engineer",
        callKey: "preview-macos-1",
        integration: .calendar,
        toolName: ToolNames.macOSCalendar,
        action: "create_event",
        actionKind: .create,
        targetContainer: "Work",
        argumentsJSON: """
        {
          "calendar": "Work",
          "end": "2026-12-08T22:45:00Z",
          "notes": "Review release checklist before tagging v1.4.",
          "start": "2026-12-08T22:30:00Z",
          "title": "Release readiness sync"
        }
        """,
        reason: "Creates a new event in the Work calendar.",
        createdAt: previewDate
    )
    MacOSApprovalCard(taskID: 1, request: req, roleName: "Software Engineer")
        .environment(store)
        .padding(Spacing.m)
        .frame(width: 480)
        .background(Colors.surfacePrimary)
        .fontDesign(.monospaced)
}
