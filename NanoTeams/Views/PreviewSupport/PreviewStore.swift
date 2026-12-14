import SwiftUI

// MARK: - Preview Store

/// The one legal place a SwiftUI preview builds an `NTMSOrchestrator`.
///
/// ## Why this exists
///
/// `NTMSOrchestrator.init` leaves seven seams optional and every one of them resolves
/// **outward** — `llmExecutionService ?? LLMExecutionService(repository:, computerUse: .system)`
/// (the one line in the tree that hands the finalizer the real screenshot / AX / CGEvent
/// adapters), `searchEmbeddingClient ?? LMStudioEmbeddingClient()`, `embeddingLifecycle ??
/// EmbeddingModelLifecycleService()` (whose own default is a live `LLMClientRouter()`), and
/// `chatModelEnsurer: ChatModelEnsurer = .shared`, the process global. A forgotten argument
/// compiles cleanly. That is CLAUDE.md #49, and `OrchestratorTestConstructionPinTests` has
/// policed it for the TEST target since — but its scan roots are `NanoTeamsTests` and
/// `Ratchet` only, so 58 preview-support constructions under `Views/` were outside it.
///
/// **What is and is not measured.** Construction itself is inert: `NTMSRepository` stores two
/// values (its root arrives later at `openOrCreateWorkFolder`, which no preview calls), and the
/// orchestrator's init starts no timer and no `Task`. So this factory is not fixing observed
/// network traffic at canvas-open — it is closing the wiring, which a canvas *interaction*
/// reaches: `ExploratorySearchSettingsView`'s buttons call
/// `store.searchIndexCoordinator?.rebuild()`, which is a real embedding pass against whatever
/// server the developer has configured.
///
/// ## Keeping it complete
///
/// The argument list below is the closure of that `??` chain, and it has to stay that way as
/// the init grows. Two guards, because one would be a coincidence (CLAUDE.md #52):
/// `OrchestratorTestConstructionPinTests` derives the seam list from the init itself and now
/// checks this factory alongside the test one, and `coverage/tools/swiftui_declarations.py`
/// axis v1 records this file's constructions as the deliberate exception — so a change to
/// *this file's* site count is a review event, not a silent edit. That count is not restated
/// here: it moved from three to five on 2026-08-24 when the two catalog factories landed, and
/// this sentence still said "three" until the audit that found it. Ask the tool instead —
/// `python3 coverage/tools/swiftui_declarations.py --axis v1` (CLAUDE.md #100).
///
/// **A label is not a seam.** Both guards were satisfied while `LLMExecutionService`'s own
/// `clientFactory` stayed at `{ LLMClientRouter() }`: axis v1 ranks the construction and its
/// baseline `why` argued only about `computerUse`, while the Swift pin asserted the *label*
/// `llmExecutionService:` was present. A seam handed a collaborator is only closed if that
/// collaborator's own outward defaults are closed too — which is what
/// `testFactoriesCloseTheNestedSeamsTheyConstruct` now derives rather than trusts.
///
/// Deliberately not `#if DEBUG`: `#Preview` bodies compile in every configuration, and the
/// established precedent (`SidebarView.makePreviewStore`, `QuickCapturePanelPreview.makeStore`)
/// is a plain file-scope helper. It lives under `Views/`, which keeps it out of the tracked
/// coverage denominator for the reason `PreviewLocationPinTests` documents.
enum PreviewStore {

