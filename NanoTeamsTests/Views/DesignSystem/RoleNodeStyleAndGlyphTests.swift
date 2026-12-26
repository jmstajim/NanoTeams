import SwiftUI
import XCTest

@testable import NanoTeams

@MainActor
final class RoleNodeStyleAndGlyphTests: XCTestCase {

    func testRoleExecutionStatusDisplayName_honorsMeetingAndPausedOverrides() {
        XCTAssertEqual(RoleExecutionStatus.working.displayName(isInMeeting: true, isPaused: false), "In Meeting")
        XCTAssertEqual(RoleExecutionStatus.working.displayName(isInMeeting: true, isPaused: true), "In Meeting")
        XCTAssertEqual(RoleExecutionStatus.working.displayName(isInMeeting: false, isPaused: true), "Paused")
        XCTAssertEqual(RoleExecutionStatus.working.displayName(isInMeeting: false, isPaused: false), "Working")

        // Only `.working` flips to "Paused"; other statuses keep their base label.
        XCTAssertEqual(RoleExecutionStatus.ready.displayName(isInMeeting: false, isPaused: true), "Ready")
        XCTAssertEqual(RoleExecutionStatus.done.displayName(isInMeeting: false, isPaused: true), "Done")
    }

    func testRoleExecutionStatusDisplayColor_honorsMeetingAndPausedOverrides() {
        XCTAssertSameColor(RoleExecutionStatus.working.displayColor(isInMeeting: true, isPaused: false), Colors.purple)
        XCTAssertSameColor(RoleExecutionStatus.working.displayColor(isInMeeting: true, isPaused: true), Colors.purple)
        XCTAssertSameColor(RoleExecutionStatus.working.displayColor(isInMeeting: false, isPaused: true), Colors.warning)
        XCTAssertSameColor(RoleExecutionStatus.working.displayColor(isInMeeting: false, isPaused: false), RoleExecutionStatus.working.color)
        XCTAssertSameColor(RoleExecutionStatus.failed.displayColor(isInMeeting: false, isPaused: true), RoleExecutionStatus.failed.color)
    }

    func testRoleExecutionStatusGlyph_coversAllStatusesAndContextualOverrides() {
        XCTAssertEqual(RoleExecutionStatus.idle.glyph, TerminalGlyph.idle)
        XCTAssertEqual(RoleExecutionStatus.ready.glyph, TerminalGlyph.ready)
        XCTAssertEqual(RoleExecutionStatus.working.glyph, TerminalGlyph.working)
        XCTAssertEqual(RoleExecutionStatus.needsAcceptance.glyph, TerminalGlyph.review)
        XCTAssertEqual(RoleExecutionStatus.accepted.glyph, TerminalGlyph.accepted)
        XCTAssertEqual(RoleExecutionStatus.revisionRequested.glyph, TerminalGlyph.revision)
        XCTAssertEqual(RoleExecutionStatus.done.glyph, TerminalGlyph.done)
        XCTAssertEqual(RoleExecutionStatus.failed.glyph, TerminalGlyph.failed)
        XCTAssertEqual(RoleExecutionStatus.skipped.glyph, TerminalGlyph.skipped)

        XCTAssertEqual(RoleExecutionStatus.working.glyph(isInMeeting: true, isPaused: false), TerminalGlyph.meeting)
        XCTAssertEqual(RoleExecutionStatus.working.glyph(isInMeeting: false, isPaused: true), TerminalGlyph.paused)
        XCTAssertEqual(RoleExecutionStatus.ready.glyph(isInMeeting: false, isPaused: true), TerminalGlyph.ready)
    }

    func testTaskStatusGlyph_coversAllStatusesAndChatModeOverrides() {
        XCTAssertEqual(TaskStatus.running.glyph(isChatMode: false), TerminalGlyph.working)
        XCTAssertEqual(TaskStatus.done.glyph(isChatMode: false), TerminalGlyph.done)
        XCTAssertEqual(TaskStatus.paused.glyph(isChatMode: false), TerminalGlyph.paused)
        XCTAssertEqual(TaskStatus.waiting.glyph(isChatMode: false), TerminalGlyph.idle)
        XCTAssertEqual(TaskStatus.needsSupervisorInput.glyph(isChatMode: false), TerminalGlyph.prompt)
        XCTAssertEqual(TaskStatus.needsSupervisorAcceptance.glyph(isChatMode: false), TerminalGlyph.review)
        XCTAssertEqual(TaskStatus.failed.glyph(isChatMode: false), TerminalGlyph.failed)

        XCTAssertEqual(TaskStatus.running.glyph(isChatMode: true), TerminalGlyph.prompt)
        XCTAssertEqual(TaskStatus.needsSupervisorInput.glyph(isChatMode: true), TerminalGlyph.prompt)
        XCTAssertEqual(TaskStatus.paused.glyph(isChatMode: true), TerminalGlyph.prompt)
        XCTAssertEqual(TaskStatus.done.glyph(isChatMode: true), TerminalGlyph.done)
        XCTAssertEqual(TaskStatus.failed.glyph(isChatMode: true), TerminalGlyph.failed)
    }

    func testInteractiveRowColors_coversSelectedHoveredAndIdleStates() {
        XCTAssertSameColor(InteractiveRowColors.background(isSelected: true, isHovered: false), Colors.accentTint)
        XCTAssertSameColor(InteractiveRowColors.background(isSelected: true, isHovered: true), Colors.accentTint)
        XCTAssertSameColor(InteractiveRowColors.background(isSelected: false, isHovered: true), Colors.surfaceHover)
        XCTAssertSameColor(InteractiveRowColors.background(isSelected: false, isHovered: false), .clear)

        XCTAssertSameColor(
            InteractiveRowColors.selectionColor(
                isSelected: true, isHovered: true, selected: Colors.error, hovered: Colors.warning, idle: Colors.neutral
            ),
            Colors.error
        )
        XCTAssertSameColor(
            InteractiveRowColors.selectionColor(
                isSelected: false, isHovered: true, selected: Colors.error, hovered: Colors.warning, idle: Colors.neutral
            ),
            Colors.warning
        )
        XCTAssertSameColor(
            InteractiveRowColors.selectionColor(
                isSelected: false, isHovered: false, selected: Colors.error, hovered: Colors.warning, idle: Colors.neutral
            ),
            Colors.neutral
        )
    }
}
