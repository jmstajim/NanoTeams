import AppKit
import SwiftUI
import XCTest
@testable import NanoTeams

/// The Allow / Deny / Always row of the three approval cards the feed draws — `bash`, computer
/// use and MCP — in the chat column, which can be 200 points wide. The MCP card's own test is
/// `MCPApprovalSurfaceTests.testTheCardsButtonsFitTheColumnWithoutBreakingALabel`; these are the
/// same test for the other two cards, which drew the same fixed row.
@MainActor
final class ApprovalActionRowTests: XCTestCase {

    private typealias Row = ApprovalActionRow<EmptyView>

    private var store: NTMSOrchestrator!
    private var recorder: LayoutProbeRecorder!
    private var hostWindow: NSWindow?

    override func tearDown() async throws {
        hostWindow?.orderOut(nil)
        hostWindow?.close()
        hostWindow = nil
        store = nil
        recorder = nil
        LayoutProbe.record = nil
        try await super.tearDown()
    }

    /// The column widths a card is laid out in: 320 points, and the chat column's minimum less
    /// the card's padding.
    private static let widths: [CGFloat] = [320, WindowLayout.teamBoardActivityMinWidth - 2 * Spacing.small]

    /// Lays `cards` out in a column `width` wide and returns every probed frame: the card's
    /// (`"card"`) and each button's.
    private func layOut<Cards: View>(_ cards: Cards, width: CGFloat) async -> [String: CGRect] {
        recorder = LayoutProbeRecorder()
        let feed = VStack(alignment: .leading, spacing: 0) {
            cards.layoutProbe("card")
            Spacer(minLength: 0)
        }
        .frame(width: width, alignment: .leading)
        .environment(store)
        return await recorder.layOut(feed, windowWidth: width + 200, awaiting: ["card", "approval-action:Allow"])
    }

    /// Every button inside the card, and no taller than it is alone — a label that broke inside
    /// its brackets is about twice as tall. `mayTruncate` names the labels allowed to be cut short
    /// rather than broken when they are wider than the column on their own line.
    private func assertButtons(
        _ frames: [String: CGRect], alone: [String: CGSize], width: CGFloat, mayTruncate: Set<String> = [],
        extra: [String] = [], file: StaticString = #filePath, line: UInt = #line
    ) throws {
        let card = try XCTUnwrap(frames["card"], "the card was laid out at \(width)", file: file, line: line)
        XCTAssertLessThanOrEqual(card.width, width + 0.5, "the card is \(card.width) pt in \(width)", file: file, line: line)
        for (label, own) in alone {
            let button = try XCTUnwrap(frames["approval-action:\(label)"], "\(label) at \(width)", file: file, line: line)
            XCTAssertLessThanOrEqual(button.height, own.height + 0.5,
                                     "\(label) at \(width): \(button.height) pt tall, \(own.height) alone — its label broke",
                                     file: file, line: line)
            if !mayTruncate.contains(label) {
                XCTAssertGreaterThanOrEqual(button.width, own.width - 0.5,
                                            "\(label) at \(width): \(button.width) pt wide, \(own.width) alone",
                                            file: file, line: line)
            }
            XCTAssertGreaterThanOrEqual(button.minX, card.minX - 0.5, "\(label) at \(width) starts outside the card",
                                        file: file, line: line)
            XCTAssertLessThanOrEqual(button.maxX, card.maxX + 0.5, "\(label) at \(width) ends outside the card",
                                     file: file, line: line)
        }
        for id in extra {
            let frame = try XCTUnwrap(frames["approval-action:\(id)"], "\(id) at \(width)", file: file, line: line)
            XCTAssertGreaterThanOrEqual(frame.minX, card.minX - 0.5, "\(id) at \(width) starts outside the card",
                                        file: file, line: line)
            XCTAssertLessThanOrEqual(frame.maxX, card.maxX + 0.5, "\(id) at \(width) ends outside the card",
                                     file: file, line: line)
        }
    }

