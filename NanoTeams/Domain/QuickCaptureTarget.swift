import Foundation

/// Addressee selected in the Quick Capture overlay (`⌃⌥⌘0`).
/// Persisted across launches via `UserDefaultsKeys.quickCaptureSelectedTarget`.
nonisolated enum QuickCaptureTarget: String, Codable, CaseIterable, Hashable, Sendable {
    case tasks
    case autovisor

    var displayName: String {
        switch self {
        case .tasks: "Tasks"
        case .autovisor: "Autovisor"
        }
    }
}

/// Why the Autovisor target inside Quick Capture cannot accept a chat message right now.
nonisolated enum QuickCaptureAutovisorUnavailableReason: String, Equatable, Hashable, Sendable {
    case noWorkFolder
    case disabled
    case externalAgent

    var title: String {
        switch self {
        case .noWorkFolder: "No Work Folder"
        case .disabled: "Autovisor Is Off"
        case .externalAgent: "External Agent Active"
        }
    }

    var message: String {
        switch self {
        case .noWorkFolder:
            "Open a work folder to chat with Autovisor."
        case .disabled:
            "Turn on Autovisor for this folder to chat here."
        case .externalAgent:
            "Autovisor is driven by an external agent. Switch to Built-in Model in Settings to chat here."
        }
    }
}
