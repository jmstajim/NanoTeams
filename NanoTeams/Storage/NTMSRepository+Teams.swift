import Foundation

/// The one reader and the one writer of a work folder's teams: `teams.json` and, beside it, the
/// role overrides that name an LLM provider NanoTeams 2.0.0 does not know
/// (`NewerProviderRoleOverrides`, DEBTS Q-20). Every read of the teams goes through `readTeams` (or
/// `applyingNewerProviderOverrides` on a file already read), every write of teams a person can have
/// edited through `writeTeams`, so no path can hand 2.0.0 an override it would mis-read, nor lose
/// one 2.0.0 cannot see. The bundled defaults a fresh or recovered folder starts from name no
/// provider, and are written as they are (`bootstrapIfNeeded`, `loadOrRecoverFile`).
extension NTMSRepository {

    /// The folder's teams, with this build's role overrides applied.
    func readTeams(paths: NTMSPaths) throws -> TeamsFile {
        applyingNewerProviderOverrides(to: try store.read(TeamsFile.self, from: paths.teamsJSON), paths: paths)
    }

    /// `file` — `teams.json` as read — with the side file's overrides applied. A missing or
    /// damaged side file applies nothing: it costs only itself, never the teams.
    func applyingNewerProviderOverrides(to file: TeamsFile, paths: NTMSPaths) -> TeamsFile {
        guard fileManager.fileExists(atPath: paths.teamsNewerProvidersJSON.path),
              let side = try? store.read(NewerProviderRoleOverrides.self, from: paths.teamsNewerProvidersJSON)
        else { return file }
        return side.applied(to: file)
    }

    /// Writes `file` as its two files. The side file is written BEFORE `teams.json`: a failure
    /// between the two then costs this write's edits, never an override of a role it did not
    /// touch — every Splash override is in the side file before `teams.json` stops carrying it.
    /// With no override left for it, the side file is removed after `teams.json` is written.
    func writeTeams(_ file: TeamsFile, paths: NTMSPaths) throws {
        let split = NewerProviderRoleOverrides.split(file) {
            try? store.read(TeamsFile.self, from: paths.teamsJSON)
        }
        if let side = split.side {
            try store.write(side, to: paths.teamsNewerProvidersJSON)
            try store.write(split.teams, to: paths.teamsJSON)
        } else {
            try store.write(split.teams, to: paths.teamsJSON)
            if fileManager.fileExists(atPath: paths.teamsNewerProvidersJSON.path) {
                try fileManager.removeItem(at: paths.teamsNewerProvidersJSON)
            }
        }
    }
}
