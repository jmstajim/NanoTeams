import Foundation

/// The orchestrator's MCP surface: build the manager, point it at the open folder, and take it
/// down on the four paths that end a folder's life.
extension NTMSOrchestrator {

    /// Builds the manager once, on the first folder open.
    ///
    /// **Not gated on `hasRealWorkFolder`.** A chat-mode team in default storage is a normal
    /// way to use this app, and an MCP server is just as useful there. What a missing folder
    /// costs is the per-folder opt-out file and the frame log — both of which degrade to
    /// "everything the catalogue allows" and "no log", neither of which is a reason to
    /// withhold the feature.
    ///
    /// Built AFTER `apply(snapshot)` so the folder is known, and BEFORE `refreshAgentSkills`
    /// so the first step of a run already sees the catalogue.
    func setUpMCPServerManager() async {
        if mcpServerManager == nil {
            mcpServerManager = MCPServerManager(
                catalogueStore: mcpCatalogueStore, environment: mcpEnvironment)
        }
        await mcpServerManager?.setWorkFolder(paths: workFolderURL.map { NTMSPaths(workFolderRoot: $0) })
    }

    /// Stops every connection. Called from a folder switch, a reset, a close, and from quit.
    func tearDownMCPServerManager(budget: TimeInterval = MCPConstants.shutdownBudget) async {
        await mcpServerManager?.shutdown(budget: budget)
    }

    /// What a step freezes at entry. `.empty` when no manager exists, which is what makes a
    /// prompt built without MCP byte-identical to one built before this feature existed.
    // periphery:ignore - protocol conformance (LLMStateDelegate)
    var mcpTools: MCPToolsSnapshot? {
        mcpServerManager?.snapshot
    }

    /// The single shutdown step the termination delegate runs.
    ///
    /// All three branches run in PARALLEL, and the parallelism is the point: the delegate has
    /// about five seconds in total, the search index write can use most of them on a large
    /// folder, and running the MCP client or hosted MCP server teardown after it would leave
    /// sessions and `wait_for_events` connections hanging for however long the index took.
    /// None of the three can fail the others — all are best-effort by construction.
    func shutdownForTermination() async {
        externalAutovisorReadinessSignal.wakeAll(reason: .shuttingDown)
        async let searchIndex: Void = tearDownSearchIndexCoordinator()
        async let mcp: Void = tearDownMCPServerManager(budget: MCPConstants.shutdownBudget)
        async let hostedMCP: Void = BoundedAsyncShutdown.run(
            { [weak self] in await self?.shutdownHostedMCPForTermination() },
            budget: BoundedAsyncShutdown.hostedMCPShutdownBudget
        )
        _ = await (searchIndex, mcp, hostedMCP)
        // The activity log writes on its own queue; whatever it still holds — a summary line,
        // a full call — reaches the disk before the process does not. LAST, not first: the waits
        // woken above, and the calls the hosted server's teardown ends, record their rows while
        // this function is suspended in the await.
        externalActivityLog.flush()
    }
}

/// Bounded-timeout runner for best-effort async shutdown steps.
///
/// Lives in `Services/Core` rather than `AppTerminationDelegate` so `NTMSOrchestrator`
/// does not reach up into the `App` layer while the delegate reuses the same implementation.
@MainActor
enum BoundedAsyncShutdown {
    /// Budget for the hosted loopback MCP server teardown branch inside `shutdownForTermination()` (§7.1).
    static let hostedMCPShutdownBudget: Duration = .seconds(1)

    /// Runs `work`, giving up after `timeout`.
    ///
    /// A race between two unstructured tasks rather than a task group, because a group cannot
    /// express it: the group only returns once every child has finished, and cancelling the
    /// loser does not help — the work is a `Data.write(options: .atomic)` into an actor, which
    /// observes no cancellation. On timeout the save is therefore ABANDONED, not stopped; it
    /// finishes, or doesn't, into a process that is already exiting.
    static func run(
        _ work: @escaping @MainActor () async -> Void, budget timeout: Duration
    ) async {
        await run(work, within: timeout)
    }

    static func run(
        _ work: @escaping @MainActor () async -> Void, within timeout: Duration
    ) async {
        let gate = Gate()
        Task { @MainActor in
            await work()
            gate.open()
        }
        Task { @MainActor in
            try? await Task.sleep(for: timeout)
            gate.open()
        }
        await gate.wait()
    }

    /// Opens once, for whichever racer gets there first.
    ///
    /// Both racers run on the main actor and `wait()` has no suspension point before it stores
    /// the continuation, so "once" needs no lock and there is no window in which `open()` can
    /// land between the `isOpen` check and the store.
    @MainActor
    private final class Gate {
        private var continuation: CheckedContinuation<Void, Never>?
        private var isOpen = false

        func open() {
            guard !isOpen else { return }
            isOpen = true
            continuation?.resume()
            continuation = nil
        }

        func wait() async {
            guard !isOpen else { return }
            await withCheckedContinuation { continuation = $0 }
        }
    }
}
