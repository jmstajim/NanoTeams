import Foundation

/// Conversion between `AutovisorCommand` and `ToolSignal`, kept in `Services/Tools` so
/// `Domain/` carries no dependency on `ToolSignal`.
nonisolated extension AutovisorCommand {

    init?(signal: ToolSignal?) {
        guard let signal,
              let command = Self.decodeQuery(signal)
                  ?? Self.decodeSetup(signal)
                  ?? Self.decodeVerbControl(signal)
                  ?? Self.decodeMessaging(signal)
        else { return nil }
        self = command
    }

    var toolSignal: ToolSignal {
        querySignal ?? setupSignal ?? verbControlSignal ?? messagingSignal
    }

    private static func decodeQuery(_ signal: ToolSignal) -> AutovisorCommand? {
        switch signal {
        case .listTasks:
            .listTasks
        case .taskStatus(let taskID):
            .taskStatus(taskID: taskID)
        case .waitForEvents:
            .waitForEvents
        default:
            nil
        }
    }

    private static func decodeSetup(_ signal: ToolSignal) -> AutovisorCommand? {
        switch signal {
        case .createManagedTask(let title, let brief, let teamID):
            .createManagedTask(title: title, brief: brief, teamID: teamID)
        case .scheduleTask(let taskID, let intervalMinutes):
            .scheduleTask(taskID: taskID, intervalMinutes: intervalMinutes)
        case .setWorkFolderContext(let content):
            .setWorkFolderContext(content: content)
        default:
            nil
        }
    }

    private static func decodeVerbControl(_ signal: ToolSignal) -> AutovisorCommand? {
        switch signal {
        case .controlTask(let taskID, let verb):
            .controlTask(taskID: taskID, verb: verb)
        case .manageRole(let taskID, let roleID, let verb):
            .manageRole(taskID: taskID, roleID: roleID, verb: verb)
        default:
            nil
        }
    }

    private static func decodeMessaging(_ signal: ToolSignal) -> AutovisorCommand? {
        switch signal {
        case .answerTaskQuestion(let taskID, let answer, let roleID):
            .answerTaskQuestion(taskID: taskID, answer: answer, roleID: roleID)
        case .messageTask(let taskID, let text, let roleID):
            .messageTask(taskID: taskID, text: text, roleID: roleID)
        default:
            nil
        }
    }

    private var querySignal: ToolSignal? {
        switch self {
        case .listTasks:
            .listTasks
        case .taskStatus(let taskID):
            .taskStatus(taskID: taskID)
        case .waitForEvents:
            .waitForEvents
        default:
            nil
        }
    }

    private var setupSignal: ToolSignal? {
        switch self {
        case .createManagedTask(let title, let brief, let teamID):
            .createManagedTask(title: title, brief: brief, teamID: teamID)
        case .scheduleTask(let taskID, let intervalMinutes):
            .scheduleTask(taskID: taskID, intervalMinutes: intervalMinutes)
        case .setWorkFolderContext(let content):
            .setWorkFolderContext(content: content)
        default:
            nil
        }
    }

    private var verbControlSignal: ToolSignal? {
        switch self {
        case .controlTask(let taskID, let verb):
            .controlTask(taskID: taskID, verb: verb)
        case .manageRole(let taskID, let roleID, let verb):
            .manageRole(taskID: taskID, roleID: roleID, verb: verb)
        default:
            nil
        }
    }

    private var messagingSignal: ToolSignal {
        switch self {
        case .answerTaskQuestion(let taskID, let answer, let roleID):
            .answerTaskQuestion(taskID: taskID, answer: answer, roleID: roleID)
        case .messageTask(let taskID, let text, let roleID):
            .messageTask(taskID: taskID, text: text, roleID: roleID)
        case .listTasks, .taskStatus, .waitForEvents,
             .createManagedTask, .scheduleTask, .setWorkFolderContext,
             .controlTask, .manageRole:
            preconditionFailure("Handled by querySignal, setupSignal, or verbControlSignal: \(self)")
        }
    }
}
