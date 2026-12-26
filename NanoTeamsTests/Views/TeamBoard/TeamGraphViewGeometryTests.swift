import XCTest

@testable import NanoTeams

/// `TeamGraphView`'s layout arithmetic, extracted from computed properties by the
/// 2026-08-25 hoist. The hoist (five evaluations → one) is pinned as wiring in
/// `Ratchet/BodyPassHoistPinTests`; this file pins what the functions ANSWER.
@MainActor
final class TeamGraphViewGeometryTests: XCTestCase {

    private func position(_ id: String, _ x: CGFloat, _ y: CGFloat) -> TeamNodePosition {
        TeamNodePosition(roleID: id, x: x, y: y)
    }

    /// `isSupervisor` is DERIVED from `systemRoleID == "supervisor"`, not stored, so the
    /// fixture has to say it that way — a stored flag would test a field the view never reads.
    private func role(id: String, isSupervisor: Bool = false) -> TeamRoleDefinition {
        TeamRoleDefinition(
            id: id, name: id, prompt: "", toolIDs: [], usePlanningPhase: false,
            dependencies: RoleDependencies(requiredArtifacts: [], producesArtifacts: ["Notes"]),
            systemRoleID: isSupervisor ? "supervisor" : nil
        )
    }

    // MARK: - visibleNodePositions

    func testVisibleNodes_keepSupervisorAndTeamMembers_dropTheRest() {
        let roster = [role(id: "sup", isSupervisor: true), role(id: "eng"), role(id: "ghost")]
        let index = RoleRosterIndex(roster: roster)
        let visible = TeamGraphView.visibleNodePositions(
            [position("sup", 0, 0), position("eng", 10, 0), position("ghost", 20, 0)],
            index: index, teamMembers: ["eng"])
        XCTAssertEqual(visible.map(\.roleID), ["sup", "eng"],
                       "Supervisor is kept by its own flag, members by the set; a node "
                           + "belonging to neither is not part of this team's graph")
    }

    func testVisibleNodes_unknownRoleID_isNotSupervisorByAccident() {
        // The reason `role(forExactID:)` exists: a name-matching fallback would resolve
        // this node against an unrelated role and could flip `isSupervisor`.
        let index = RoleRosterIndex(roster: [role(id: "sup", isSupervisor: true)])
        XCTAssertTrue(TeamGraphView.visibleNodePositions(
            [position("orphan", 0, 0)], index: index, teamMembers: []).isEmpty)
    }

    // MARK: - nodeBounds

    func testNodeBounds_nilOnEmpty_andSpansNegativeCoordinates() {
        XCTAssertNil(TeamGraphView.nodeBounds(of: []))
        let single = TeamGraphView.nodeBounds(of: [position("a", 5, 7)])
        XCTAssertEqual(single, TeamGraphView.Bounds(minX: 5, maxX: 5, minY: 7, maxY: 7))
        let spread = TeamGraphView.nodeBounds(of: [position("a", -30, 4), position("b", 12, -9)])
        XCTAssertEqual(spread, TeamGraphView.Bounds(minX: -30, maxX: 12, minY: -9, maxY: 4))
    }

    // MARK: - fitScale

    func testFitScale_isOneBelowTwoVisibleNodes_regardlessOfBounds() {
        let bounds = TeamGraphView.Bounds(minX: 0, maxX: 10_000, minY: 0, maxY: 10_000)
        XCTAssertEqual(
            TeamGraphView.fitScale(viewSize: CGSize(width: 100, height: 100),
                                   bounds: bounds, visibleCount: 1), 1.0,
            "a single node needs no fitting; scaling it down would shrink a lone card")
        XCTAssertEqual(
            TeamGraphView.fitScale(viewSize: CGSize(width: 100, height: 100),
                                   bounds: nil, visibleCount: 5), 1.0)
    }

    func testFitScale_clampsToTheDocumentedFloorAndCeiling() {
        let huge = TeamGraphView.Bounds(minX: 0, maxX: 100_000, minY: 0, maxY: 100_000)
        XCTAssertEqual(
            TeamGraphView.fitScale(viewSize: CGSize(width: 200, height: 200),
                                   bounds: huge, visibleCount: 4), 0.3,
            "never below 0.3 — past that the node labels are unreadable")
        let tiny = TeamGraphView.Bounds(minX: 0, maxX: 1, minY: 0, maxY: 1)
        XCTAssertEqual(
            TeamGraphView.fitScale(viewSize: CGSize(width: 5_000, height: 5_000),
                                   bounds: tiny, visibleCount: 2), 1.0,
            "never above 1.0 — the graph is fitted, not magnified")
        XCTAssertEqual(
            TeamGraphView.fitScale(viewSize: .zero, bounds: tiny, visibleCount: 2), 1.0,
            "a zero-size view is a layout pass before geometry lands, not a reason to scale")
    }

    // MARK: - frame + offset