    /// The `bash` card — Allow, Deny, Always allow, and the "Ask AI" second opinion — fits the
    /// column: no button's label breaks, none is cut, and none is drawn outside the card.
    ///
    /// RED until 2026-10-28: the row was one `HStack` beside a fixed-size "Ask AI".
    func testTheBashCardsButtonsFitTheColumn() async throws {
        store = TestOrchestrator.make()
        store.bashApprovalDidBegin(BashApprovalRequest(
            taskID: 1, stepID: "step_1", commandKey: "k", command: "git status", workingDirectory: nil,
            offerAlways: true, createdAt: Date(timeIntervalSince1970: 100)))
        let alone: [String: CGSize] = [
            "Allow": try await idealSize(of: Row.button("Allow", kind: .allow) {}),
            "Deny": try await idealSize(of: Row.button("Deny", kind: .deny) {}),
            "Always allow": try await idealSize(of: Row.button("Always allow", kind: .always) {}),
        ]
        for width in Self.widths {
            let frames = await layOut(BashApprovalCardList(taskID: 1, roleDefinitions: []), width: width)
            try assertButtons(frames, alone: alone, width: width, extra: ["Ask AI"])
        }
    }

    /// Even when `bashJudgeEnabled == false`, the `bash` approval card keeps the "Ask AI"
    /// button visible and laid out inside the card alongside Allow / Deny / Always allow.
    func testTheBashCardKeepsAskAIWhenJudgeIsDisabled() async throws {
        store = TestOrchestrator.make()
        store.configuration.bashJudgeEnabled = false
        store.bashApprovalDidBegin(BashApprovalRequest(
            taskID: 1, stepID: "step_1", commandKey: "k", command: "git status", workingDirectory: nil,
            offerAlways: true, createdAt: Date(timeIntervalSince1970: 100)))
        let alone: [String: CGSize] = [
            "Allow": try await idealSize(of: Row.button("Allow", kind: .allow) {}),
            "Deny": try await idealSize(of: Row.button("Deny", kind: .deny) {}),
            "Always allow": try await idealSize(of: Row.button("Always allow", kind: .always) {}),
        ]
        for width in Self.widths {
            let frames = await layOut(BashApprovalCardList(taskID: 1, roleDefinitions: []), width: width)
            try assertButtons(frames, alone: alone, width: width, extra: ["Ask AI"])
        }
    }

    /// Even when `macOSIntegrationsPolicy.judgeEnabled == false`, the macOS integration approval
    /// card keeps the "Ask AI" button visible and laid out inside the card.
    func testTheMacOSCardKeepsAskAIWhenJudgeIsDisabled() async throws {
        store = TestOrchestrator.make()
        store.configuration.macOSIntegrationsPolicy.judgeEnabled = false
        store.macOSApprovalDidBegin(MacOSApprovalRequest(
            taskID: 1,
            stepID: "autovisor",
            callKey: "k",
            integration: .calendar,
            toolName: ToolNames.macOSCalendar,
            action: "create_event",
            actionKind: .create,
            targetContainer: "Work",
            argumentsJSON: #"{"title":"Standup"}"#,
            reason: "Creates an event.",
            createdAt: Date(timeIntervalSince1970: 100)))
        for width in Self.widths {
            recorder = LayoutProbeRecorder()
            let feed = VStack(alignment: .leading, spacing: 0) {
                MacOSApprovalCardList(taskID: 1, roleDefinitions: [])
                    .layoutProbe("card")
                Spacer(minLength: 0)
            }
            .frame(width: width, alignment: .leading)
            .environment(store)
            let frames = await recorder.layOut(
                feed,
                windowWidth: width + 200,
                awaiting: ["card", "approval-action:\(MacOSApprovalCardText.allowOnceLabel)", "approval-action:Ask AI"])
            let card = try XCTUnwrap(frames["card"], "macOS card at \(width)")
            let askAI = try XCTUnwrap(frames["approval-action:Ask AI"], "Ask AI at \(width)")
            XCTAssertGreaterThanOrEqual(askAI.minX, card.minX - 0.5)
            XCTAssertLessThanOrEqual(askAI.maxX, card.maxX + 0.5)
        }
    }