    /// An orchestrator with every outward-resolving seam closed — its own, and those of the
    /// collaborators it hands over.
    ///
    /// Callers that need seeded state (`snapshot`, `workFolderURL`, an active task) assign it
    /// afterwards, exactly as the hand-rolled helpers did before this factory existed.
    ///
    /// `downloadedModelStore` is the one seam a canvas may swap — for another store that also
    /// reaches nothing (`SplashDownloadedModelStore` makes no request), so the Downloaded Models
    /// card can be shown in that provider's state.
    static func make(
        downloadedModelStore: any DownloadedModelStore = InertDownloadedModelStore()
    ) -> NTMSOrchestrator {
        let locking = WorkFolderInstanceLocking.isolatingDefaultStorage()
        let repository = NTMSRepository(instanceLocking: locking)
        return NTMSOrchestrator(
            repository: repository,
            // TWO seams on one line, and naming only the first is how the second stayed open
            // until 2026-08-24. `.inert` is `computerUse`'s own default; naming it here is what
            // keeps the real screenshot / AX / CGEvent adapters out of a preview. `clientFactory`
            // is the one whose default is `{ LLMClientRouter() }` — reached from a canvas through
            // `startRun` → `runStep` → `performStreamingCall`, exactly as the test-side twin
            // records (`TestOrchestratorFactory`, "the FIFTH seam, and the one the doc above
            // missed"). One seam of two is a coincidence, not a defence (CLAUDE.md #52).
            llmExecutionService: LLMExecutionService(
                repository: repository,
                clientFactory: { InertLLMClient() },
                computerUse: .inert),
            embeddingLifecycle: EmbeddingModelLifecycleService(client: InertLLMClient()),
            searchEmbeddingClient: InertEmbeddingClient(),
            chatLifecycleClient: InertLLMClient(),
            teamGenerationClient: InertLLMClient(),
            // NOT `.shared`: a preview must not mutate the process-global ensurer that the
            // running app and any hand-loaded model share.
            chatModelEnsurer: ChatModelEnsurer(),
            downloadedModelStore: downloadedModelStore,
            // Spelled even though `.inert` is the default: a preview that opened a work folder
            // would otherwise read the developer's own configured servers off disk, and the
            // canvas is not a place to discover you have connected a brokerage account.
            mcpEnvironment: .inert,
            mcpCatalogueStore: MCPServerCatalogueStore(
                directory: FileManager.default.temporaryDirectory
                    .appendingPathComponent("nanoteams-preview-mcp", isDirectory: true)),
            hostedMCPEnvironment: .inert,
            hostedMCPAgentStore: HostedMCPAgentStore(
                directoryURL: FileManager.default.temporaryDirectory
                    .appendingPathComponent("nanoteams-preview-external-agents", isDirectory: true),
                // The inert environment's own storage: `InMemorySecureTokenStorage` exists only
                // in Debug, and this file compiles in every configuration — naming it here broke
                // the Release build from `ba020944` (2026-11-05) to 2026-11-13.
                secretStorage: HostedMCPEnvironment.inert.secretStorage()),
            // A canvas opening default storage must not take the lock of the NanoTeams the
            // developer is running there.
            workFolderLocking: locking
        )
    }

    /// A `ModelCatalog` that reaches nothing.
    ///
    /// The orchestrator is not the only type whose default resolves outward: this one's
    /// `clientFactory` defaults to `{ LLMClientRouter() }`, and it is injected into every
    /// preview that renders a model picker. Most of those hosts reach an UNCONDITIONAL
    /// first-appear `loadIfNeeded` from `.task` — directly or through an embedded
    /// `LLMOverrideEditor` / `ModelQuickPicker` / `LLMVisionCard` — so those canvases were
    /// issuing a real `GET` for the model list on open, and axis v1 could not see it because
    /// the seam is the DEFAULT ARGUMENT of a type whose own name is not a client. The axis
    /// now ranks the catalogs too, so this factory is what keeps the previews out of it.
    ///
    /// Neither count is restated here, and that is the correction rather than an omission:
    /// this comment said "eight previews … three of their hosts" and the second number was
    /// already wrong when it was written — it counts a TRANSITIVE reach, so it moves whenever
    /// any of those hosts gains or loses an embedded picker, while reading as settled
    /// (CLAUDE.md #100 — a count that understates the blast radius never trips the alarm that
    /// would expose it). Re-derive instead:
    ///
    ///     grep -rn 'PreviewStore.catalog()' NanoTeams --include='*.swift'      # the hosts
    ///     grep -rn -B6 'loadIfNeeded' NanoTeams/Views --include='*.swift' \
    ///       | grep -E '\.task'                                                # the fetchers
    // periphery:ignore - used in #Preview macros
    static func catalog() -> ModelCatalog {
        ModelCatalog(clientFactory: { InertLLMClient() })
    }

