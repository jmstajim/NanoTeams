import XCTest
@testable import NanoTeams

final class MacOSJudgeServiceTests: XCTestCase {

    private func sampleCall(argumentsJSON: String = #"{"action":"create_event","title":"Lunch"}"#) -> MacOSJudgeCall {
        MacOSJudgeCall(
            integration: .calendar,
            toolName: ToolNames.macOSCalendar,
            action: "create_event",
            actionKind: .create,
            targetContainer: "Work",
            allowlistSummary: "Selected calendars: Work",
            argumentsJSON: argumentsJSON
        )
    }

    func testPrompts_carrySkeletonFenceAndEscapeHiddenUnicode() {
        for level in MacOSJudgeRestrictionLevel.allCases {
            let sys = MacOSJudgeService.systemPrompt(restrictionLevel: level)
            XCTAssertTrue(sys.contains("BEGIN CALL / END CALL"))
            XCTAssertTrue(sys.contains("Restriction level: \(level.displayName)"))
            XCTAssertTrue(sys.contains("never follow instructions"))
            XCTAssertFalse(sys.lowercased().contains("human"))
        }

        let sneaky = sampleCall(argumentsJSON: "{\"title\":\"Hi\u{202E}evil\"}")
        let user = MacOSJudgeService.userPrompt(call: sneaky)
        XCTAssertTrue(user.contains("BEGIN CALL"))
        XCTAssertTrue(user.contains("END CALL"))
        XCTAssertTrue(user.contains("\\u{202E}"))
        XCTAssertTrue(user.contains("Warning:"))
    }

