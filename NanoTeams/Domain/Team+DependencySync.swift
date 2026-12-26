import Foundation

nonisolated extension Team {

    /// Sync system role artifact dependencies with their templates.
    ///
    /// - producesArtifacts: synced unconditionally.
    /// - requiredArtifacts: only adds artifacts present in template but missing from stored,
    ///   AND whose producer exists in the team (prevents breaking teams with absent roles).
    /// - Skips Supervisor roles (their requiredArtifacts are set per-team, not from generic template).
    /// - Returns true if any changes were made.
    @discardableResult
    mutating func syncSystemRoleDependencies(
        templates: [String: SystemRoleTemplate],
        teamProducers: Set<String>
    ) -> Bool {
        var teamChanged = false
        for roleIndex in roles.indices {
            let role = roles[roleIndex]
            guard role.isSystemRole, !role.isSupervisor,
                  let systemRoleID = role.systemRoleID,
                  let template = templates[systemRoleID] else { continue }

            var roleChanged = false

            if Set(role.dependencies.producesArtifacts) != Set(template.dependencies.producesArtifacts) {
                roles[roleIndex].dependencies.producesArtifacts = template.dependencies.producesArtifacts
                roleChanged = true
            }

            let currentRequired = Set(role.dependencies.requiredArtifacts)
            let templateRequired = Set(template.dependencies.requiredArtifacts)
            let addable = templateRequired.subtracting(currentRequired).filter { teamProducers.contains($0) }
            if !addable.isEmpty {
                roles[roleIndex].dependencies.requiredArtifacts.append(contentsOf: addable.sorted())
                roleChanged = true
            }

            if roleChanged {
                roles[roleIndex].updatedAt = MonotonicClock.shared.now()
                teamChanged = true
            }
        }

        if teamChanged {
            updatedAt = MonotonicClock.shared.now()
        }
        return teamChanged
    }
}
