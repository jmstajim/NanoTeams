import SwiftUI

// MARK: - App Dependency Wiring

/// The cross-object wiring the main window performs once, on appear.
///
/// Lifted out of `NanoTeamsApp.body`'s `.onAppear` because that closure is dead under
/// XCTest by construction: `body` returns `Color.clear` when `isRunningTests`, so the
/// entire `else` branch — every one of these hand-offs — shipped unverified. What was
/// unverified is not decoration:
///
/// - `store.quickCaptureFormState` is the bridge the LLM pipeline drains queued
///   Supervisor messages through (`consumeQueuedSupervisorMessage`). Unset, every
///   queued message is silently dropped on the next iteration.
/// - `dictation.userSelectedLocalesProvider` is a CLOSURE, not a snapshot, precisely so
///   a Settings change mid-session is picked up. Installed as an array it would freeze
///   at launch-time locales.
/// - the LLM endpoint provider has the same live-read contract, and a stale capture
///   would poll the previous server forever after a provider flip.
///
/// The two providers are exposed separately from `wire` so their live-read contract is
/// assertable without constructing an `LLMStatusMonitor` (whose poll task is private)
/// or a `DictationService`.
@MainActor
enum AppDependencyWiring {

    /// The locale provider handed to `DictationService`.
    ///
    /// Returns a closure over `store`, not a resolved `[Locale]`: `DictationService`
    /// calls it on every `start()` and on every `hasUserSelectedLocales` read, so the
    /// user adding a language in Settings must take effect without a relaunch.
    /// Unparseable identifiers are `Locale`'s problem, not ours — `Locale(identifier:)`
    /// is non-failable and yields a locale that simply matches no installed model.
    static func dictationLocaleProvider(store: NTMSOrchestrator) -> () -> [Locale] {
        { store.configuration.dictationLocaleIdentifiers.map { Locale(identifier: $0) } }
    }

    /// The endpoint provider handed to `LLMStatusMonitor`.
    ///
    /// Same live-read contract, for the same reason: the monitor polls on a 120 s timer
    /// and must observe a URL or provider change committed in Settings rather than the
    /// values that happened to be current at launch. Returns both halves together
    /// because a provider without its matching URL probes the wrong path
    /// (`LLMProvider.reachabilityProbePath` differs between LM Studio and Ollama).
    static func llmEndpointProvider(
        store: NTMSOrchestrator
    ) -> @MainActor () -> (baseURL: String, provider: LLMProvider) {
        { (store.configuration.llmBaseURLString, store.configuration.llmProvider) }
    }

    /// The reachability reader handed to the store for `folder_status` (§8.1, §4.6).
    ///
    /// `nil` until the monitor has probed once: before that `isReachable` is its initial `false`,
    /// which would tell an external agent the server is down when nobody has asked yet.
    /// When cache is older than ~30s, triggers an asynchronous `checkNow()` (2s timeout).
    /// Weak on the monitor — the App owns it.
    static func llmReachabilityProvider(
        monitor: LLMStatusMonitor,
        store: NTMSOrchestrator? = nil,
        now: @escaping @MainActor () -> Date = { Date() }
    ) -> @MainActor () async -> LLMReachabilityStatus {
        var lastSeenGeneration: Int? = store?.configuration.llmEndpointGeneration
        return { [weak monitor, weak store] in
            guard let monitor else { return LLMReachabilityStatus() }
            let now = now()
            let currentGeneration = store?.configuration.llmEndpointGeneration
            let generationMoved = currentGeneration != nil
                && lastSeenGeneration != nil
                && currentGeneration != lastSeenGeneration
            if let last = monitor.lastCheckedAt {
                if monitor.hasStaleEndpoint || generationMoved || now.timeIntervalSince(last) > 30 {
                    _ = await monitor.checkNow()
                }
            } else {
                _ = await monitor.checkNow()
            }
            lastSeenGeneration = currentGeneration
            return LLMReachabilityStatus(
                reachable: monitor.lastCheckedAt != nil ? monitor.isReachable : nil,
                checkedAt: monitor.lastCheckedAt
            )
        }
    }

