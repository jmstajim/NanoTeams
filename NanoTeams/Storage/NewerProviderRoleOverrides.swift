import Foundation

/// The role overrides of a work folder's teams that name an LLM provider NanoTeams 2.0.0 does not
/// know — `teams.newer-providers.json`, beside `teams.json` (DEBTS Q-20, 2026-11-30).
///
/// 2.0.0 reads `teams.json` and rewrites it on any team edit and on the open that reconciles a
/// folder a newer build wrote. Its `LLMOverride` decodes an unknown provider as "inherit" and keeps
/// the address, so the role spoke 2.0.0's global wire to a Splash server, and its rewrite dropped
/// the provider for good. So such an override is stored here, in a file 2.0.0 never opens, and
/// `teams.json` keeps, for that role, what it held — the override 2.0.0 last had, or none — the
/// same two places every settings slot naming a provider has (`OlderReleaseSlotStorage`).
///
/// Reading applies this file's override to its role: each build keeps its own value for a role
/// 2.0.0 cannot represent. An entry whose team or role is gone applies to nothing and is dropped
/// by the next write, which rebuilds the file from the teams in memory.
nonisolated struct NewerProviderRoleOverrides: Codable, Equatable {

    static let currentSchemaVersion = 1

    var schemaVersion: Int
    var overrides: [Entry]

    nonisolated struct Entry: Codable, Equatable {
        var teamID: NTMSID
        var roleID: String
        var llmOverride: LLMOverride
    }

    init(overrides: [Entry]) {
        self.schemaVersion = Self.currentSchemaVersion
        self.overrides = overrides
    }

    /// `file` with each entry's override applied to its role. One pass over the roles, each
    /// looking its entry up by key: the side file holds at most one entry per role.
    func applied(to file: TeamsFile) -> TeamsFile {
        let byRole = Dictionary(
            overrides.map { (RoleKey(teamID: $0.teamID, roleID: $0.roleID), $0.llmOverride) },
            uniquingKeysWith: { _, last in last })
        guard !byRole.isEmpty else { return file }
        var file = file
        for t in file.teams.indices {
            for r in file.teams[t].roles.indices {
                let key = RoleKey(teamID: file.teams[t].id, roleID: file.teams[t].roles[r].id)
                if let override = byRole[key] { file.teams[t].roles[r].llmOverride = override }
            }
        }
        return file
    }

    /// A role's identity across both files: role ids are unique within their team.
    private struct RoleKey: Hashable {
        let teamID: NTMSID
        let roleID: String
    }

    /// What `file` stores for each role that has an override.
    private static func overridesByRole(in file: TeamsFile) -> [RoleKey: LLMOverride] {
        var byRole: [RoleKey: LLMOverride] = [:]
        for team in file.teams {
            for role in team.roles {
                if let override = role.llmOverride { byRole[RoleKey(teamID: team.id, roleID: role.id)] = override }
            }
        }
        return byRole
    }

    /// The two files a write of `file` produces: `teams.json`, with every override 2.0.0 cannot
    /// decode replaced by what `onDisk` holds for that role — 2.0.0's own value — and this file,
    /// `nil` when no role needs it.
    ///
    /// `onDisk` is read only when some role needs it. A value there that 2.0.0 cannot decode
    /// either — written by a build from before the split — is not kept: the role then has no
    /// override in `teams.json`, which 2.0.0 runs on its own global slot.
    static func split(_ file: TeamsFile, onDisk: () -> TeamsFile?) -> (teams: TeamsFile, side: Self?) {
        var teams = file
        var entries: [Entry] = []
        var stored: [RoleKey: LLMOverride]?
        for t in teams.teams.indices {
            for r in teams.teams[t].roles.indices {
                guard let override = teams.teams[t].roles[r].llmOverride, !override.isDecodableByOlderRelease
                else { continue }
                let key = RoleKey(teamID: teams.teams[t].id, roleID: teams.teams[t].roles[r].id)
                entries.append(Entry(teamID: key.teamID, roleID: key.roleID, llmOverride: override))
                if stored == nil { stored = onDisk().map(overridesByRole(in:)) ?? [:] }
                teams.teams[t].roles[r].llmOverride = stored?[key].flatMap { $0.isDecodableByOlderRelease ? $0 : nil }
            }
        }
        return (teams, entries.isEmpty ? nil : Self(overrides: entries))
    }
}

nonisolated extension LLMOverride {
    /// Whether NanoTeams 2.0.0 decodes this override as what it is: no provider (inherit) or one
    /// 2.0.0 knows, and nothing kept unread for a build newer than this one.
    var isDecodableByOlderRelease: Bool {
        unreadable == nil && OlderReleaseProviders.decodes(providerRawValue: provider?.rawValue)
    }
}
