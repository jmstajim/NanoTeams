import SwiftUI
#if DEBUG
import Synchronization
#endif

// MARK: - Team Graph Canvas Geometry

/// Pure geometry algorithms for computing connection layout between role nodes.
/// Extracted from TeamGraphCanvas for testability and SRP.
enum TeamGraphCanvasGeometry {

    /// A single artifact dependency connection between two roles.
    ///
    /// `nonisolated Sendable`: pure value type (String + nonisolated
    /// `TeamNodePosition`). Marking it explicitly Sendable lets it flow
    /// through `TeamGraphLayoutCache.Layout` without dragging `@MainActor`
    /// isolation onto cache results. Pinned by `TeamGraphLayoutSendableTests`.
    nonisolated struct ConnectionInfo: Sendable {
        let producerID: String
        let consumerID: String
        let artifactName: String
        let fromPosition: TeamNodePosition
        let toPosition: TeamNodePosition
    }

    /// Collect all artifact dependency connections for visible roles.
    static func collectConnections(
        nodePositions: [TeamNodePosition],
        roleDefinitions: [TeamRoleDefinition],
        teamMembers: Set<String>
    ) -> [ConnectionInfo] {
        var result: [ConnectionInfo] = []
        for nodePosition in nodePositions {
            guard teamMembers.contains(nodePosition.roleID) else { continue }
            #if DEBUG
            _probes.wrappingAdd(roleDefinitions.count, ordering: .relaxed)
            #endif
            guard let roleDef = roleDefinitions.first(where: { $0.id == nodePosition.roleID }) else { continue }
            // Skip incoming connections for Supervisor (user-controlled role)
            if roleDef.isSupervisor { continue }

            for requiredArtifact in roleDef.dependencies.requiredArtifacts {
                #if DEBUG
                _probes.wrappingAdd(roleDefinitions.count, ordering: .relaxed)
                #endif
                let producers = roleDefinitions.filter { producerDef in
                    teamMembers.contains(producerDef.id) &&
                        producerDef.dependencies.producesArtifacts.contains(requiredArtifact)
                }
                for producer in producers {
                    #if DEBUG
                    _probes.wrappingAdd(nodePositions.count, ordering: .relaxed)
                    #endif
                    guard let fromPosition = nodePositions.first(where: { $0.roleID == producer.id }) else { continue }
                    result.append(ConnectionInfo(
                        producerID: producer.id,
                        consumerID: nodePosition.roleID,
                        artifactName: requiredArtifact,
                        fromPosition: fromPosition,
                        toPosition: nodePosition
                    ))
                }
            }
        }
        return result
    }

    /// Compute X offsets for connection endpoints to distribute them along node edges.
    /// Returns (sourceOffsets, targetOffsets) keyed by connection index.
    static func computePortOffsets(
        connections: [ConnectionInfo],
        nodeSizes: [String: CGSize],
        fallbackNodeWidth: CGFloat
    ) -> (source: [Int: CGFloat], target: [Int: CGFloat]) {
        var outgoingBySource: [String: [Int]] = [:]
        var incomingByTarget: [String: [Int]] = [:]
        for (index, conn) in connections.enumerated() {
            outgoingBySource[conn.producerID, default: []].append(index)
            incomingByTarget[conn.consumerID, default: []].append(index)
        }
        let sourceOffsets = distributePortOffsets(
            indicesByRole: outgoingBySource,
            connections: connections,
            nodeSizes: nodeSizes,
            fallbackNodeWidth: fallbackNodeWidth,
            endpoint: \.toPosition
        )
        let targetOffsets = distributePortOffsets(
            indicesByRole: incomingByTarget,
            connections: connections,
            nodeSizes: nodeSizes,
            fallbackNodeWidth: fallbackNodeWidth,
            endpoint: \.fromPosition
        )
        return (sourceOffsets, targetOffsets)
    }

    private static func distributePortOffsets(
        indicesByRole: [String: [Int]],
        connections: [ConnectionInfo],
        nodeSizes: [String: CGSize],
        fallbackNodeWidth: CGFloat,
        endpoint: KeyPath<ConnectionInfo, TeamNodePosition>
    ) -> [Int: CGFloat] {
        var offsets: [Int: CGFloat] = [:]
        let portSpread = GraphTokens.portSpreadFraction
        for (roleID, indices) in indicesByRole {
            let nodeWidth = nodeSizes[roleID]?.width ?? fallbackNodeWidth
            let spreadWidth = nodeWidth * portSpread
            let sorted = indices.sorted { a, b in
                let first = connections[a][keyPath: endpoint]
                let second = connections[b][keyPath: endpoint]
                if first.x != second.x { return first.x < second.x }
                return first.y < second.y
            }
            let count = sorted.count
            for (positionIndex, connectionIndex) in sorted.enumerated() {
                offsets[connectionIndex] = count <= 1
                    ? 0
                    : (CGFloat(positionIndex) / CGFloat(count - 1) - 0.5) * spreadWidth
            }
        }
        return offsets
    }

