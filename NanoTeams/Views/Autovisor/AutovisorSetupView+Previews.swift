import SwiftUI

/// The Autovisor start page's states from mocked facts, for a design review rendered through
/// `./render_preview.sh` — one `#Preview` per state, one per line (the renderer picks by index).
// periphery:ignore - used in #Preview macros below
enum AutovisorSetupPreview {
    static func builtInIntegrationsOff() -> AutovisorSetupPresentation {
        presentation(driver: .builtInModel)
    }

    /// Personal Assistant goal with mixed simplified access & macOS permission states:
    /// Calendar Read & Write (needs grant), Reminders Read (authorized → quiet),
    /// Contacts Read-only (denied → System Settings action).
    static func builtInIntegrationsMixed() -> AutovisorSetupPresentation {
        let policy = MacOSIntegrationPolicy.default
            .applyingQuickAccess(.readAndAskWrite, for: .calendar)
            .applyingQuickAccess(.readOnly, for: .reminders)
            .applyingQuickAccess(.readOnly, for: .contacts)
        return presentation(
            driver: .builtInModel,
            persistedGoal: AutovisorGoalPresets.personalAssistant.goalText,
            macOSPolicy: policy,
            macOSPermissionStatuses: [
                .calendar: .notDetermined,
                .reminders: .authorized,
                .contacts: .denied,
            ]
        )
    }

    /// Custom policy preserved from full Settings (Auto Judge + empty allowlist + write-only
    /// on Calendar) and restricted permission on Reminders; Contacts stays off.
    static func builtInCustomIntegration() -> AutovisorSetupPresentation {
        var policy = MacOSIntegrationPolicy.default
            .applyingQuickAccess(.readAndAskWrite, for: .calendar)
            .applyingQuickAccess(.readOnly, for: .reminders)
        policy.calendar.create = .autoJudge
        policy.calendar.allowlistScope = .selectedOnly
        policy.calendar.allowedNames = []
        return presentation(
            driver: .builtInModel,
            persistedGoal: AutovisorGoalPresets.personalAssistant.goalText,
            macOSPolicy: policy,
            macOSPermissionStatuses: [
                .calendar: .writeOnly,
                .reminders: .restricted,
                .contacts: .notDetermined,
            ]
        )
    }

    /// An agent holds a token and the server listens: nothing is missing.
    static func externalReady() -> AutovisorSetupPresentation {
        presentation(driver: .externalAgent, agentCount: 1)
    }

    static func externalWithNoAgent() -> AutovisorSetupPresentation {
        presentation(driver: .externalAgent, agentCount: 0)
    }

    static func externalWithServerOff() -> AutovisorSetupPresentation {
        presentation(driver: .externalAgent, externalAgentsEnabled: false, listenerState: .stopped, agentCount: 1)
    }

    private static func presentation(
        driver: AutovisorDriver,
        persistedGoal: String = "",
        externalAgentsEnabled: Bool = true,
        listenerState: HostedMCPListenerState = .listening(port: 47321),
        agentCount: Int = 1,
        macOSPolicy: MacOSIntegrationPolicy = .default,
        macOSPermissionStatuses: [MacOSIntegrationKind: MacOSPermissionStatus] = [:],
        requestingMacOSPermissions: Set<MacOSIntegrationKind> = []
    ) -> AutovisorSetupPresentation {
        AutovisorSetupPresentation.make(
            driver: driver,
            persistedGoal: persistedGoal,
            externalAgentsEnabled: externalAgentsEnabled,
            listenerState: listenerState,
            configuredPort: 47321,
            agentCount: agentCount,
            macOSPolicy: macOSPolicy,
            macOSPermissionStatuses: macOSPermissionStatuses,
            requestingMacOSPermissions: requestingMacOSPermissions
        )
    }
}

/// The page with the environment its goal composer reads.
// periphery:ignore - used in #Preview macros below
private struct AutovisorSetupPreviewHost: View {
    let presentation: AutovisorSetupPresentation
    var theme: Theme = .terminal
    var colorScheme: ColorScheme = .dark
    @State private var store = PreviewStore.make()

    var body: some View {
        let _ = PreviewFixtures.applyTheme(theme)
        AutovisorSetupContent(presentation: presentation, actions: .inert)
            .environment(store)
            .environment(store.engineState)
            .environment(store.configuration)
            .environment(store.streamingPreviewManager)
            .environment(DictationService())
            .fontDesign(.monospaced)
            .preferredColorScheme(colorScheme)
            .frame(width: 800, height: 760)
    }
}

#Preview("Built-in — integrations off") { AutovisorSetupPreviewHost(presentation: AutovisorSetupPreview.builtInIntegrationsOff()) }
#Preview("Built-in — integrations mixed") { AutovisorSetupPreviewHost(presentation: AutovisorSetupPreview.builtInIntegrationsMixed()) }
#Preview("Built-in — custom integration") { AutovisorSetupPreviewHost(presentation: AutovisorSetupPreview.builtInCustomIntegration()) }
#Preview("Built-in — integrations mixed (Blush)") { AutovisorSetupPreviewHost(presentation: AutovisorSetupPreview.builtInIntegrationsMixed(), theme: .blush, colorScheme: .light) }
#Preview("External agent — ready") { AutovisorSetupPreviewHost(presentation: AutovisorSetupPreview.externalReady()) }
#Preview("External agent — no agent yet") { AutovisorSetupPreviewHost(presentation: AutovisorSetupPreview.externalWithNoAgent()) }
#Preview("External agent — server off") { AutovisorSetupPreviewHost(presentation: AutovisorSetupPreview.externalWithServerOff()) }
