import XCTest

@testable import NanoTeams

/// The app's notice to the person (`.personNotice`, the pre-flight's "LLM server (…) unavailable,
/// using default.") is persisted as a `.system` turn, and the feed draws it — as a one-line
/// `# system: notice` row — while every other `.system` turn (the prompt the app built) stays off
/// screen. Until 2026-11-30 the feed drew no `.system` turn at all, so which server a step skipped
/// was visible nowhere but `conversation_log.md` (DEBTS D-B42).
final class ActivityFeedBuilderPersonNoticeTests: XCTestCase {

    override func setUp() {
        super.setUp()
        MonotonicClock.shared.reset()
    }

    private func step(_ messages: [LLMMessage]) -> StepExecution {
        StepExecution(
            id: "engineer", role: .softwareEngineer, title: "Engineer", status: .running,
            updatedAt: MonotonicClock.shared.now(), llmConversation: messages)
    }

    private func drawnMessages(_ messages: [LLMMessage]) -> [LLMMessage] {
        ActivityFeedBuilder.buildTimelineItems(
            steps: [step(messages)], run: nil, stepArtifactContentCache: [:],
            debugModeEnabled: false, isStreaming: { _ in false }
        ).compactMap {
            if case let .llmMessage(message, _, _, _) = $0.item { return message }
            return nil
        }
    }

    /// RED: restore the feed's `msg.role != .system` guard → the notice is not drawn.
    func testAPersonNotice_isDrawn_andTheBuiltPromptIsNot() {
        let note = LLMExecutionService.preflightFallbackNote(baseURL: "http://127.0.0.1:1234")
        let drawn = drawnMessages([
            LLMMessage(role: .system, content: "You are the Software Engineer."),
            LLMMessage(role: .system, content: note, sourceContext: .personNotice),
            LLMMessage(role: .assistant, content: "Working."),
        ])
        XCTAssertEqual(drawn.map(\.content), [note, "Working."])
    }

    /// The row it becomes: the collapsed system notice, labelled for the person, previewing the
    /// note itself — the address included.
    func testThePersonNotice_rendersAsAOneLineNoticeRow() throws {
        let note = LLMExecutionService.preflightFallbackNote(baseURL: "http://127.0.0.1:1234")
        let row = try XCTUnwrap(SystemNoticePresentation.resolve(context: .personNotice, content: note))
        XCTAssertEqual(row.rowLabel, "system: notice")
        XCTAssertEqual(row.preview, note)
        XCTAssertFalse(row.isError)
    }

    /// The model's credential note stays untagged and off screen, as before: it is the model's.
    func testAnUntaggedSystemNote_staysOffScreen() {
        let drawn = drawnMessages([
            LLMMessage(role: .system, content: LLMAuthErrorClassifier.modelFacingMessage(forStatus: 401)),
        ])
        XCTAssertTrue(drawn.isEmpty)
    }
}