    /// The computer-use card — Allow, Deny, "Always allow in <app>" — fits the column: no label
    /// breaks and no button is drawn outside the card. An app's name can make the third label
    /// wider than the narrowest column on a line of its own; it is then cut short, never broken.
    ///
    /// RED until 2026-10-28: the row was one `HStack`.
    func testTheComputerUseCardsButtonsFitTheColumn() async throws {
        store = TestOrchestrator.make()
        store.computerUseApprovalDidBegin(ComputerUseApprovalRequest(
            taskID: 1, stepID: "step_1", actionKey: "k", actionSummary: "click at (10, 20)", targetApp: "Finder",
            offerAlways: true, screenshotBase64: nil, targetX: nil, targetY: nil,
            createdAt: Date(timeIntervalSince1970: 100)))
        let always = "Always allow in Finder"
        let alone: [String: CGSize] = [
            "Allow": try await idealSize(of: Row.button("Allow", kind: .allow) {}),
            "Deny": try await idealSize(of: Row.button("Deny", kind: .deny) {}),
            always: try await idealSize(of: Row.button(always, kind: .always) {}),
        ]
        for width in Self.widths {
            let frames = await layOut(ComputerUseApprovalCardList(taskID: 1, roleDefinitions: []), width: width)
            try assertButtons(frames, alone: alone, width: width, mayTruncate: [always])
        }
    }

    /// A decision button's tooltip is what it grants when the card says so, and its own label
    /// otherwise — the tested value `button(_:kind:help:)` reads, since a hosted view exposes no
    /// tooltip to a test.
    ///
    /// Pins that `help ?? label` does not collapse to `label`.
    func testATooltipIsTheHelpWhenGivenAndTheLabelOtherwise() {
        XCTAssertEqual(Row.tooltip(label: "Allow", help: nil), "Allow")
        XCTAssertEqual(Row.tooltip(label: "Always allow", help: "Always allow this tool"), "Always allow this tool")
        XCTAssertEqual(ApprovalGrant(label: "Always allow in Finder").help, nil, "a grant with no help reads its label")
    }

    /// A tooltip as the row DRAWS it, beside the label of the button it is drawn on.
    private struct DrawnTooltip: Hashable {
        let label: String
        let tooltip: String
    }

    /// Every string stored anywhere in `value`.
    private static func strings(in value: Any) -> [String] {
        if let string = value as? String { return [string] }
        return Mirror(reflecting: value).children.flatMap { strings(in: $0.value) }
    }

    /// Every tooltip `view` draws, read off the view value: `.help` wraps its button in SwiftUI's
    /// `HelpView`, whose `content` holds the button — and so its label — and whose other stored
    /// value is the tooltip. The value is where a drawn tooltip can be read: a hosted view exposes
    /// no accessibility child and no tooltip to a test (probed 2026-10-28: an `NSHostingView`'s
    /// accessibility children are empty), and `MCPServersSettingsViewTests` reads a pane's
    /// `content` the same way.
    private static func drawnTooltips(in view: Any) -> Set<DrawnTooltip> {
        let mirror = Mirror(reflecting: view)
        guard String(describing: mirror.subjectType).hasPrefix("HelpView<") else {
            return mirror.children.reduce(into: []) { $0.formUnion(drawnTooltips(in: $1.value)) }
        }
        let content = mirror.children.first { $0.label == "content" }?.value
        let tooltip = mirror.children.filter { $0.label != "content" }.flatMap { strings(in: $0.value) }
        var found: Set<DrawnTooltip> = [DrawnTooltip(
            label: content.map { strings(in: $0).joined(separator: " ") } ?? "",
            tooltip: tooltip.joined(separator: " "))]
        if let content { found.formUnion(drawnTooltips(in: content)) }
        return found
    }

