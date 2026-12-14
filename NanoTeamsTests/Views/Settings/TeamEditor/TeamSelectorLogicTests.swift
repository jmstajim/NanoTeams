import Foundation
import XCTest
@testable import NanoTeams

/// Unit tests for `TeamSelectorLogic` and structural regression guards for
/// `TeamSelectorView`'s custom popover-backed picker affordance.
final class TeamSelectorLogicTests: XCTestCase {

    // MARK: - Active team & partitioning

    func testActiveTeam_returnsMatchingTeamOrNil() {
        let coding = TeamTemplateFactory.codingAssistant()
        let faang = TeamTemplateFactory.faang()

        XCTAssertEqual(
            TeamSelectorLogic.activeTeam(in: [coding, faang], activeTeamID: faang.id)?.id,
            faang.id
        )
        XCTAssertNil(
            TeamSelectorLogic.activeTeam(in: [coding, faang], activeTeamID: NTMSID())
        )
    }

    func testPartition_separatesRegularTeamsAndManagedSingletonsPreservingOrder() {
        let coding = TeamTemplateFactory.codingAssistant()
        let autovisor = TeamTemplateFactory.autovisor()
        let faang = TeamTemplateFactory.faang()
        let startup = TeamTemplateFactory.startup()

        let result = TeamSelectorLogic.partition([coding, autovisor, faang, startup])

        XCTAssertEqual(result.regular.map(\.id), [coding.id, faang.id, startup.id])
        XCTAssertEqual(result.singletons.map(\.id), [autovisor.id])
    }

    func testPartition_handlesRegularOnlySingletonOnlyAndEmpty() {
        let startup = TeamTemplateFactory.startup()
        let autovisor = TeamTemplateFactory.autovisor()

        let regularOnly = TeamSelectorLogic.partition([startup])
        XCTAssertEqual(regularOnly.regular.map(\.id), [startup.id])
        XCTAssertTrue(regularOnly.singletons.isEmpty)

        let singletonOnly = TeamSelectorLogic.partition([autovisor])
        XCTAssertTrue(singletonOnly.regular.isEmpty)
        XCTAssertEqual(singletonOnly.singletons.map(\.id), [autovisor.id])

        let empty = TeamSelectorLogic.partition([])
        XCTAssertTrue(empty.regular.isEmpty)
        XCTAssertTrue(empty.singletons.isEmpty)
    }

    // MARK: - Labels & formatting

    func testStatsBadge_formatsMembersAndArtifacts() {
        let faang = TeamTemplateFactory.faang()
        XCTAssertEqual(
            TeamSelectorLogic.statsBadge(for: faang),
            "\(faang.memberCount)m · \(faang.artifacts.count)a"
        )
        XCTAssertEqual(TeamSelectorLogic.statsBadge(for: nil), "0m · 0a")
    }

    func testMemberCountLabel_handlesSingularAndPlural() {
        XCTAssertEqual(TeamSelectorLogic.memberCountLabel(for: 0), "0 members")
        XCTAssertEqual(TeamSelectorLogic.memberCountLabel(for: 1), "1 member")
        XCTAssertEqual(TeamSelectorLogic.memberCountLabel(for: 8), "8 members")
    }

    func testAccessibilityStrings_handlePopulatedSingularAndNilTeam() {
        let singleRole = TeamRoleDefinition(
            id: "dev",
            name: "Developer",
            prompt: "",
            toolIDs: [],
            usePlanningPhase: false,
            dependencies: RoleDependencies()
        )
        let singleArtifact = TeamArtifact(
            id: "spec",
            name: "Spec",
            icon: "doc.text",
            mimeType: "text/markdown",
            description: ""
        )
        let solo = Team(
            name: "Coding Assistant",
            roles: [singleRole],
            artifacts: [singleArtifact],
            settings: .default,
            graphLayout: .default
        )

        XCTAssertEqual(TeamSelectorLogic.accessibilityLabel(for: solo), "Team: Coding Assistant")
        XCTAssertEqual(TeamSelectorLogic.accessibilityValue(for: solo), "1 member, 1 artifact")

        XCTAssertEqual(TeamSelectorLogic.accessibilityLabel(for: nil), "Team: Select Team")
        XCTAssertEqual(TeamSelectorLogic.accessibilityValue(for: nil), "0 members, 0 artifacts")
    }

    func testShouldScrollTeamList_respectsThreshold() {
        XCTAssertFalse(TeamSelectorLogic.shouldScrollTeamList(totalCount: 0))
        XCTAssertFalse(TeamSelectorLogic.shouldScrollTeamList(totalCount: TeamSelectorLogic.maxUnscrolledTeams))
        XCTAssertTrue(TeamSelectorLogic.shouldScrollTeamList(totalCount: TeamSelectorLogic.maxUnscrolledTeams + 1))
    }

    // MARK: - Structural affordance regression guard

    /// `TeamSelectorView` previously used `Menu` + `.menuStyle(.borderlessButton)` +
    /// `.menuIndicator(.hidden)`, which on macOS routes through AppKit `NSPopUpButton`
    /// and silently strips the stats text, picker chevron, fill, and border. Pin that
    /// it stays a custom `Button` + `.terminalPopover` with explicit picker chrome.
    func testTeamSelectorView_usesTerminalPopoverAndRendersPickerAffordance() throws {
        let source = try stripLineComments(String(contentsOf: Self.teamSelectorURL(), encoding: .utf8))

        XCTAssertFalse(
            source.contains(".menuStyle(.borderlessButton)"),
            "TeamSelectorView must not use .menuStyle(.borderlessButton) (NSPopUpButton strips custom label chrome)"
        )
        XCTAssertFalse(
            source.contains(".menuIndicator(.hidden)"),
            "TeamSelectorView must not hide native menu indicators while relying on NSPopUpButton"
        )
        XCTAssertTrue(
            source.contains(".terminalPopover("),
            "TeamSelectorView must present its dropdown via .terminalPopover"
        )
        XCTAssertTrue(
            source.contains("chevron.up.chevron.down"),
            "TeamSelectorView trigger must render a chevron.up.chevron.down picker affordance"
        )
        XCTAssertTrue(source.contains("Generate Team..."))
        XCTAssertTrue(source.contains("New Team..."))
        XCTAssertTrue(source.contains("Duplicate Team"))
        XCTAssertTrue(source.contains("Delete Team..."))
    }

    // MARK: - Helpers

    private static func teamSelectorURL() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // TeamEditor/
            .deletingLastPathComponent() // Settings/
            .deletingLastPathComponent() // Views/
            .deletingLastPathComponent() // NanoTeamsTests/
            .deletingLastPathComponent() // repo root
            .appendingPathComponent("NanoTeams/Views/Settings/TeamEditor/TeamSelectorView.swift")
    }

    private func stripLineComments(_ source: String) -> String {
        source
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { line in
                let text = String(line)
                return text.trimmingCharacters(in: .whitespaces).hasPrefix("//") ? "" : text
            }
            .joined(separator: "\n")
    }
}