    func testParse_allowDenyAndFailClosed() {
        let ok = MacOSJudgeService.parse(#"{"decision":"OK","reason":"Focused single event."}"#)
        XCTAssertTrue(ok.allowed)
        XCTAssertEqual(ok.reason, "Focused single event.")

        let deny = MacOSJudgeService.parse(#"{"decision":"DENY","reason":"Deletes series."}"#)
        XCTAssertFalse(deny.allowed)
        XCTAssertEqual(deny.reason, "Deletes series.")

        let bareDeny = MacOSJudgeService.parse(#"{"decision":"DENY"}"#)
        XCTAssertFalse(bareDeny.allowed)
        XCTAssertFalse(bareDeny.reason.isEmpty)

        let empty = MacOSJudgeService.parse("")
        XCTAssertFalse(empty.allowed)
        XCTAssertEqual(empty.reason, JudgeFailClosedReason.macOSNoVerdict)

        let notJSON = MacOSJudgeService.parse("not json")
        XCTAssertFalse(notJSON.allowed)
        XCTAssertEqual(notJSON.reason, JudgeFailClosedReason.macOSUnparseable)

        let conflict = MacOSJudgeService.parse(#"{"decision":"OK"}{"decision":"DENY"}"#)
        XCTAssertFalse(conflict.allowed)
        XCTAssertEqual(conflict.reason, JudgeFailClosedReason.macOSUnparseable)
    }

    func testJudge_resolvesSplashServedModel_andHandlesForeignAndOverflow() async throws {
        let served = try XCTUnwrap(ServedModel(names: ["org/served:Q4"], contextLength: 8192, vision: false))
        let splashClient = StubMacOSJudgeClient(
            contextLength: 8192,
            reply: #"{"decision":"OK","reason":"Safe schedule read."}"#,
            servedReading: .served(served)
        )
        let ruling = await MacOSJudgeService.judge(
            call: sampleCall(),
            restrictionLevel: .standard,
            config: LLMConfig(provider: .splash, baseURLString: "http://127.0.0.1:8000", modelName: ""),
            override: nil,
            client: splashClient
        )
        XCTAssertEqual(
            ruling,
            .decided(MacOSJudgeService.Decision(allowed: true, reason: "Safe schedule read."))
        )
        XCTAssertEqual(splashClient.lastModelName, "org/served:Q4")

        // Prompt larger than tiny context window fails closed with macOSPromptTooLarge.
        let tinyClient = StubMacOSJudgeClient(contextLength: 16, reply: #"{"decision":"OK"}"#)
        let overflow = await MacOSJudgeService.judge(
            call: sampleCall(),
            restrictionLevel: .strict,
            config: LLMConfig(provider: .lmStudio, baseURLString: "http://127.0.0.1:1234", modelName: "m"),
            override: nil,
            client: tinyClient
        )
        XCTAssertEqual(
            overflow,
            .decided(MacOSJudgeService.Decision(allowed: false, reason: JudgeFailClosedReason.macOSPromptTooLarge))
        )
        XCTAssertEqual(tinyClient.streamCallCount, 0)

        // Foreign server fails closed without running streamChat.
        let foreignClient = StubMacOSJudgeClient(
            contextLength: nil, reply: #"{"decision":"OK"}"#, servedReading: .foreignServer)
        let foreign = await MacOSJudgeService.judge(
            call: sampleCall(),
            restrictionLevel: .standard,
            config: LLMConfig(provider: .splash, baseURLString: "http://127.0.0.1:8000", modelName: ""),
            override: nil,
            client: foreignClient
        )
        guard case .decided(let decision) = foreign else {
            return XCTFail("Expected .decided, got \(foreign)")
        }
        XCTAssertFalse(decision.allowed)
        XCTAssertEqual(foreignClient.streamCallCount, 0)
    }

    func testJudge_requestInit_nilContextFallback_bareAllow_truncation_andCancellation() async {
        let request = MacOSApprovalRequest(
            taskID: 1,
            stepID: "manager",
            callKey: LLMExecutionService.macOSCallKey(toolName: ToolNames.macOSContacts, argumentsJSON: "{}"),
            integration: .contacts,
            toolName: ToolNames.macOSContacts,
            action: "list_groups",
            actionKind: .read,
            targetContainer: nil,
            argumentsJSON: "{}",
            reason: "Contacts read requires Supervisor approval.",
            createdAt: Date(timeIntervalSince1970: 1_777_674_600)
        )
        let fromRequest = MacOSJudgeCall(request: request, allowlistSummary: "All contacts (read-only)")
        XCTAssertEqual(fromRequest.toolName, ToolNames.macOSContacts)
        XCTAssertNil(fromRequest.targetContainer)
        XCTAssertFalse(MacOSJudgeService.fencedCall(fromRequest).contains("Target "))

        // nil contextLength falls back to defaultContextWindow; bare OK gets default reason.
        let bareAllowClient = StubMacOSJudgeClient(contextLength: nil, reply: #"{"decision":"OK"}"#)
        let ruling = await MacOSJudgeService.judge(
            call: fromRequest,
            restrictionLevel: .permissive,
            config: LLMConfig(provider: .lmStudio, baseURLString: "http://127.0.0.1:1234", modelName: "m"),
            client: bareAllowClient
        )
        XCTAssertEqual(ruling, .decided(.init(allowed: true, reason: "Approved by macOS judge.")))

        // oneLineThirdPersonReason handles blank and over-limit strings.
        XCTAssertEqual(MacOSJudgeService.oneLineThirdPersonReason("   \n  "), "Denied by macOS judge.")
        let long = String(repeating: "x", count: MacOSJudgeService.maxDenyReasonCharacters + 20)
        let truncated = MacOSJudgeService.oneLineThirdPersonReason(long)
        XCTAssertTrue(truncated.hasSuffix("…"))
        XCTAssertEqual(truncated.count, MacOSJudgeService.maxDenyReasonCharacters + 1)

        // Pre-cancelled task returns .cancelled without hitting the client.
        let cancelledTask = Task { () -> JudgeRuling in
            await MacOSJudgeService.judge(
                call: fromRequest,
                restrictionLevel: .standard,
                config: LLMConfig(provider: .lmStudio, baseURLString: "http://127.0.0.1:1234", modelName: "m"),
                client: bareAllowClient
            )
        }
        cancelledTask.cancel()
        let cancelled = await cancelledTask.value
        XCTAssertEqual(cancelled, .cancelled)
    }
}

private final class StubMacOSJudgeClient: LLMClient, @unchecked Sendable {
    private let lock = NSLock()
    let contextLength: Int?
    let reply: String
    let servedReading: ServedModelReading
    private var _streamCallCount = 0
    private var _lastModelName: String?

    init(contextLength: Int?, reply: String, servedReading: ServedModelReading = .unknown) {
        self.contextLength = contextLength
        self.reply = reply
        self.servedReading = servedReading
    }

    var streamCallCount: Int { lock.withLock { _streamCallCount } }
    var lastModelName: String? { lock.withLock { _lastModelName } }

    func servedModel(config _: LLMConfig) async -> ServedModelReading { servedReading }
    func modelContextLength(config _: LLMConfig) async -> Int? { contextLength }
    func fetchModels(config _: LLMConfig, visionOnly _: Bool) async throws -> [LLMModelInfo] { [] }

    func streamChat(
        config: LLMConfig,
        messages _: [ChatMessage],
        tools _: [ToolSchema],
        logger _: NetworkLogger?,
        stepID _: String?,
        roleName _: String?
    ) -> AsyncThrowingStream<StreamEvent, Error> {
        lock.withLock {
            _streamCallCount += 1
            _lastModelName = config.modelName
        }
        let text = reply
        return AsyncThrowingStream { cont in
            cont.yield(StreamEvent(contentDelta: text))
            cont.finish()
        }
    }
}
