import Foundation

/// Stateless validation and resolution of team meeting participants.
///
/// The Supervisor is the human. It is never a meeting participant and never an
/// `ask_teammate` target: an LLM turn "as the Supervisor" would be the model speaking for
/// the user, and the role has no prompt to speak from. Until 2026-09-07 a
/// `supervisorCanBeInvited` seat allowed exactly that on every single-role bundled team.
/// The rejection below and the omission from `availableTeammatesList` are unconditional.
enum MeetingParticipantResolver {

    // MARK: - Participant Filtering

    /// Filters and resolves requested participant IDs for a team meeting.
    /// Returns valid Role values and rejection reasons for invalid participants.
    static func filterParticipants(
        participantIDs: [String],
        initiatingRole: Role,
        team: Team?,
        teamSettings: TeamSettings
    ) -> (participants: [Role], rejectedReasons: [String]) {
        var participants: [Role] = []
        var rejectedReasons: [String] = []

        for participantID in participantIDs {
            switch evaluateParticipant(
                participantID: participantID,
                initiatingRole: initiatingRole,
                team: team,
                teamSettings: teamSettings
            ) {
            case .accepted(let role):
                participants.append(role)
            case .rejected(let reason):
                rejectedReasons.append(reason)
            }
        }
        return (participants, rejectedReasons)
    }

    private enum ParticipantEvaluation {
        case accepted(Role)
        case rejected(String)
    }

    private static func evaluateParticipant(
        participantID: String,
        initiatingRole: Role,
        team: Team?,
        teamSettings: TeamSettings
    ) -> ParticipantEvaluation {
        guard let role = resolveRole(for: participantID, in: team) else {
            return .rejected("\(participantID) (unknown role)")
        }
        if role.baseID == initiatingRole.baseID {
            return .rejected("\(role.displayName) (you — already a participant)")
        }
        let teamRole = team?.findRole(byIdentifier: participantID)
        if team != nil, teamRole == nil {
            return .rejected("\(role.displayName) (not a team member)")
        }
        if role == .supervisor || teamRole?.isSupervisor == true {
            return .rejected("\(role.displayName) (the Supervisor — not a meeting participant)")
        }
        let resolvedTeamRoleID = teamRole?.id ?? participantID
        if !teamSettings.invitableRoles.isEmpty && !teamSettings.invitableRoles.contains(resolvedTeamRoleID) {
            return .rejected("\(role.displayName) (not in invitable roles)")
        }
        return .accepted(role)
    }

    private static func resolveRole(for participantID: String, in team: Team?) -> Role? {
        if let builtIn = Role.builtInRole(for: participantID) {
            return builtIn
        }
        return team?.findRole(byIdentifier: participantID).map(Role.fromDefinition)
    }

    // MARK: - Available Teammates List

    /// Returns a comma-separated string of available teammate identifiers,
    /// excluding the specified role and respecting team settings.
    static func availableTeammatesList(
        team: Team?,
        teamSettings: TeamSettings,
        excludeRoleID: String
    ) -> String {
        guard let team else {
            let supervisorID = Role.builtInID(.supervisor)
            let filteredIDs = Role.allBuiltInIDs.filter { $0 != excludeRoleID && $0 != supervisorID }
            return filteredIDs.isEmpty ? "none" : filteredIDs.sorted().joined(separator: ", ")
        }
        let descriptions = team.roles
            .filter { isInvitableTeammate($0, excludeRoleID: excludeRoleID, invitableRoles: teamSettings.invitableRoles) }
            .map { $0.systemRoleID ?? $0.id }
            .sorted()
        return descriptions.isEmpty ? "none" : descriptions.joined(separator: ", ")
    }

    private static func isInvitableTeammate(
        _ role: TeamRoleDefinition, excludeRoleID: String, invitableRoles: Set<String>
    ) -> Bool {
        if role.id == excludeRoleID || role.systemRoleID == excludeRoleID { return false }
        if role.isSupervisor { return false }
        return invitableRoles.isEmpty || invitableRoles.contains(role.id)
    }
}
