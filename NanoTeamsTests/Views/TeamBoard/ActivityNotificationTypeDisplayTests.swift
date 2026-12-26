import XCTest

@testable import NanoTeams

@MainActor
final class ActivityNotificationTypeDisplayTests: XCTestCase {

    private let baseDate = Date(timeIntervalSince1970: 1_700_000_000)

    private func makeSupervisorInput(answer: String? = nil) -> ActivityNotificationType {
        .supervisorInput(
            question: "Proceed?",
            answer: answer,
            answerAttachmentPaths: [],
            answerClippedTexts: [],
            toolCallID: UUID(),
            thinking: nil,
            wasAutoAnswered: false
        )
    }

    func testIcon_coversEveryCaseInChatAndTeamModes() {
        let input = makeSupervisorInput()
        XCTAssertEqual(input.icon(isChatMode: true), "bubble.left.and.bubble.right")
        XCTAssertEqual(input.icon(isChatMode: false), "questionmark.bubble")

        XCTAssertEqual(ActivityNotificationType.failed(errorMessage: "boom").icon(isChatMode: true), "exclamationmark.triangle")
        XCTAssertEqual(ActivityNotificationType.failed(errorMessage: nil).icon(isChatMode: false), "exclamationmark.triangle")

        let event = SupervisorTimelineEvent(createdAt: baseDate, kind: .roleAccepted, authorLabel: "Autovisor")
        XCTAssertEqual(ActivityNotificationType.supervisorEvent(event: event).icon(isChatMode: false), "checkmark.circle")
    }

    func testColorAndTintColor_coverEveryCaseInChatAndTeamModes() {
        let input = makeSupervisorInput()
        XCTAssertSameColor(input.color(isChatMode: true), Colors.textTertiary)
        XCTAssertSameColor(input.color(isChatMode: false), Colors.warning)
        XCTAssertSameColor(input.tintColor(isChatMode: true), Colors.neutralTint)
        XCTAssertSameColor(input.tintColor(isChatMode: false), Colors.warningTint)

        let failed = ActivityNotificationType.failed(errorMessage: "boom")
        XCTAssertSameColor(failed.color(isChatMode: false), Colors.error)
        XCTAssertSameColor(failed.tintColor(isChatMode: false), Colors.errorTint)

        let paused = SupervisorTimelineEvent(createdAt: baseDate, kind: .runPaused, authorLabel: "Autovisor")
        XCTAssertSameColor(ActivityNotificationType.supervisorEvent(event: paused).color(isChatMode: false), Colors.warning)
        XCTAssertSameColor(ActivityNotificationType.supervisorEvent(event: paused).tintColor(isChatMode: false), Colors.successTint)

        let accepted = SupervisorTimelineEvent(createdAt: baseDate, kind: .roleAccepted, authorLabel: "Autovisor")
        XCTAssertSameColor(ActivityNotificationType.supervisorEvent(event: accepted).color(isChatMode: false), Colors.success)
        XCTAssertSameColor(ActivityNotificationType.supervisorEvent(event: accepted).tintColor(isChatMode: false), Colors.successTint)
    }

    func testTitle_coversAnsweredUnansweredChatFailedAndEventCases() {
        let answered = makeSupervisorInput(answer: "Yes")
        XCTAssertTrue(answered.title(for: .softwareEngineer, isChatMode: false).contains("asked"))

        let unansweredTeam = makeSupervisorInput(answer: nil)
        XCTAssertTrue(unansweredTeam.title(for: .softwareEngineer, isChatMode: false).contains("needs your input"))
        XCTAssertTrue(unansweredTeam.title(for: .softwareEngineer, isChatMode: true).contains("replied"))

        let failed = ActivityNotificationType.failed(errorMessage: nil)
        XCTAssertTrue(failed.title(for: .softwareEngineer).contains("encountered an error"))

        let event = SupervisorTimelineEvent(createdAt: baseDate, kind: .taskClosed, authorLabel: "Autovisor")
        XCTAssertEqual(
            ActivityNotificationType.supervisorEvent(event: event, roleName: nil).title(for: .softwareEngineer),
            event.summaryText(roleName: nil)
        )
    }
}