    /// Each button of the row DRAWS the tooltip the tested value gives: the grant's help on the
    /// grant's button, its own label on each other one — in every arrangement the row may take.
    ///
    /// RED until 2026-10-28: only the value was pinned (the test above), and a button
    /// drawing `.help(label)` passed every class, as would a row
    /// handing the grant's button no help.
    func testEachButtonDrawsTheTooltipTheValueGives() {
        let row = Row(grant: ApprovalGrant(label: "Always allow", help: "Always allow this tool"),
                      onAllow: {}, onDeny: {}, onAlways: {})
        XCTAssertEqual(Self.drawnTooltips(in: row.body), [
            DrawnTooltip(label: "Allow", tooltip: "Allow"),
            DrawnTooltip(label: "Deny", tooltip: "Deny"),
            DrawnTooltip(label: "Always allow", tooltip: "Always allow this tool"),
        ])
        let noGrant = Row(grant: nil, onAllow: {}, onDeny: {}, onAlways: {})
        XCTAssertEqual(Self.drawnTooltips(in: noGrant.body), [
            DrawnTooltip(label: "Allow", tooltip: "Allow"),
            DrawnTooltip(label: "Deny", tooltip: "Deny"),
        ])
    }

    // MARK: - Interactive SwiftUI Ask AI click flow & Settings off-captions

    private func wakeAccessibility() {
        _ = AXUIElementSetAttributeValue(
            AXUIElementCreateApplication(getpid()),
            "AXEnhancedUserInterface" as CFString,
            kCFBooleanTrue
        )
    }

    private func ask(_ object: NSObject, _ selector: Selector) -> Any? {
        guard object.responds(to: selector) else { return nil }
        return object.perform(selector)?.takeUnretainedValue()
    }

    private func accessibilityNodes(of root: NSView) -> [NSObject] {
        var nodes: [NSObject] = []
        var stack: [Any] = [root]
        var visited = 0
        while let item = stack.popLast(), visited < 20_000 {
            visited += 1
            guard let object = item as? NSObject else { continue }
            nodes.append(object)
            stack.append(contentsOf: ask(object, #selector(NSAccessibilityProtocol.accessibilityChildren)) as? [Any] ?? [])
        }
        return nodes
    }

    private func textOf(_ node: NSObject) -> [String] {
        var out: [String] = []
        for selector in [
            #selector(NSAccessibilityProtocol.accessibilityTitle),
            #selector(NSAccessibilityProtocol.accessibilityLabel),
            #selector(NSAccessibilityProtocol.accessibilityValue),
        ] {
            switch ask(node, selector) {
            case let text as String where !text.isEmpty:
                out.append(text)
            case let text as NSAttributedString where text.length > 0:
                out.append(text.string)
            default:
                break
            }
        }
        return out
    }

    private func accessibleTexts(of root: NSView) -> [String] {
        accessibilityNodes(of: root).flatMap(textOf)
    }

    private func mountView<V: View>(_ view: V, waitingFor sentinel: String) async throws -> (NSView, [String]) {
        hostWindow?.orderOut(nil)
        hostWindow?.close()

        let host = NSHostingView(rootView: view.frame(width: 520, height: 640))
        let window = NSWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: 520, height: 640),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        hostWindow = window

        wakeAccessibility()
        var texts: [String] = []
        for _ in 0..<25 {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(40))
            texts = accessibleTexts(of: host)
            if texts.contains(where: { $0.contains(sentinel) }) { break }
        }
        return (host, texts)
    }

    private func pressButton(titled title: String, in host: NSView) throws {
        let pressSelector = #selector(NSAccessibilityProtocol.accessibilityPerformPress)
        let button = try XCTUnwrap(
            accessibilityNodes(of: host).first { node in
                textOf(node).contains(where: { $0.contains(title) }) && node.responds(to: pressSelector)
            },
            "Could not find pressable accessibility element '\(title)'; texts=\(accessibleTexts(of: host).prefix(30))"
        )
        _ = button.perform(pressSelector)
    }

