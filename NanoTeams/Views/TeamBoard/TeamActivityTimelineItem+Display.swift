import SwiftUI

// MARK: - Activity Notification Display Tokens

nonisolated extension ActivityNotificationType {

    func color(isChatMode: Bool) -> Color {
        switch self {
        case .supervisorInput: return isChatMode ? Colors.textTertiary : Colors.warning
        case .failed: return Colors.error
        // A Pause is the one action that stops the work, and wears the colour a paused role does.
        case .supervisorEvent(let event, _): return event.kind == .runPaused ? Colors.warning : Colors.success
        }
    }

    /// Pre-computed tint fill paired with ``color(isChatMode:)``, for the card background
    /// behind the notification body.
    ///
    /// A second switch rather than `color(...).opacity(...)`: the notification types resolve
    /// to a CLOSED set of three tokens, so every tint is known ahead of time and the design
    /// system already ships it. `DynamicTintOpacity` is reserved for colours that arrive as a
    /// parameter — see `ActivityFeedIconAvatar`, which takes one.
    func tintColor(isChatMode: Bool) -> Color {
        switch self {
        case .supervisorInput: return isChatMode ? Colors.neutralTint : Colors.warningTint
        case .failed: return Colors.errorTint
        // A card's block. An event is no card (`SupervisorEventRow`), so this arm only
        // completes the switch.
        case .supervisorEvent: return Colors.successTint
        }
    }
}
