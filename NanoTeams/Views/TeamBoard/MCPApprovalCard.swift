import SwiftUI

// MARK: - MCP approval card list

/// The held MCP tool calls for `taskID`. Rendered at the activity-feed level, beside the bash
/// and computer-use cards, so the gate's in-loop await always has reachable buttons.
struct MCPApprovalCardList: View {
    let taskID: Int
    let roleDefinitions: [TeamRoleDefinition]

    @Environment(NTMSOrchestrator.self) private var store

    var body: some View {
        ApprovalCardListView(
            taskID: taskID,
            requests: store.mcpApprovalRequests,
            roleDefinitions: roleDefinitions
        ) { request, roleName in
            MCPApprovalCard(taskID: taskID, request: request, roleName: roleName)
        }
    }
}

// MARK: - What the card says

/// The card's words and its one layout rule, as data a test can hold without a window.
nonisolated enum MCPApprovalCardText {

    /// The tallest the arguments box grows before it scrolls.
    static let argumentsMaxHeight: CGFloat = 220

    /// What the arguments box reads as before its text has been measured — unbounded, so the
    /// first frame is `argumentsHeight(measured:)` of it: the cap, never a zero-height box that
    /// jumps (rule #18). The card's `@State` starts from this value and nothing else. Until
    /// 2026-10-28 the guard was the view's own literal, and starting it at 0 passed every test.
    static let unmeasuredArgumentsHeight: CGFloat = .infinity

    /// The arguments box's height for text measured at `measured`: its own height, up to the
    /// cap. A `ScrollView` is greedy, and capped with `maxHeight` alone it took all 220 points
    /// for "{}" in the feed, where a flexible timeline sits above the card (rule #18, F34).
    /// Before the first measurement the text reads as `unmeasuredArgumentsHeight`, so the first
    /// frame is the cap — never a zero-height box that jumps.
    static func argumentsHeight(measured: CGFloat) -> CGFloat {
        min(measured, argumentsMaxHeight)
    }

    /// The standing grant's button. "Always allow" rather than "Always allow this tool": the
    /// longer label needs 234 points alone, wider than the 168 a card has in the 200-point
    /// column, so no arrangement of the row could keep it on one line; the short one needs 154.
    /// The card's headline names the tool, and the tooltip says what the grant covers
    /// (the same words the server page's tool row uses for the same grant).
    static let alwaysAllowLabel = "Always allow"
    static let alwaysAllowHelp = "Always allow this tool, at the text the server publishes now"

    /// The grant the card's button row offers: "Always allow", with what it covers as its
    /// tooltip — `nil` where the request offers none (Manual, a planning phase). The value the
    /// card builds its row from, so which words and which tooltip the grant carries are a
    /// test's to read.
    static func grant(offerAlways: Bool) -> ApprovalGrant? {
        offerAlways ? ApprovalGrant(label: alwaysAllowLabel, help: alwaysAllowHelp) : nil
    }

    /// The card's one line naming the call: who, which tool — by the server's own title for it,
    /// once — and where. The model-facing `mcp__…` name is the header's tooltip.
    static func headline(roleName: String, request: MCPApprovalRequest) -> String {
        "\(roleName) wants to call \(request.toolTitle) on \(request.serverDisplayName)"
    }
}

// MARK: - Shared approval card helpers

nonisolated protocol ApprovalCardRequest: Identifiable {
    var stepID: String { get }
    var createdAt: Date { get }
}

extension BashApprovalRequest: ApprovalCardRequest {}
extension ComputerUseApprovalRequest: ApprovalCardRequest {}
extension MCPApprovalRequest: ApprovalCardRequest {}
extension MacOSApprovalRequest: ApprovalCardRequest {}

nonisolated enum ApprovalCardSupport {
    static func sortedRequests<Request: ApprovalCardRequest>(
        for taskID: Int,
        from all: [TaskStepKey: Request]
    ) -> [Request] {
        all.filter { $0.key.taskID == taskID }
            .map(\.value)
            .sorted { $0.createdAt < $1.createdAt }
    }

    @MainActor
    static func toggleAdvice(
        task: inout Task<Void, Never>?,
        cancel: @MainActor () -> Void,
        run: @escaping @MainActor () async -> Void
    ) {
        if task != nil {
            cancel()
            return
        }
        task = Task {
            await run()
        }
    }
}

struct ApprovalCardListView<Request: ApprovalCardRequest, Card: View>: View {
    let taskID: Int
    let requests: [TaskStepKey: Request]
    let roleDefinitions: [TeamRoleDefinition]
    var defaultRoleName: String? = nil
    @ViewBuilder let card: (Request, String) -> Card