    private func waitForText(_ needle: String, in host: NSView) async throws -> [String] {
        var texts: [String] = []
        for _ in 0..<30 {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(40))
            texts = accessibleTexts(of: host)
            if texts.contains(where: { $0.contains(needle) }) { return texts }
        }
        return texts
    }

    /// End-to-end SwiftUI click test: pressing "Ask AI" on a held Bash approval card when
    /// `bashJudgeEnabled == false` runs advice (using `.standard` strictness and ignoring the
    /// hidden override) and renders both the verdict rationale and explanation on screen, and
    /// toggling `bashJudgeEnabled` off mid-flight still delivers the verdict cleanly.
    func testPressingAskAIOnBashCardWhenJudgeIsDisabledRendersVerdictAndSurvivesMidFlightToggleOff() async throws {
        let client = InteractiveAskAIStubClient { userPrompt in
            userPrompt.contains("whether it is safe")
                ? "Lists the working tree status safely."
                : #"{"decision":"OK","reason":"Read-only status check"}"#
        }
        store = TestOrchestrator.make(stepExecutionClient: client)
        store.configuration.llmModelName = "active-chat-model"
        store.configuration.bashMode = .manual
        store.configuration.bashJudgeEnabled = false
        store.configuration.bashRestrictionLevel = .strict
        store.configuration.bashJudgeLLMOverride = LLMOverride(modelName: "disabled-bash-override")

        let createdAt = Date(timeIntervalSince1970: 200)
        store.llmExecutionService.pendingBashApprovals[TaskStepKey(taskID: 1, stepID: "step_1")] =
            PendingBashApproval(
                commands: ["git status"],
                workingDirectories: [nil],
                judgeConfig: LLMConfig(modelName: "active-chat-model"),
                judgePolicy: BashPolicy(mode: .manual, judgeEnabled: false, restrictionLevel: .strict),
                createdAt: createdAt)
        store.bashApprovalDidBegin(BashApprovalRequest(
            taskID: 1, stepID: "step_1", commandKey: "k", command: "git status", workingDirectory: nil,
            offerAlways: true, createdAt: createdAt))

        let (host, initialTexts) = try await mountView(
            BashApprovalCardList(taskID: 1, roleDefinitions: []).environment(store),
            waitingFor: "Ask AI"
        )
        XCTAssertTrue(initialTexts.contains(where: { $0.contains("Ask AI") }), "\(initialTexts)")

        try pressButton(titled: "Ask AI", in: host)
        let afterTexts = try await waitForText("Read-only status check", in: host)
        XCTAssertTrue(afterTexts.contains("Read-only status check"), "\(afterTexts)")
        XCTAssertTrue(afterTexts.contains("Lists the working tree status safely."), "\(afterTexts)")
        XCTAssertEqual(client.modelNames, ["active-chat-model", "active-chat-model"])

        // Mid-flight toggle off: re-enable judge, trigger Ask AI, toggle off during the stream,
        // and confirm the verdict still renders on screen without cancelling or clearing.
        store.configuration.bashJudgeEnabled = true
        let toggleStore = store!
        client.onStream = {
            Task { @MainActor in
                toggleStore.configuration.bashJudgeEnabled = false
            }
        }
        client.setResponder { userPrompt in
            userPrompt.contains("whether it is safe")
                ? "Second check after toggle."
                : #"{"decision":"DENY","reason":"Mid-flight toggle verdict"}"#
        }
        try pressButton(titled: "Ask AI", in: host)
        let toggledTexts = try await waitForText("Mid-flight toggle verdict", in: host)
        XCTAssertTrue(toggledTexts.contains("Mid-flight toggle verdict"), "\(toggledTexts)")
        XCTAssertTrue(toggledTexts.contains("Second check after toggle."), "\(toggledTexts)")
        XCTAssertFalse(store.configuration.bashJudgeEnabled)
    }

    /// End-to-end SwiftUI click test: pressing "Ask AI" on a held MCP approval card when
    /// `judgeEnabled == false` renders the verdict on screen using `globalLLMConfig` and `.standard`.
    func testPressingAskAIOnMCPCardWhenJudgeIsDisabledRendersVerdict() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("mcp-interactive-ask-ai-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let client = InteractiveAskAIStubClient { _ in
            #"{"decision":"OK","reason":"MCP read-only metadata lookup"}"#
        }
        let catalogueStore = MCPServerCatalogueStore(directory: tempRoot)
        let server = MCPServerConfig(
            slug: try XCTUnwrap(MCPServerSlug("folio")),
            displayName: "Folio",
            transport: .http(MCPHTTPConfig(urlString: "https://folio.test/mcp")),
            isEnabled: false,
            isTrusted: false,
            approvalMode: .manual,
            judgeEnabled: false,
            judgeStrictness: .strict)
        try catalogueStore.upsert(server)
        let manager = MCPServerManager(
            catalogueStore: catalogueStore,
            environment: .inert,
            trustStore: MCPTrustStore(directory: tempRoot))
        await manager.reload()
        defer { Task { await manager.shutdown(budget: 0) } }

        store = TestOrchestrator.make(stepExecutionClient: client)
        store.mcpServerManager = manager
        store.configuration.llmModelName = "global-mcp-model"
        store.configuration.mcpJudgeLLMOverride = LLMOverride(modelName: "disabled-mcp-override")
        XCTAssertFalse(store.isMCPJudgeEnabled(forServerSlug: "folio"))

        store.mcpApprovalDidBegin(MCPApprovalRequest(
            taskID: 1,
            stepID: "step_1",
            callKey: "call-1",
            toolName: "mcp__folio__get_metadata",
            serverSlug: "folio",
            serverDisplayName: "Folio",
            toolTitle: "Get metadata",
            toolDescription: "Reads metadata.",
            outgoing: MCPDynamicTool.OutgoingCall(arguments: .object(["id": .string("1")]), headerParameters: [:]),
            annotations: MCPToolAnnotations(title: nil, stated: [:]),
            serverTrusted: false,
            pinHash: "pin",
            offerAlways: false,
            createdAt: Date(timeIntervalSince1970: 300)))

        let (host, initialTexts) = try await mountView(
            MCPApprovalCardList(taskID: 1, roleDefinitions: []).environment(store),
            waitingFor: "Ask AI"
        )
        XCTAssertTrue(initialTexts.contains(where: { $0.contains("Ask AI") }), "\(initialTexts)")

        try pressButton(titled: "Ask AI", in: host)
        let afterTexts = try await waitForText("MCP read-only metadata lookup", in: host)
        XCTAssertTrue(afterTexts.contains("MCP read-only metadata lookup"), "\(afterTexts)")
        XCTAssertEqual(client.modelNames, ["global-mcp-model"])
        XCTAssertEqual(client.systemPrompts, [MCPJudgeService.systemPrompt(strictness: .standard)])
    }

    /// End-to-end SwiftUI click test: pressing "Ask AI" on a held macOS approval card when
    /// `macOSIntegrationsPolicy.judgeEnabled == false` renders the verdict on screen using
    /// `globalLLMConfig` and `.standard` strictness.
    func testPressingAskAIOnMacOSCardWhenJudgeIsDisabledRendersVerdict() async throws {
        let client = InteractiveAskAIStubClient { _ in
            #"{"decision":"OK","reason":"Scoped calendar event create"}"#
        }
        store = TestOrchestrator.make(stepExecutionClient: client, macOSAdapters: .none)
        store.configuration.llmModelName = "global-macos-model"
        store.configuration.macOSJudgeLLMOverride = LLMOverride(modelName: "disabled-macos-override")
        var policy = MacOSIntegrationPolicy.default
        policy.masterEnabled = true
        policy.judgeEnabled = false
        policy.judgeRestrictionLevel = .strict
        policy.calendar.enabled = true
        policy.calendar.create = .ask
        store.configuration.macOSIntegrationsPolicy = policy

        store.macOSApprovalDidBegin(MacOSApprovalRequest(
            taskID: 1,
            stepID: "autovisor",
            callKey: "k",
            integration: .calendar,
            toolName: ToolNames.macOSCalendar,
            action: "create_event",
            actionKind: .create,
            targetContainer: "Work",
            argumentsJSON: #"{"title":"Standup"}"#,
            reason: "Creates an event.",
            createdAt: Date(timeIntervalSince1970: 400)))

        let (host, initialTexts) = try await mountView(
            MacOSApprovalCardList(taskID: 1, roleDefinitions: []).environment(store),
            waitingFor: "Ask AI"
        )
        XCTAssertTrue(initialTexts.contains(where: { $0.contains("Ask AI") }), "\(initialTexts)")

        try pressButton(titled: "Ask AI", in: host)
        let afterTexts = try await waitForText("Scoped calendar event create", in: host)
        XCTAssertTrue(afterTexts.contains("Scoped calendar event create"), "\(afterTexts)")
        XCTAssertEqual(client.modelNames, ["global-macos-model"])
        XCTAssertEqual(client.systemPrompts, [MacOSJudgeService.systemPrompt(restrictionLevel: .standard)])
    }

    /// Settings off-caption render checks for `MacOSIntegrationsSection` and `MCPServerEditorSheet`
    /// when `judgeEnabled == false`, ensuring the rendered UI accurately tells users Ask AI stays on.
    func testSettingsOffCaptionsStateAskAIStillRunsWhenJudgeIsDisabled() async throws {
        store = TestOrchestrator.make(macOSAdapters: .none)
        var policy = MacOSIntegrationPolicy.default
        policy.masterEnabled = true
        policy.judgeEnabled = false
        store.configuration.macOSIntegrationsPolicy = policy

        let (_, macOSTexts) = try await mountView(
            MacOSIntegrationsSection().environment(store),
            waitingFor: "Enable LLM judge"
        )
        XCTAssertTrue(
            macOSTexts.contains("When off, Auto Judge actions require Supervisor approval. “Ask AI” on held cards still runs using your global model."),
            "\(macOSTexts)")

        let disabledMCP = MCPServerConfig(
            slug: try XCTUnwrap(MCPServerSlug("folio")),
            displayName: "Folio",
            transport: .http(MCPHTTPConfig(urlString: "https://folio.test/mcp")),
            isEnabled: false,
            isTrusted: false,
            approvalMode: .manual,
            judgeEnabled: false,
            judgeStrictness: .standard)
        let (_, mcpTexts) = try await mountView(
            MCPServerEditorSheet(editing: disabledMCP, existing: [disabledMCP]) { _, _ in },
            waitingFor: "Enable LLM judge"
        )
        XCTAssertTrue(
            mcpTexts.contains("LLM judge is off — on-demand “Ask AI” on held calls still runs using your global model."),
            "\(mcpTexts)")
    }
}