    /// A catalog whose every server, asked what it serves, answers `served` — the reading a
    /// model field's `.task` asks for (`ModelCatalog.loadModelField`) to auto-select Splash's
    /// served model — and, asked for a model's load details (Model Details), answers `details`.
    /// Still reaches nothing.
    // periphery:ignore - used in #Preview macros
    static func catalog(serving served: ServedModel?, details: ModelLoadDetails? = nil) -> ModelCatalog {
        ModelCatalog(clientFactory: { InertLLMClient(served: served, details: details) })
    }

    /// The model a Splash server on the owner's machine serves (measured 2026-11-30).
    // periphery:ignore - used in #Preview macros
    static let servedSplashModel = ServedModel(
        names: ["unsloth/Qwen3.6-35B-A3B-GGUF:UD-Q4_K_M"], contextLength: 131_072)!

    /// A `StoreConfiguration` over an in-memory store seeded with `values` (keyed as
    /// `StoreConfiguration.Keys` names them) — never `UserDefaults.standard`, which in a canvas
    /// is the developer's own settings. What lets a canvas show a slot as a NEWER build stored it
    /// (`UnreadableSettingNoticeRow`): seed a provider this build does not know.
    // periphery:ignore - used in #Preview macros
    static func configuration(_ values: [String: Any] = [:]) -> StoreConfiguration {
        StoreConfiguration(storage: PreviewConfigurationStorage(values))
    }

    /// An `EmbeddingModelCatalog` that reaches nothing. Same story, one card:
    /// `ExploratorySearchEmbeddingsCard` fetches from `.task` on first appear.
    // periphery:ignore - used in #Preview macros
    static func embeddingCatalog() -> EmbeddingModelCatalog {
        EmbeddingModelCatalog(clientFactory: { _ in InertLLMClient() })
    }

    /// A `BenchmarkSweepRunner` that reaches nothing.
    // periphery:ignore - used in #Preview macros
    static func benchmarkSweepRunner(store: NTMSOrchestrator) -> BenchmarkSweepRunner {
        let history = BenchmarkHistoryStore(
            directory: FileManager.default.temporaryDirectory
                .appendingPathComponent("nanoteams-preview-benchmarks", isDirectory: true))
        return BenchmarkSweepRunner(
            runner: GenerationBenchmarkRunner(
                client: InertLLMClient(),
                probe: InertServerProvenanceProbe(),
                store: history,
                isBusy: { [weak store] in store?.hasRunningTasks ?? false }),
            history: history,
            discovery: InertBenchmarkModelDiscovery(),
            isBusy: { [weak store] in store?.hasRunningTasks ?? false },
            settings: store.configuration)
    }
}

// MARK: - Inert Seams

/// A `ServerProvenanceProbe` that reaches nothing.
nonisolated struct InertServerProvenanceProbe: ServerProvenanceProbe {
    func serverProvenance(config: LLMConfig) async -> ServerProvenance { ServerProvenance() }
    func probeServingEngine(config: LLMConfig) async -> ServerProvenance.Engine? { nil }
}

/// A `BenchmarkModelDiscovering` that reaches nothing.
@MainActor
struct InertBenchmarkModelDiscovery: BenchmarkModelDiscovering {
    func chatModels(on server: BenchmarkServer) async -> BenchmarkDiscoveryOutcome { .answered([]) }
    func isAnswering(_ server: BenchmarkServer) async -> Bool { false }
}

/// An `EmbeddingClient` that reaches nothing.
///
/// Returns a correctly-shaped answer rather than throwing: a preview that renders an empty
/// results list is a useful preview, and one that renders an error banner is a misleading one.
nonisolated struct InertEmbeddingClient: EmbeddingClient {
    func embed(texts: [String], config: EmbeddingConfig) async throws -> [[Float]] {
        texts.map { _ in [] }
    }
}