    func testFrameAndOffset_haveDefaultsWithNoBounds_andTranslateToPositiveSpace() {
        XCTAssertEqual(TeamGraphView.graphFrameSize(bounds: nil), CGSize(width: 100, height: 100))
        XCTAssertEqual(TeamGraphView.graphLocalOffset(bounds: nil), .zero)
        let b = TeamGraphView.Bounds(minX: -40, maxX: 60, minY: -25, maxY: 75)
        let offset = TeamGraphView.graphLocalOffset(bounds: b)
        XCTAssertGreaterThan(offset.x, 40, "translating by more than -minX is what keeps "
            + "the leftmost node off the Canvas clip edge")
        XCTAssertGreaterThan(offset.y, 25)
        let size = TeamGraphView.graphFrameSize(bounds: b)
        XCTAssertGreaterThan(size.width, b.maxX - b.minX)
        XCTAssertGreaterThan(size.height, b.maxY - b.minY)
    }
}

/// `RoleRosterIndex.role(forExactID:)` — the O(1) twin of `roster.first { $0.id == id }`,
/// added for `TeamGraphView` and deliberately WITHOUT the `systemRoleID`/`name` fallback
/// that `role(forBaseID:)` carries.
final class RoleRosterIndexExactIDTests: XCTestCase {

    private func role(id: String, name: String, systemRoleID: String? = nil) -> TeamRoleDefinition {
        TeamRoleDefinition(
            id: id, name: name, prompt: "", toolIDs: [], usePlanningPhase: false,
            dependencies: RoleDependencies(requiredArtifacts: [], producesArtifacts: []),
            systemRoleID: systemRoleID)
    }

    func testExactID_resolvesByIDOnly() {
        let index = RoleRosterIndex(roster: [role(id: "u1", name: "Engineer")])
        XCTAssertEqual(index.role(forExactID: "u1")?.name, "Engineer")
    }

    /// The whole point of the separate accessor, and the assertion that stops a future
    /// "simplification" from collapsing it into `role(forBaseID:)`: a NAME match must not
    /// resolve. A graph node is keyed by `TeamNodePosition.roleID`, so a name fallback
    /// would attach it to an unrelated role and flip the `isSupervisor` test that decides
    /// whether the node is drawn at all.
    func testExactID_doesNOTFallBackToNameOrSystemRoleID() {
        let index = RoleRosterIndex(roster: [role(id: "u1", name: "Engineer",
                                                  systemRoleID: "engineer")])
        XCTAssertNil(index.role(forExactID: "Engineer"))
        XCTAssertNil(index.role(forExactID: "engineer"))
        XCTAssertNotNil(index.role(forBaseID: "Engineer"),
                        "anti-vacuum: the fallback accessor DOES resolve both, so the nils "
                            + "above are a property of `forExactID`, not of the fixture")
        XCTAssertNotNil(index.role(forBaseID: "engineer"))
    }

    func testExactID_isFirstWins_matchingTheScanItReplaced() {
        let index = RoleRosterIndex(roster: [role(id: "dup", name: "First"),
                                             role(id: "dup", name: "Second")])
        XCTAssertEqual(index.role(forExactID: "dup")?.name, "First",
                       "`first(where:)` semantics; last-wins would be a different answer "
                           + "on a team with two same-id roles, which is reachable because "
                           + "ids are name-derived")
    }
}

@MainActor
final class TeamGraphCanvasGeometryControlXTests: XCTestCase {

    func testControlX_adjacentConnection_returnsTargetXEvenWithNodeBetween() {
        let obstacle = TeamNodePosition(roleID: "middle", x: 100, y: 90)
        let control = TeamGraphCanvasGeometry.controlX(
            from: CGPoint(x: 100, y: 0),
            to: CGPoint(x: 100, y: 180),
            producerID: "start",
            consumerID: "end",
            nodePositions: [obstacle],
            drawingOffset: .zero
        )
        XCTAssertEqual(control, 100)
    }

    func testControlX_skipLevelWithClearPathOrEndpointNodes_returnsTargetX() {
        let producer = TeamNodePosition(roleID: "start", x: 100, y: 200)
        let consumer = TeamNodePosition(roleID: "end", x: 100, y: 220)
        let farAway = TeamNodePosition(roleID: "side", x: 500, y: 200)
        let control = TeamGraphCanvasGeometry.controlX(
            from: CGPoint(x: 100, y: 0),
            to: CGPoint(x: 100, y: 400),
            producerID: "start",
            consumerID: "end",
            nodePositions: [producer, consumer, farAway],
            drawingOffset: .zero
        )
        XCTAssertEqual(control, 100)
    }