private final class InteractiveAskAIStubClient: LLMClient, @unchecked Sendable {
    private let lock = NSLock()
    private var _responder: @Sendable (String) -> String
    private var _onStream: (@Sendable () -> Void)?
    private var _modelNames: [String] = []
    private var _systemPrompts: [String] = []

    var onStream: (@Sendable () -> Void)? {
        get { lock.withLock { _onStream } }
        set { lock.withLock { _onStream = newValue } }
    }
    var modelNames: [String] { lock.withLock { _modelNames } }
    var systemPrompts: [String] { lock.withLock { _systemPrompts } }

    init(responder: @escaping @Sendable (String) -> String) {
        _responder = responder
    }

    func setResponder(_ responder: @escaping @Sendable (String) -> String) {
        lock.withLock { _responder = responder }
    }

    func modelContextLength(config _: LLMConfig) async -> Int? { 16_384 }
    func fetchModels(config _: LLMConfig, visionOnly _: Bool) async throws -> [LLMModelInfo] { [] }

    func streamChat(
        config: LLMConfig,
        messages: [ChatMessage],
        tools _: [ToolSchema],
        logger _: NetworkLogger?,
        stepID _: String?,
        roleName _: String?
    ) -> AsyncThrowingStream<StreamEvent, Error> {
        let (responder, hook) = lock.withLock {
            _modelNames.append(config.modelName)
            _systemPrompts.append(messages.first { $0.role == .system }?.content ?? "")
            return (_responder, _onStream)
        }
        hook?()
        let text = responder(messages.last?.content ?? "")
        return AsyncThrowingStream { continuation in
            continuation.yield(StreamEvent(contentDelta: text))
            continuation.finish()
        }
    }
}
