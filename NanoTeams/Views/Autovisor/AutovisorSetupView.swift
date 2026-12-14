import AppKit
import SwiftUI

/// The Autovisor's start page — driver, goal, simplified macOS integrations (built-in model), **Enable**. Shown by
/// `MainLayoutView.autovisorDetail` whenever `store.autovisorDetailPane == .setup`, which is
/// every switched-off state of both drivers:
///
/// • **First run** — the built-in manager was never created (`autovisorTaskID == nil`).
/// • **Re-enable** — the Autovisor is switched off. Disabling keeps the manager's task, so
///   this page replaces the chat (or the external agent's pane) for the whole off period;
///   the conversation is untouched and comes back on the next enable.
///
/// The store-facing half: builds `AutovisorSetupPresentation` and hands it, with its
/// actions, to `AutovisorSetupContent` — split so the page renders from mocked facts in
/// `AutovisorSetupView+Previews.swift`.
///
/// Enable (from the content, `actions.enable`):
/// 1. `updateAutovisorGoal` persists the edited goal.
/// 2. `setAutovisorEnabled(true)` flips the settings flag; under the built-in driver
///    `ensureAutovisorTask` creates the manager team-then-task on first run, or re-arms the
///    review recurrence for an existing one.
/// 3. `autovisorDetail` re-evaluates: the route is now the chat or the agent's pane.
///    No explicit navigation push — the body re-render IS the route.
struct AutovisorSetupView: View {
    @Environment(NTMSOrchestrator.self) private var store
    @Environment(\.openWindow) private var openWindow

    @State private var macOSStatuses: [MacOSIntegrationKind: MacOSPermissionStatus] = [:]
    @State private var requestingMacOSKinds: Set<MacOSIntegrationKind> = []

    var body: some View {
        AutovisorSetupContent(
            presentation: Self.presentation(
                of: store,
                macOSPermissionStatuses: resolvedMacOSStatuses(),
                requestingMacOSPermissions: requestingMacOSKinds
            ),
            actions: AutovisorSetupContent.Actions(
                selectDriver: { driver in
                    Task { await store.setAutovisorDriver(driver) }
                },
                openExternalAgents: {
                    SettingsNavigation.open(tab: .externalAgents, using: openWindow)
                },
                toggleMacOSIntegration: { kind, enabled in
                    store.configuration.macOSIntegrationsPolicy =
                        store.configuration.macOSIntegrationsPolicy.togglingQuickAccess(for: kind, enabled: enabled)
                },
                setMacOSIntegrationAccess: { kind, access in
                    store.configuration.macOSIntegrationsPolicy =
                        store.configuration.macOSIntegrationsPolicy.applyingQuickAccess(access, for: kind)
                },
                requestMacOSPermission: { kind in
                    await requestMacOSPermission(for: kind)
                },
                openMacOSPrivacySettings: { kind in
                    openMacOSPrivacySettings(for: kind)
                },
                openMacOSIntegrationsSettings: {
                    SettingsNavigation.open(tab: .autovisor, using: openWindow)
                },
                // Ordering matters: `setAutovisorEnabled(true)` → `ensureAutovisorTask` reads
                // the persisted goal when seeding a new manager's brief, so the goal is written
                // FIRST and the brief and the goal start in lock-step.
                enable: { goal in
                    await store.updateAutovisorGoal(goal)
                    await store.setAutovisorEnabled(true)
                }
            )
        )
        .onAppear {
            refreshMacOSStatuses()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshMacOSStatuses()
        }
    }

    static func presentation(
        of store: NTMSOrchestrator,
        macOSPermissionStatuses: [MacOSIntegrationKind: MacOSPermissionStatus] = [:],
        requestingMacOSPermissions: Set<MacOSIntegrationKind> = []
    ) -> AutovisorSetupPresentation {
        // The agent store is not observable; its revision is what changes on add/revoke.
        _ = store.hostedMCPAgentsRevision
        return AutovisorSetupPresentation.make(
            driver: store.workFolder?.settings.autovisorDriver ?? .builtInModel,
            persistedGoal: store.workFolder?.settings.autovisorGoal ?? "",
            externalAgentsEnabled: store.configuration.externalAgentsEnabled,
            listenerState: store.hostedMCPListenerState,
            configuredPort: store.effectiveHostedMCPPort,
            agentCount: store.hostedMCPAgentStore.agents.count,
            macOSPolicy: store.configuration.macOSIntegrationsPolicy,
            macOSPermissionStatuses: macOSPermissionStatuses,
            requestingMacOSPermissions: requestingMacOSPermissions
        )
    }

    private func resolvedMacOSStatuses() -> [MacOSIntegrationKind: MacOSPermissionStatus] {
        var resolved: [MacOSIntegrationKind: MacOSPermissionStatus] = [:]
        for kind in MacOSIntegrationKind.allCases {
            resolved[kind] = macOSStatuses[kind] ?? store.macOSAdapters.authorizationStatus(for: kind)
        }
        return resolved
    }

    private func refreshMacOSStatuses() {
        var updated: [MacOSIntegrationKind: MacOSPermissionStatus] = [:]
        for kind in MacOSIntegrationKind.allCases {
            updated[kind] = store.macOSAdapters.authorizationStatus(for: kind)
        }
        macOSStatuses = updated
    }

    private func requestMacOSPermission(for kind: MacOSIntegrationKind) async {
        guard requestingMacOSKinds.insert(kind).inserted else { return }
        defer { requestingMacOSKinds.remove(kind) }
        macOSStatuses[kind] = await store.macOSAdapters.requestAccess(for: kind)
    }

    private func openMacOSPrivacySettings(for kind: MacOSIntegrationKind) {
        if !NSWorkspace.shared.open(kind.privacySettingsURL) {
            store.lastErrorMessage =
                "Could not open System Settings. Enable \(kind.displayName) access in "
                    + "System Settings → Privacy & Security → \(kind.displayName)."
        }
    }
}