    /// Adopts every non-nil served-model reading into matching persisted settings slots — handed
    /// to `LLMStatusMonitor.onServedModelRead`. Unlike `onServedModelChange`, this also runs when
    /// the server still serves the same model as an earlier poll (e.g. after switching
    /// Splash → LM Studio → Splash with `llmModelName == ""` while no settings window is open).
    /// Weak on the store: the App owns it.
    static func servedModelReadHandler(
        store: NTMSOrchestrator
    ) -> @MainActor (LLMStatusMonitor.ServedModelReport) -> Void {
        { [weak store] report in
            store?.configuration.adoptServedModel(
                report.model,
                baseURL: report.endpoint.baseURL,
                provider: report.endpoint.provider)
        }
    }

    /// What a change of the polled server's served model updates — handed to
    /// `LLMStatusMonitor.onServedModelChange`.
    ///
    /// Every reading reaches the execution service, which forgets what it memoized about models
    /// on that server and records the window the listing states (`noteServedModel`), AND updates
    /// matching persisted settings slots (`StoreConfiguration.adoptServedModel`) — the first
    /// reading included, so Splash auto-selects its currently served model from launch. Only a
    /// REAL change (`previous` known and different) re-fetches the model pickers' catalogue for
    /// that server, through its own refresh: a server restarted with another model must not go
    /// on offering the old one, while a first reading confirms what was fetched.
    ///
    /// Weak on both: the App owns them.
    static func servedModelChangeHandler(
        store: NTMSOrchestrator, catalog: ModelCatalog
    ) -> @MainActor (LLMStatusMonitor.ServedModelChange) -> Void {
        { [weak store, weak catalog] change in
            store?.llmExecutionService.noteServedModel(
                change.current, baseURLString: change.endpoint.baseURL)
            store?.configuration.adoptServedModel(
                change.current,
                baseURL: change.endpoint.baseURL,
                provider: change.endpoint.provider)
            guard change.previous != nil, let catalog else { return }
            let url = change.endpoint.baseURL
            let provider = change.endpoint.provider
            Task { @MainActor in
                for visionOnly in [false, true]
                    where catalog.hasLoaded(url, provider: provider, visionOnly: visionOnly) {
                    await catalog.refresh(url: url, provider: provider, visionOnly: visionOnly)
                }
            }
        }
    }

    /// Installs every hand-off the main window used to perform inline.
    ///
    /// `quickCapture` is a parameter rather than `QuickCaptureController.shared` so a
    /// test can wire a controller whose `HotkeyManager` is a double — `setup` registers
    /// real system-wide Carbon hotkeys, and a test that claimed ⌃⌥⌘0 for the duration
    /// of the run would take it from the developer's machine.
    static func wire(
        store: NTMSOrchestrator,
        dictation: DictationService,
        quickCapture: QuickCaptureController,
        statusMonitor: LLMStatusMonitor,
        modelCatalog: ModelCatalog
    ) {
        quickCapture.panelContentBuilder = QuickCapturePanelContentFactory.makeContentView
        quickCapture.setup(store: store, dictation: dictation)
        // Weak on the store's side — QuickCaptureController owns the strong reference.
        store.quickCaptureFormState = quickCapture.formState
        store.onQuickCaptureStateChanged = { [weak quickCapture] in
            quickCapture?.refreshPanelIfVisible()
        }
        dictation.userSelectedLocalesProvider = dictationLocaleProvider(store: store)
        // Sync settings, monitor reading, and cached picker catalogues immediately when a step or
        // tool resolves Splash's served model before the next periodic status-monitor poll runs.
        store.llmExecutionService.onServedModelObserved = { [weak store, weak statusMonitor] served, baseURL, provider in
            store?.configuration.adoptServedModel(served, baseURL: baseURL, provider: provider)
            statusMonitor?.noteServed(served, baseURL: baseURL, provider: provider)
        }
        // Before the first poll, so its reading is not missed.
        statusMonitor.onServedModelRead = servedModelReadHandler(store: store)
        statusMonitor.onServedModelChange = servedModelChangeHandler(store: store, catalog: modelCatalog)
        statusMonitor.startMonitoring(endpointProvider: llmEndpointProvider(store: store))
        store.llmReachability = llmReachabilityProvider(monitor: statusMonitor, store: store)
    }
}