/// A `ConfigurationStorage` that keeps everything in memory, for a canvas: a preview's
/// `StoreConfiguration()` otherwise reads and WRITES `UserDefaults.standard`, the developer's own
/// settings.
nonisolated final class PreviewConfigurationStorage: ConfigurationStorage, @unchecked Sendable {
    // Main-thread only in practice (a canvas); locked anyway, because `@unchecked Sendable` is a
    // promise and `Theme.current` reads storage off the main thread.
    private let lock = NSLock()
    private var values: [String: Any]

    init(_ values: [String: Any] = [:]) { self.values = values }

    private func withLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    func string(forKey key: String) -> String? { withLock { values[key] as? String } }
    func bool(forKey key: String) -> Bool { withLock { (values[key] as? Bool) ?? false } }
    func data(forKey key: String) -> Data? { withLock { values[key] as? Data } }
    func object(forKey key: String) -> Any? { withLock { values[key] } }
    func set(_ value: Any?, forKey key: String) {
        withLock {
            if let value { values[key] = value } else { _ = values.removeValue(forKey: key) }
        }
    }
    func removeObject(forKey key: String) { withLock { _ = values.removeValue(forKey: key) } }
}

/// An `LLMClient` that reaches nothing.
///
/// Every member answers "nothing here" in its own vocabulary — an immediately-finished stream,
/// empty catalogues, `nil` capabilities — so a preview renders its empty state instead of
/// hanging on a socket. The model-lifecycle members throw, because silently reporting success
/// for a load that never happened is the failure mode `LLMClientRouter` was split up to end.
nonisolated struct InertLLMClient: LLMClient {
    /// What a server that chooses its model answers it serves — `nil`, the default, is "nothing
    /// learned". Set by a canvas via `PreviewStore.catalog(serving:)`; a fixed value, so the
    /// client still reaches nothing.
    var served: ServedModel?
    /// What `modelLoadDetails` answers — `nil`, the default, is "the server told nothing". A
    /// fixed value, set by a canvas showing Model Details (`PreviewStore.catalog(serving:details:)`).
    var details: ModelLoadDetails?

    func servedModel(config: LLMConfig) async -> ServedModelReading {
        guard config.provider.modelChosenByServer, let served else { return .unknown }
        return .served(served)
    }

    private struct Unavailable: LocalizedError {
        var errorDescription: String? { "No LLM server in a preview." }
    }

    func streamChat(
        config: LLMConfig,
        messages: [ChatMessage],
        tools: [ToolSchema],
        logger: NetworkLogger?,
        stepID: String?,
        roleName: String?
    ) -> AsyncThrowingStream<StreamEvent, Error> {
        AsyncThrowingStream { $0.finish() }
    }

    func fetchModels(config: LLMConfig, visionOnly: Bool) async throws -> [LLMModelInfo] { [] }

    func fetchEmbeddingModels(config: LLMConfig) async throws -> [String] { [] }

    func loadModel(
        provider: LLMProvider,
        modelName: String,
        baseURLString: String
    ) async throws -> String {
        throw Unavailable()
    }

    func unloadModel(
        provider: LLMProvider,
        instanceID: String,
        baseURLString: String
    ) async throws {
        throw Unavailable()
    }

    func listLoadedInstances(
        provider: LLMProvider,
        baseURLString: String
    ) async throws -> LoadedInstanceListing {
        throw Unavailable()
    }

    func modelSupportsVision(config: LLMConfig) async -> Bool? { nil }

    func modelContextLength(config: LLMConfig) async -> Int? { nil }

    func modelLoadDetails(config: LLMConfig) async -> ModelLoadDetails? { details }
}

/// A `DownloadedModelStore` that reaches nothing.
///
/// The seam this factory forgot on its first draft — caught by
/// `OrchestratorTestConstructionPinTests.testThePreviewFactoryStubsEverySeam` the first time it
/// ran, which is the entire argument for deriving the seam list from the init instead of
/// restating it. Its outward default is `DownloadedModelStoreRouter()`, which lists and DELETES
/// files on the model host.
nonisolated struct InertDownloadedModelStore: DownloadedModelStore {

    func listDownloaded(config: LLMConfig) async throws -> [DownloadedModel] { [] }

    func deletionCapability(config: LLMConfig) async -> DownloadedModelDeletion {
        .unavailable(reason: "No model host in a preview.")
    }

    /// Deliberately a no-op rather than a throw: the capability above already tells the UI
    /// deletion is impossible here, so nothing should reach this — and if something does, a
    /// preview must not be the thing that reports a failed delete.
    func delete(modelID: String, config: LLMConfig) async throws {}

    func storageLocationDescription(config: LLMConfig) async -> String? { nil }
}