    func testControlX_skipLevelCollision_routesAroundCloserSide() {
        let paddedHalfWidth = GraphTokens.nodeMaxWidth / 2 + 20

        // Obstacle shifted left (x=80) of the x=100 path: routing RIGHT clears with smaller deviation (86.67 vs 140).
        let leftShifted = TeamNodePosition(roleID: "mid", x: 80, y: 200)
        let routeAroundLeftNode = TeamGraphCanvasGeometry.controlX(
            from: CGPoint(x: 100, y: 0),
            to: CGPoint(x: 100, y: 400),
            producerID: "start",
            consumerID: "end",
            nodePositions: [leftShifted],
            drawingOffset: .zero
        )
        XCTAssertGreaterThan(routeAroundLeftNode, 100)
        let rightMidX = TeamGraphCanvasGeometry.cubicBezierX(
            progress: 0.5, fromX: 100, controlX: routeAroundLeftNode, toX: 100
        )
        XCTAssertGreaterThanOrEqual(rightMidX, leftShifted.x + paddedHalfWidth - 0.01)

        // Obstacle shifted right (x=120) of the x=100 path: routing LEFT clears with smaller deviation (86.67 vs 140).
        let rightShifted = TeamNodePosition(roleID: "mid", x: 120, y: 200)
        let routeAroundRightNode = TeamGraphCanvasGeometry.controlX(
            from: CGPoint(x: 100, y: 0),
            to: CGPoint(x: 100, y: 400),
            producerID: "start",
            consumerID: "end",
            nodePositions: [rightShifted],
            drawingOffset: .zero
        )
        XCTAssertLessThan(routeAroundRightNode, 100)
        let leftMidX = TeamGraphCanvasGeometry.cubicBezierX(
            progress: 0.5, fromX: 100, controlX: routeAroundRightNode, toX: 100
        )
        XCTAssertLessThanOrEqual(leftMidX, rightShifted.x - paddedHalfWidth + 0.01)
    }

    func testControlX_appliesDrawingOffsetAndHandlesCenteredTieAndMultipleNodes() {
        let paddedHalfWidth = GraphTokens.nodeMaxWidth / 2 + 20
        let offset = CGPoint(x: 40, y: 60)
        let centered = TeamNodePosition(roleID: "mid", x: 60, y: 140)
        let control = TeamGraphCanvasGeometry.controlX(
            from: CGPoint(x: 100, y: 0),
            to: CGPoint(x: 100, y: 400),
            producerID: "start",
            consumerID: "end",
            nodePositions: [centered],
            drawingOffset: offset
        )
        // Obstacle lands at (100, 200) after offset; whichever side wins the 1-ULP tie clears it.
        let midX = TeamGraphCanvasGeometry.cubicBezierX(
            progress: 0.5, fromX: 100, controlX: control, toX: 100
        )
        XCTAssertGreaterThanOrEqual(abs(midX - (centered.x + offset.x)), paddedHalfWidth - 0.01)
        XCTAssertEqual(abs(control - 100), 113.33, accuracy: 0.01)

        // Node just outside the 0.01...0.99 vertical guard is ignored.
        let nearEndpoint = TeamNodePosition(roleID: "edge", x: 100, y: 2)
        let unaffected = TeamGraphCanvasGeometry.controlX(
            from: CGPoint(x: 100, y: 0),
            to: CGPoint(x: 100, y: 400),
            producerID: "start",
            consumerID: "end",
            nodePositions: [nearEndpoint],
            drawingOffset: .zero
        )
        XCTAssertEqual(unaffected, 100)
    }

    func testControlX_exactSymmetricTieBreaksRight() {
        // At x = 0 with progress = 0.5, right/left deviations differ only in sign bit
        // (+113.3333... vs -113.3333...), pinning `rightDeviation <= leftDeviation`.
        let centered = TeamNodePosition(roleID: "mid", x: 0, y: 200)
        let control = TeamGraphCanvasGeometry.controlX(
            from: CGPoint(x: 0, y: 0),
            to: CGPoint(x: 0, y: 400),
            producerID: "start",
            consumerID: "end",
            nodePositions: [centered],
            drawingOffset: .zero
        )
        XCTAssertGreaterThan(control, 0)
        XCTAssertEqual(control, 85.0 / 0.75, accuracy: 0.0001)
    }

    func testCollectConnections_matchesExactRoleIDsAndSkipsUnknownNodes() {
        let producer = TeamRoleDefinition(
            id: "producer",
            name: "Producer",
            prompt: "",
            toolIDs: [],
            usePlanningPhase: false,
            dependencies: RoleDependencies(requiredArtifacts: [], producesArtifacts: ["Spec"])
        )
        let consumer = TeamRoleDefinition(
            id: "consumer",
            name: "Consumer",
            prompt: "",
            toolIDs: [],
            usePlanningPhase: false,
            dependencies: RoleDependencies(requiredArtifacts: ["Spec"], producesArtifacts: [])
        )
        let positions = [
            TeamNodePosition(roleID: "producer", x: 0, y: 0),
            TeamNodePosition(roleID: "consumer", x: 0, y: 180),
            TeamNodePosition(roleID: "unknown", x: 100, y: 180),
        ]

        let connections = TeamGraphCanvasGeometry.collectConnections(
            nodePositions: positions,
            roleDefinitions: [producer, consumer],
            teamMembers: ["producer", "consumer", "unknown"]
        )

        XCTAssertEqual(connections.count, 1)
        XCTAssertEqual(connections.first?.producerID, "producer")
        XCTAssertEqual(connections.first?.consumerID, "consumer")
        XCTAssertEqual(connections.first?.artifactName, "Spec")
    }
}
