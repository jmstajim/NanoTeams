import Foundation

// MARK: - Bundled Content Fingerprint

/// A stable hash of everything the version-bump reconcile ships.
///
/// The reconcile gate is `MARKETING_VERSION`, not content — deliberately, so a
/// user's edits to a system role's prompt survive until the next app upgrade
/// rather than being reverted whenever a bundled string changes.
///
/// The cost of that choice is a silent one: editing a bundled prompt WITHOUT
/// bumping `MARKETING_VERSION` reaches no existing work folder at all, and
/// nothing says so. `BundledContentFingerprintPinTests` closes that by failing
/// when this value moves, with a message pointing at the version to bump.
///
/// It exists so that omission is loud. Its one runtime READER, added 2026-09-06, does not
/// change that: `NetworkLogger.createProvenanceRecord` stamps this value into the run log so
/// a request can be traced back to the bundled prompts that produced it. Nothing branches on
/// it, and it is still computed once per process.
nonisolated enum BundledContentFingerprint {

    /// FNV-1a over exactly the fields `applyBundledContentUpdates` writes.
    ///
    /// Enumerated field by field rather than encoding the teams wholesale: the
    /// bundled models stamp `createdAt`/`updatedAt` from `MonotonicClock` at
    /// construction, so a whole-object encode produces a DIFFERENT value on
    /// every launch — a pin on it would fail constantly and be disabled within a
    /// day. Listing the fields also keeps the fingerprint honest: it moves when
    /// shipped content moves, and not otherwise.
    ///
    /// Computed once per process.
    static let current: String = compute(bundled: Team.defaultTeams + [TeamTemplateFactory.autovisor()])

    /// Internal so a test can fingerprint two rosters that differ in one field and prove
    /// the field is folded — `current` is a single value and cannot show that.
    static func compute(bundled teams: [Team]) -> String {
        var hasher = FingerprintHasher()
        let encoder = JSONCoderFactory.makePersistenceEncoder()

        // Teams, sorted by templateID so array order can't move the value.
        for team in teams.sorted(by: { ($0.templateID ?? "") < ($1.templateID ?? "") }) {
            hasher.foldTeam(team)
        }
        hasher.foldTemplates()
        hasher.foldTools(encoder: encoder)
        return String(hasher.hash, radix: 16)
    }

    private struct FingerprintHasher {
        var hash: UInt64 = 0xcbf5_2913_1c93_1e00

        mutating func fold(_ data: Data) {
            for byte in data {
                hash ^= UInt64(byte)
                hash = hash &* 0x1000_0000_01b3
            }
        }

        mutating func fold(_ string: String) { fold(Data(string.utf8)) }
        mutating func fold(_ isSet: Bool) { fold(isSet ? "1" : "0") }

        mutating func fold(_ strings: [String]) {
            // Sorted: `toolIDs` order is not itself shipped content.
            for string in strings.sorted() {
                fold(string)
                fold("\u{1}")
            }
        }

        mutating func foldTeam(_ team: Team) {
            fold(team.templateID ?? "")
            fold(team.systemPromptTemplate)
            fold(team.consultationPromptTemplate)
            fold(team.meetingPromptTemplate)
            // `team.settings` is deliberately NOT folded: it carries
            // `Set<String>` members (`invitableRoles`, `acceptanceCheckpoints`)
            // that encode in per-process hash order, so including it made the
            // fingerprint differ on every launch. A pin that fails constantly is
            // a pin everyone disables. Settings changes therefore still need the
            // version bump remembered by hand — narrower coverage, but coverage
            // that works.

            // Step 1 writes these ten fields on every system role.
            for role in team.roles.sorted(by: { ($0.systemRoleID ?? "") < ($1.systemRoleID ?? "") }) {
                foldRole(role)
            }
            // Step 4 adds missing system artifacts AND refreshes the ones it has. The name is
            // the identity (`id` is its slug), but the DESCRIPTION is shipped content in its own
            // right: `PromptBuilder+TeamContext` puts it on the wire beside the role's prompt.
            // Folding the name alone let a description edit ship with no version bump and reach
            // nobody — the exact silence this whole value exists to break (2026-09-12).
            for artifact in team.artifacts.filter(\.isSystemArtifact).sorted(by: { $0.id < $1.id }) {
                foldArtifact(artifact)
            }
        }

        private mutating func foldRole(_ role: TeamRoleDefinition) {
            fold(role.systemRoleID ?? "")
            fold(role.prompt)
            fold(role.meetingGuidance ?? "")
            fold(role.toolIDs)
            fold(role.dependencies.requiredArtifacts)
            fold(role.dependencies.producesArtifacts)
            fold(role.icon)
            fold(role.iconColor)
            fold(role.iconBackground)
            fold(role.usePlanningPhase)
        }

        private mutating func foldArtifact(_ artifact: TeamArtifact) {
            fold(artifact.id)
            fold(artifact.name)
            fold(artifact.icon)
            fold(artifact.mimeType)
            fold(artifact.description)
        }

        mutating func foldTemplates() {
            // Step 2 resolves templates through this map for teams whose bundled
            // counterpart may be absent, so it is shipped content in its own right.
            for key in SystemTemplates.templateConfigs.keys.sorted() {
                fold(key)
                if let config = SystemTemplates.templateConfigs[key] {
                    fold(config.system)
                    fold(config.consultation)
                    fold(config.meeting)
                }
            }
        }

        mutating func foldTools(encoder: JSONEncoder) {
            // Step 5 merges built-in tool definitions.
            for tool in ToolDefinitionRecord.defaultDefinitions().sorted(by: { $0.id < $1.id }) {
                fold(tool.id)
                fold(tool.name)
                fold(tool.prompt)
                fold(tool.isBuiltIn)
                if let data = try? encoder.encode(tool.parameters) { fold(data) }
            }
        }
    }
}