    var body: some View {
        let sorted = ApprovalCardSupport.sortedRequests(for: taskID, from: requests)
        ForEach(sorted) { request in
            let roleName = roleDefinitions.first(where: { $0.id == request.stepID })?.name
                ?? defaultRoleName
                ?? request.stepID
            card(request, roleName)
        }
    }
}

struct ApprovalArgumentsBlock: View {
    let hasNoArguments: Bool
    let display: String
    let hadHidden: Bool
    let hiddenWarningText: String
    let maxHeight: CGFloat
    let measuredHeight: CGFloat
    let onMeasuredHeightChange: (CGFloat) -> Void
    var hasLeadingAccentWarning: Bool = false

    var body: some View {
        if hasNoArguments {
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
            if hadHidden {
                hiddenCharactersWarning
            }
            ScrollView {
                Text(display)
                    .font(Typography.monoCaption)
                    .foregroundStyle(Colors.textPrimary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { onMeasuredHeightChange($0) }
            }
            .frame(height: min(measuredHeight, maxHeight))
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
            Text(hiddenWarningText)
                .font(Typography.caption)
                .foregroundStyle(Colors.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(Spacing.xs)
        .padding(.leading, hasLeadingAccentWarning ? 2 : 0)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Colors.warningTint)
        .overlay(alignment: .leading) {
            if hasLeadingAccentWarning {
                Rectangle().fill(Colors.warning).frame(width: 2)
            }
        }
    }
}

struct ApprovalAskAIButton: View {
    let isLoading: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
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
}

struct ApprovalVerdictRow: View {
    let allowed: Bool
    let reason: String
    var explanation: String? = nil

    var body: some View {
        HStack(alignment: .top, spacing: Spacing.xs) {
            StatusGlyph(
                glyph: allowed ? TerminalGlyph.done : TerminalGlyph.failed,
                color: allowed ? Colors.success : Colors.error)
            if let explanation, !explanation.isEmpty {
                VStack(alignment: .leading, spacing: Spacing.xxs) {
                    Text(explanation)
                        .font(Typography.caption)
                        .foregroundStyle(Colors.textPrimary)
                        .lineLimit(4)
                        .fixedSize(horizontal: false, vertical: true)
                    reasonText
                }
            } else {
                reasonText
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var reasonText: some View {
        Text(reason)
            .font(Typography.caption)
            .foregroundStyle(Colors.textSecondary)
            .lineLimit(4)
            .fixedSize(horizontal: false, vertical: true)
    }
}

struct ApprovalCardSurface: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(Spacing.small)
            .padding(.leading, 2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Colors.surfaceElevated)
            .overlay(alignment: .leading) {
                Rectangle()
                    .fill(Colors.warning)
                    .frame(width: 2)
            }
    }
}

struct SingleDecisionApprovalAdviceView: View {
    let grant: ApprovalGrant?
    var allowLabel: String = "Allow"
    let onAllow: @MainActor () -> Void
    let onDeny: @MainActor () -> Void
    let onAlways: @MainActor () -> Void
    let fetchDecision: @MainActor () async -> (allowed: Bool, reason: String)?

    @State private var verdict: (allowed: Bool, reason: String)? = nil
    @State private var adviceResolvedEmpty = false
    @State private var adviceTask: Task<Void, Never>? = nil

    private var isLoading: Bool { adviceTask != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            ApprovalActionRow(
                grant: grant,
                allowLabel: allowLabel,
                onAllow: onAllow,
                onDeny: onDeny,
                onAlways: onAlways
            ) {
                ApprovalAskAIButton(isLoading: isLoading) { toggle() }
            }

            if adviceResolvedEmpty {
                Text("Nothing to review — the call was already resolved.")
                    .font(Typography.caption)
                    .foregroundStyle(Colors.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let verdict {
                ApprovalVerdictRow(allowed: verdict.allowed, reason: verdict.reason)
            }
        }
        .onDisappear { cancelAdvice() }
    }

    private func toggle() {
        ApprovalCardSupport.toggleAdvice(task: &adviceTask, cancel: cancelAdvice) {
            let result = await fetchDecision()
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

// MARK: - MCP approval card

/// One MCP call HELD awaiting a person's decision.
///
/// **The arguments ride whole, and that is the card's reason to exist.** Everything else here
/// describes the tool; this field is what is about to leave the machine, and the documented
/// exfiltration route for an external tool is an argument carrying more than the task needs.
/// Summarising it would make this a decision about a call the decider could not read.
///
/// The annotation chips are the SERVER's claims, shown as such — and the spec's defaults, where
/// it said nothing, shown as what the app assumes (`MCPAnnotationChipsView`, the review sheet's
/// own rendering): `read-only` here means the server described the tool that way, and the
/// arguments beside it are how a person weighs it.
private struct MCPApprovalCard: View {
    let taskID: Int
    let request: MCPApprovalRequest
    let roleName: String

    @Environment(NTMSOrchestrator.self) private var store
    /// The arguments text's own height, measured. Starts as the policy's unmeasured value, so
    /// the first frame draws the cap rather than a zero-height box (rule #18).
    @State private var argumentsHeight: CGFloat = MCPApprovalCardText.unmeasuredArgumentsHeight

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            header

            if !request.toolDescription.isEmpty {
                Text(request.toolDescription)
                    .font(Typography.caption)
                    .foregroundStyle(Colors.textSecondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let transferNote = request.crossServerTransferNote {
                crossServerTransferWarning(transferNote)
            }

            let shown = request.argumentsDisplay
            ApprovalArgumentsBlock(
                hasNoArguments: request.hasNoArguments,
                display: shown.display,
                hadHidden: shown.hadHidden,
                hiddenWarningText: "These arguments contain invisible or direction-changing characters. "
                    + "They are shown below as \\u{…} and will be sent as written.",
                maxHeight: MCPApprovalCardText.argumentsMaxHeight,
                measuredHeight: argumentsHeight,
                onMeasuredHeightChange: { argumentsHeight = $0 }
            )
            chips

            SingleDecisionApprovalAdviceView(
                grant: MCPApprovalCardText.grant(offerAlways: request.offerAlways),
                onAllow: { resolve(.allow) },
                onDeny: { resolve(.deny) },
                onAlways: { resolve(.alwaysAllow) },
                fetchDecision: {
                    let decision = await store.requestMCPJudgeAdvice(
                        taskID: taskID, stepID: request.stepID, callKey: request.callKey)
                    return decision.map { (allowed: $0.allowed, reason: $0.reason) }
                }
            )
            .id(request.createdAt)
        }
        .modifier(ApprovalCardSurface())
    }

    /// The tool is named once, by the server's own title for it; the `mcp__…` name the model
    /// wrote is the tooltip. The chips row used to repeat it.
    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.xxs) {
            Image(systemName: "server.rack")
                .foregroundStyle(Colors.warning)
                .accessibilityHidden(true)
            Text(MCPApprovalCardText.headline(roleName: roleName, request: request))
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(Typography.termSm.weight(.semibold))
        .foregroundStyle(Colors.textPrimary)
        .help(request.toolName)
    }

    private func crossServerTransferWarning(_ note: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.xs) {
            StatusGlyph(glyph: TerminalGlyph.review, color: Colors.warning)
            Text(note)
                .font(Typography.caption)
                .foregroundStyle(Colors.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(Spacing.xs)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Colors.warningTint)
    }

    /// The same reading the review sheet shows for the tool, and on a server the person has
    /// not marked trusted, a note that the claims are the server's own — drawn in the claims'
    /// own row, right after the last of them. Until 2026-10-28 it sat beside the whole block,
    /// mid-card or at its far right.
    private var chips: some View {
        MCPAnnotationChipsView(chips: request.annotationChips, claimNote: request.claimNote)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Async, unlike its two sibling gates: `.alwaysAllow` records the standing grant through
    /// the server's own connection BEFORE the call is released.
    private func resolve(_ choice: MCPApprovalChoice) {
        Task {
            await store.resolveMCPApproval(
                taskID: taskID, stepID: request.stepID, callKey: request.callKey, choice: choice)
        }
    }
}

#Preview("MCP Approval — Cross-Server & Headers") {
    @Previewable @State var store = PreviewStore.make()
    let previewDate = Calendar.current.date(
        from: DateComponents(year: 2026, month: 12, day: 7, hour: 22, minute: 30)
    ) ?? Date()
    let request = MCPApprovalRequest(
        taskID: 1,
        stepID: "software_engineer",
        callKey: "preview-mcp-1",
        toolName: "mcp__linear__create_issue",
        serverSlug: "linear",
        serverDisplayName: "Linear",
        toolTitle: "Create Issue",
        toolDescription: "Creates a tracked issue in the specified team project.",
        outgoing: MCPDynamicTool.OutgoingCall(
            arguments: .object([
                "team": .string("CORE"),
                "title": .string("Tighten approval card header contrast"),
                "priority": .int(2),
            ]),
            headerParameters: [
                "X-Workspace": "prod-eu",
                "X-Actor": "supervisor-gate",
            ]
        ),
        annotations: MCPToolAnnotations(
            title: "Create Issue",
            stated: [.readOnly: false, .openWorld: true]
        ),
        serverTrusted: false,
        pinHash: "sha256:preview01",
        offerAlways: true,
        priorServerNames: ["GitHub"],
        createdAt: previewDate
    )
    MCPApprovalCard(taskID: 1, request: request, roleName: "Software Engineer")
        .environment(store)
        .padding(Spacing.medium)
        .frame(width: 480)
        .background(Colors.surfacePrimary)
        .fontDesign(.monospaced)
}