    /// Compute the control point X for a connection's Bezier curve.
    ///
    /// - **Adjacent connections** (≤ 1 depth level): `controlX = to.x` (C-curve toward target).
    /// - **Skip-level connections** (> 1 depth level): checks if the default C-curve would pass
    ///   through any intermediate node's bounding box. If so, computes the minimum offset to
    ///   route around the obstruction, choosing the direction with smaller deviation.
    static func controlX(
        from: CGPoint,
        to: CGPoint,
        producerID: String,
        consumerID: String,
        nodePositions: [TeamNodePosition],
        drawingOffset: CGPoint
    ) -> CGFloat {
        guard abs(to.y - from.y) > 180 else {
            return to.x  // Adjacent: C-curve toward target
        }
        let defaultControlX = to.x
        let bounds = collisionControlBounds(
            from: from,
            to: to,
            defaultControlX: defaultControlX,
            producerID: producerID,
            consumerID: consumerID,
            nodePositions: nodePositions,
            drawingOffset: drawingOffset
        )
        guard bounds.hasCollision else { return defaultControlX }
        let rightDeviation = abs(bounds.maxRightControlX - defaultControlX)
        let leftDeviation = abs(bounds.minLeftControlX - defaultControlX)
        return rightDeviation <= leftDeviation ? bounds.maxRightControlX : bounds.minLeftControlX
    }

    private struct CollisionControlBounds {
        var maxRightControlX: CGFloat
        var minLeftControlX: CGFloat
        var hasCollision = false
    }

    private static func collisionControlBounds(
        from: CGPoint,
        to: CGPoint,
        defaultControlX: CGFloat,
        producerID: String,
        consumerID: String,
        nodePositions: [TeamNodePosition],
        drawingOffset: CGPoint
    ) -> CollisionControlBounds {
        let halfWidth = GraphTokens.nodeMaxWidth / 2
        let margin: CGFloat = 20
        var bounds = CollisionControlBounds(maxRightControlX: defaultControlX, minLeftControlX: defaultControlX)
        for position in nodePositions {
            guard let avoidance = nodeAvoidanceControls(
                position: position,
                from: from,
                to: to,
                defaultControlX: defaultControlX,
                producerID: producerID,
                consumerID: consumerID,
                drawingOffset: drawingOffset,
                paddedHalfWidth: halfWidth + margin
            ) else { continue }
            bounds.hasCollision = true
            bounds.maxRightControlX = max(bounds.maxRightControlX, avoidance.rightControlX)
            bounds.minLeftControlX = min(bounds.minLeftControlX, avoidance.leftControlX)
        }
        return bounds
    }

    private static func nodeAvoidanceControls(
        position: TeamNodePosition,
        from: CGPoint,
        to: CGPoint,
        defaultControlX: CGFloat,
        producerID: String,
        consumerID: String,
        drawingOffset: CGPoint,
        paddedHalfWidth: CGFloat
    ) -> (rightControlX: CGFloat, leftControlX: CGFloat)? {
        guard position.roleID != producerID && position.roleID != consumerID else { return nil }
        let nodeY = position.y + drawingOffset.y
        let nodeX = position.x + drawingOffset.x
        guard let progress = verticalProgress(nodeY: nodeY, fromY: from.y, toY: to.y) else { return nil }
        let bezierX = cubicBezierX(progress: progress, fromX: from.x, controlX: defaultControlX, toX: to.x)
        guard abs(bezierX - nodeX) < paddedHalfWidth else { return nil }
        let coefficient = 3 * progress * (1 - progress)
        guard coefficient > 0.01 else { return nil }
        let fromTerm = pow(1 - progress, 3) * from.x
        let toTerm = pow(progress, 3) * to.x
        return (
            rightControlX: (nodeX + paddedHalfWidth - fromTerm - toTerm) / coefficient,
            leftControlX: (nodeX - paddedHalfWidth - fromTerm - toTerm) / coefficient
        )
    }

    private static func verticalProgress(nodeY: CGFloat, fromY: CGFloat, toY: CGFloat) -> CGFloat? {
        guard nodeY > fromY && nodeY < toY else { return nil }
        let progress = (nodeY - fromY) / (toY - fromY)
        return (progress > 0.01 && progress < 0.99) ? progress : nil
    }

    /// Cubic Bezier X at parameter `progress`, with cp1.x = cp2.x = controlX.
    static func cubicBezierX(progress: CGFloat, fromX: CGFloat, controlX: CGFloat, toX: CGFloat) -> CGFloat {
        let inverse = 1 - progress
        return inverse * inverse * inverse * fromX
            + 3 * inverse * inverse * progress * controlX
            + 3 * inverse * progress * progress * controlX
            + progress * progress * progress * toX
    }
}

#if DEBUG
extension TeamGraphCanvasGeometry {
    /// Work-bound seam: linear probes performed by `collectConnections` since the
    /// last reset.
    ///
    /// Replaces a `measure {}` block whose docstring claimed a "< 0.5 ms" pin.
    /// `measure` fails only against a stored XCTest baseline and this repo has
    /// none (`find` for `*.xcbaseline` returns nothing), so that pin could not go
    /// red for any regression — including the O(N³) its own comment named. A
    /// counter is machine-independent, which is the doctrine
    /// `SearchExecutorCounterTests` already wrote down: the test target runs
    /// parallel and CI hardware is thermally variable, so a wall-clock threshold
    /// loose enough not to flake is too loose to catch anything.
    nonisolated static let _probes = Atomic<Int>(0)
    static func _testProbes() -> Int { _probes.load(ordering: .relaxed) }
    static func _testResetProbes() { _probes.store(0, ordering: .relaxed) }
}
#endif
