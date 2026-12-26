import Foundation
import XCTest
@testable import NanoTeams

// MARK: - Headless Result

struct HeadlessResult {
    enum Outcome: String {
        case success
        case timeout
        case failed
        case error
        /// The run never started: another NanoTeams process holds the work folder
        /// (`WorkFolderInstanceLock` — one process per folder, D-M18 C1). Nothing was run in it
        /// and nothing was written to it, so the receipt says `failed`, not `ran`
        /// (`HeadlessConfigLocator.Receipt.afterRun`).
        case folderInUse
    }

    var outcome: Outcome
    var taskID: Int?
    var runID: Int?
    var duration: TimeInterval
    var roleResults: [RoleResult]
    var artifacts: [ArtifactResult]
    var errors: [String]
    var inputTokens: Int = 0
    var outputTokens: Int = 0
    /// The prompt-prefix cache misses the app reported during the run (`PrefixCacheReporter`),
    /// `nil` where the run never reached the point of reporting any (an error before start).
    var prefixCacheMisses: PrefixCacheMissSummary?

    /// `PrefixCacheReporter`'s counts, as a run artifact. Until 2026-11-30 they lived only in
    /// memory and in a banner for the on-screen task — which a headless run never has — so a live
    /// run could not say whether the app had reported a miss at all.
    struct PrefixCacheMissSummary: Equatable {
        var missCount: Int
        var discardedTokens: Int
        /// `PrefixCachePolicy.CauseClass` raw value → count.
        var byCause: [String: Int]
        /// `LLMCallOwner.displayName` → count.
        var byOwner: [String: Int]

        @MainActor
        init(_ reporter: PrefixCacheReporter) {
            missCount = reporter.missCount
            discardedTokens = reporter.discardedTokensTotal
            byCause = Dictionary(uniqueKeysWithValues: reporter.countsByCause.map { ($0.key.rawValue, $0.value) })
            byOwner = reporter.countsByOwner
        }
    }

    struct RoleResult {
        var stepID: String
        var roleName: String
        var status: RoleExecutionStatus
        var stepStatus: StepStatus?
        var messageCount: Int
        /// Calls that reached a handler or an approval gate — one row each in `tool_calls.jsonl`.
        var toolCallCount: Int
        /// Calls the model made that never ran (`HeadlessRunner.toolCallCounts(of:)`).
        var toolCallsNotRun: Int
    }

    struct ArtifactResult {
        var name: String
        var contentPreview: String
        var fullContentLength: Int
    }
}

// MARK: - Headless Runner

@MainActor
final class HeadlessRunner {

    private let config: HeadlessConfig
    private let makeOrchestrator: @MainActor (StoreConfiguration) -> NTMSOrchestrator
    /// `nil` when the config names no MCP server.
    private let mcp: HeadlessMCPSetup.Prepared?
    private var orchestrator: NTMSOrchestrator!

    /// - Parameter makeOrchestrator: the orchestrator for this run, built from the
    ///   configuration `makeConfiguration` assembles. `run_headless.sh` leaves it nil and gets
    ///   the real one — a headless run is SUPPOSED to talk to the configured server; an
    ///   offline test hands in `TestOrchestrator.make` around a client that never answers, to
    ///   drive the timeout arm without a server (`HeadlessRunnerTimeoutTests`).
    init(config: HeadlessConfig,
         makeOrchestrator: (@MainActor (StoreConfiguration) -> NTMSOrchestrator)? = nil) {
        self.config = config
        // Prepared here rather than inside the closure so the runner can read back which
        // tools it approved — and so a config naming no server leaves `nil`, which keeps the
        // orchestrator on the inert environment that cannot open a socket.
        let mcp = HeadlessMCPSetup.prepare(config: config)
        self.mcp = mcp
        self.makeOrchestrator = makeOrchestrator ?? { configuration in
            // NTMS-ALLOW-REAL-LLM-CLIENT: production-intent driver — a headless run is
            // SUPPOSED to talk to the configured LLM server, whichever provider, so this is the
            // one place under NanoTeamsTests/ that must NOT route through
            // `TestOrchestrator.make`.
            NTMSOrchestrator(
                repository: NTMSRepository(),
                configuration: configuration,
                mcpEnvironment: mcp?.environment ?? .inert,
                mcpCatalogueStore: mcp?.catalogueStore)
        }
    }

    /// The run's configuration: a FRESH install plus exactly the fields the config names.
    ///
    /// Built on `InMemoryConfigurationStorage`, never on `UserDefaults.standard`. The test
    /// host is `NanoTeams.app` (`TEST_HOST` in the project), so the default storage is the
    /// developer's live app preferences: until 2026-09-07 every headless run inherited them —
    /// the audit of that day measured under the developer's Semi-automatic bash mode and
    /// Auto computer-use while recording "the default" — and wrote seven fields back into
    /// them through `didSet`. Isolated in both directions now: nothing leaks in, nothing
    /// leaks out, and a re-run on any machine reads the same settings. Static and
    /// LLM-free so `HeadlessConfigTests` can pin it without a server.
    static func makeConfiguration(config: HeadlessConfig) -> StoreConfiguration {
        let configuration = StoreConfiguration(storage: InMemoryConfigurationStorage())
        configuration.llmProvider = config.resolvedProvider
        configuration.llmBaseURLString = config.resolvedBaseURL
        configuration.llmModelName = config.resolvedModel
        if let retries = config.maxLLMRetries {
            configuration.maxLLMRetries = retries
        }
        // Enable logging so network_log.jsonl and tool_calls.jsonl are written
        configuration.loggingEnabled = true
        // Configure vision model (enables analyze_image tool)
        if let visionModel = config.visionModel, !visionModel.isEmpty {
            configuration.visionModelName = visionModel
            if let visionURL = config.visionBaseURL, !visionURL.isEmpty {
                configuration.visionBaseURLString = visionURL
            }
        }
        // Absent ⇒ the fresh-install default the storage already holds (Manual), which an
        // autonomous run withholds `bash` under; `"manual"` (Semi-automatic) keeps it.
        if let bashMode = config.bashMode {
            configuration.bashMode = bashMode
        }
        // Absent ⇒ fresh-install defaults on `InMemoryConfigurationStorage`:
        // `bashJudgeEnabled = true`, `bashRestrictionLevel = .standard`, `bashSandboxEnabled = true`.
        if let bashJudgeEnabled = config.bashJudgeEnabled {
            configuration.bashJudgeEnabled = bashJudgeEnabled
        }
        if let bashRestrictionLevel = config.bashRestrictionLevel {
            configuration.bashRestrictionLevel = bashRestrictionLevel
        }
        if let bashSandboxEnabled = config.bashSandboxEnabled {
            configuration.bashSandboxEnabled = bashSandboxEnabled
        }
        // Absent ⇒ fresh-install defaults on `InMemoryConfigurationStorage`:
        // `computerUseMode = .manual`, `computerUseJudgeEnabled = true`,
        // `computerUseRestrictionLevel = .standard`.
        if let computerUseMode = config.computerUseMode {
            configuration.computerUseMode = computerUseMode
        }
        if let computerUseJudgeEnabled = config.computerUseJudgeEnabled {
            configuration.computerUseJudgeEnabled = computerUseJudgeEnabled
        }
        if let computerUseRestrictionLevel = config.computerUseRestrictionLevel {
            configuration.computerUseRestrictionLevel = computerUseRestrictionLevel
        }
        // Absent ⇒ `auto`, the fresh-install default the storage holds — a run then measures
        // whatever the provider reports for the model, which is the production path.
        if let preference = config.toolCallingPreference {
            configuration.toolCallingPreference = preference
        }
        if config.macOSIntegrationsEnabled != nil
            || config.macOSJudgeEnabled != nil
            || config.macOSJudgeRestrictionLevel != nil {
            var policy = configuration.macOSIntegrationsPolicy
            if let enabled = config.macOSIntegrationsEnabled { policy.masterEnabled = enabled }
            if let judgeEnabled = config.macOSJudgeEnabled { policy.judgeEnabled = judgeEnabled }
            if let level = config.macOSJudgeRestrictionLevel { policy.judgeRestrictionLevel = level }
            configuration.macOSIntegrationsPolicy = policy
        }
        // Stated rather than inherited, even though it matches the default: a headless run is
        // a MEASUREMENT, and how many roles it may run at once changes both its wall-clock and
        // its prompt-cache behaviour. Leaving it implicit is how a run silently measures
        // whatever the reader last picked in Settings.
        configuration.roleConcurrencyMode = .providerLimited
        return configuration
    }

    func run() async -> HeadlessResult {
        let startTime = Date()

        // 1. Validate project path
        let projectURL = URL(fileURLWithPath: config.projectPath)
        guard FileManager.default.fileExists(atPath: config.projectPath) else {
            return errorResult("Project path does not exist: \(config.projectPath)", startTime: startTime)
        }

        // 2. Create orchestrator (LM Studio needs no API keys). Its CONFIGURATION is
        // built in memory: the test host is NanoTeams.app itself, so the default
        // `StoreConfiguration()` would read — and, through `didSet`, WRITE — the
        // developer's own app settings.
        let configuration = Self.makeConfiguration(config: config)
        orchestrator = makeOrchestrator(configuration)
        let provider = config.resolvedProvider
        if provider.modelChosenByServer {
            switch await orchestrator.llmExecutionService.resolveServedModel(
                config: configuration.globalLLMConfig)
            {
            case .resolved(let resolved):
                configuration.llmModelName = resolved.modelName
            case .foreignServer(let message):
                return errorResult(message, startTime: startTime)
            }
        }

        print("[HEADLESS] Provider: \(provider.rawValue) | \(config.resolvedBaseURL) | \(configuration.llmModelName)")
        print("[HEADLESS] Bash mode: \(configuration.bashMode.rawValue) | bashJudgeEnabled: \(configuration.bashJudgeEnabled) (level: \(configuration.bashRestrictionLevel.rawValue)) | bashSandboxEnabled: \(configuration.bashSandboxEnabled) | Computer-use mode: \(configuration.computerUseMode.rawValue) | computerUseJudgeEnabled: \(configuration.computerUseJudgeEnabled) (level: \(configuration.computerUseRestrictionLevel.rawValue)) | Tool calling: \(configuration.toolCallingPreference.rawValue) (fresh in-memory configuration; only the config's fields override)")

        // 4. Open project
        await orchestrator.openWorkFolder(projectURL)
        if orchestrator.workFolderHeldByAnotherProcess != nil {
            // The developer's NanoTeams (or another run) has this folder open. The open's own
            // refusal names the holder's PID and what to do; the folder was left untouched.
            let refusal = orchestrator.lastErrorMessage ?? "This work folder is open in another NanoTeams process."
            print("[HEADLESS] ERROR: \(refusal)")
            return HeadlessResult(
                outcome: .folderInUse, duration: Date().timeIntervalSince(startTime),
                roleResults: [], artifacts: [], errors: [refusal])
        }
        if let error = orchestrator.lastErrorMessage {
            return errorResult("openWorkFolder failed: \(error)", startTime: startTime)
        }

        // 4-bis. Trust-on-first-use, once the servers have answered. Approving before the
        // catalogue arrives would silently produce a run with no tools, which reads exactly
        // like a run whose model ignored them.
        if let mcp, let manager = orchestrator.mcpServerManager {
            await HeadlessMCPSetup.waitForCatalogues(
                manager: manager, budget: MCPConstants.connectTimeout)
            let approved = HeadlessMCPSetup.approveConfiguredTools(
                manager: manager, servers: mcp.servers)
            for (slug, tools) in approved.sorted(by: { $0.key < $1.key }) {
                print("[HEADLESS] MCP \(slug): approved \(tools.count) tool(s)"
                    + (tools.isEmpty ? "" : " — \(tools.joined(separator: ", "))"))
            }
            for connection in manager.connections {
                print("[HEADLESS] MCP \(connection.config.slug): \(connection.status.displayLabel)")
            }
        }

        // 5. Switch team if needed.
        //
        // `templateID` first, then the display NAME. The name arm is what lets a team that
        // exists only in a work folder be measured: `Team.duplicate` clears `templateID`, so an
        // imported or hand-built team matches on nothing else, and a bundled template cannot be
        // compared against a candidate that the harness is unable to select. Order matters —
        // templateID is the stable identity and a rename must not silently pick another team.
        if let templateName = config.teamTemplate,
           let wf = orchestrator.workFolder,
           let team = wf.teams.first(where: { $0.templateID == templateName })
           ?? wf.teams.first(where: { $0.name == templateName }) {
            await orchestrator.switchTeam(to: team.id)
            print("[HEADLESS] Team: \(team.name)")
        }

        // 6. Set scheme if provided
        if let scheme = config.selectedScheme {
            await orchestrator.mutateWorkFolder { proj in
                proj.settings.selectedScheme = scheme
            }
            print("[HEADLESS] Scheme: \(scheme)")
        }

        // 7. Set work folder context if provided
        if let context = config.workFolderContext {
            await orchestrator.updateWorkFolderContext(context)
        }

        // 8. Create task
        guard let taskID = await orchestrator.createTask(
            title: config.taskTitle,
            supervisorTask: config.supervisorTask
        ) else {
            return errorResult(
                "createTask failed: \(orchestrator.lastErrorMessage ?? "unknown")",
                startTime: startTime
            )
        }
        print("[HEADLESS] Task created: \(String(taskID).prefix(8))... — \"\(config.taskTitle)\"")

        // 9. Set supervisorMode to autonomous for headless runs (and grant configured MCP servers to the active team's roles)
        await orchestrator.mutateWorkFolder { [mcp] wf in
            if let index = wf.teams.firstIndex(where: { $0.id == wf.activeTeamID }) {
                wf.teams[index].settings.supervisorMode = .autonomous
                if let servers = mcp?.servers {
                    HeadlessMCPSetup.grantConfiguredServers(to: &wf.teams[index], servers: servers)
                }
            }
        }

        // 10. Start run
        await orchestrator.startRun(taskID: taskID)
        print("[HEADLESS] Run started (supervisorMode: autonomous | bash: \(configuration.bashMode.rawValue) | bashJudgeEnabled: \(configuration.bashJudgeEnabled) | bashSandboxEnabled: \(configuration.bashSandboxEnabled) | computerUse: \(configuration.computerUseMode.rawValue) | computerUseJudgeEnabled: \(configuration.computerUseJudgeEnabled) (level: \(configuration.computerUseRestrictionLevel.rawValue)))")

        // 11. Poll for completion
        let result = await pollUntilComplete(taskID: taskID, startTime: startTime)

        // 12. Auto-close if all roles done
        let engineState = orchestrator.engineState.taskEngineStates[taskID]
        if engineState == .done || engineState == .needsAcceptance {
            _ = await orchestrator.closeTask(taskID: taskID)
        }

        return result
    }

    // MARK: - Polling

    private func pollUntilComplete(taskID: Int, startTime: Date) async -> HeadlessResult {
        let timeout = config.resolvedTimeout
        let pollNanos: UInt64 = 2_000_000_000 // 2 seconds

        while true {
            let elapsed = Date().timeIntervalSince(startTime)

            if elapsed >= timeout {
                print("[HEADLESS] TIMEOUT after \(Int(elapsed))s")
                // The engine is LIVE at this point and the process is about to leave it.
                // Pause it — what the GUI's Pause writes and what `StatusRecoveryService`
                // would write at the folder's next open — instead of exiting with `.running`
                // on disk. A stranded `.running` step pins its team against the bundled-content
                // reconcile (`NTMSRepository.busyRoleIDs`), and because the open's recovery
                // runs AFTER that reconcile has read the evidence, the next run in the folder
                // still measured the OLD templates (MeditationApp task 60, 2026-09-11). The
                // result is built after the pause so the receipt reports the state the task
                // was left in.
                await orchestrator.pauseRun(taskID: taskID)
                return buildResult(taskID: taskID, outcome: .timeout, startTime: startTime,
                                   errors: ["Timeout after \(Int(elapsed))s"])
            }

            let state = orchestrator.engineState.taskEngineStates[taskID] ?? .pending

            switch state {
            case .done, .needsAcceptance:
                print("[HEADLESS] Run completed (\(state.rawValue))")
                return buildResult(taskID: taskID, outcome: .success, startTime: startTime)

            case .failed:
                let errors = Self.failureErrors(
                    run: orchestrator.loadedTask(taskID)?.runs.last,
                    lastErrorMessage: orchestrator.lastErrorMessage)
                print("[HEADLESS] Run FAILED: \(errors.joined(separator: " | "))")
                return buildResult(taskID: taskID, outcome: .failed, startTime: startTime,
                                   errors: errors)

            case .paused:
                print("[HEADLESS] Engine paused — resuming...")
                await orchestrator.resumeRun(taskID: taskID)

            case .running, .pending, .needsSupervisorInput:
                printProgress(taskID: taskID, elapsed: elapsed)
            }

            try? await Task.sleep(for: .nanoseconds(pollNanos))
        }
    }

    private func printProgress(taskID: Int, elapsed: TimeInterval) {
        guard let task = orchestrator.loadedTask(taskID),
              let run = task.runs.last else { return }

        let working = run.roleStatuses
            .filter { $0.value == .working }
            .map(\.key)
        let doneCount = run.roleStatuses
            .filter { $0.value == .done || $0.value == .accepted }
            .count
        let total = run.roleStatuses.count

        let workingNames = working.isEmpty ? "—" : working.joined(separator: ", ")
        print("[HEADLESS] \(Int(elapsed))s | Done: \(doneCount)/\(total) | Working: \(workingNames)")
    }

    // MARK: - Result Building

    /// A step's calls split the way `tool_calls.jsonl` splits them: `ran` reached a handler or
    /// an approval gate (each has a row there), `notRun` never did — no result at all, or the
    /// `CANCELLED` envelope a paused batch, an abandoned hold or a terminal that stopped the
    /// turn before its calls (`recordCallsNotRun`) answers with, none of which is logged.
    ///
    /// Until 2026-11-30 `toolCallCount` was `step.toolCalls.count`: native1 and native3 reported
    /// 22 against 21 rows, the 22nd being the auto-finish turn's `ask_supervisor`, which never ran.
    static func toolCallCounts(of step: StepExecution) -> (ran: Int, notRun: Int) {
        let notRun = step.toolCalls.count { call in
            guard let resultJSON = call.resultJSON else { return true }
            return ToolExecutionResult.synthetic(for: call, outputJSON: resultJSON, isError: call.isError ?? false)
                .isCancellationEnvelope
        }
        return (step.toolCalls.count - notRun, notRun)
    }

    /// What a FAILED run reports: each failed step's own failure reason (`StepExecution
    /// .failureReason`, the durable record), in the run's step order; the orchestrator's banner
    /// slot only when no step recorded one; "Engine failed" only when neither says anything.
    ///
    /// Until 2026-11-30 this was the banner slot alone. It is single-shot (CLAUDE.md Swift Style
    /// #5), so it held nothing when the strict served-model check failed a step ("Engine failed"
    /// beside a full sentence on the step), and an earlier pre-send budget warning when the
    /// failure was the overflow it warned about (Splash live runs `strict`, `pt1`).
    static func failureErrors(run: Run?, lastErrorMessage: String?) -> [String] {
        let reasons = (run?.steps ?? [])
            .filter { $0.status == .failed }
            .compactMap(\.failureReason)
        if !reasons.isEmpty { return reasons }
        if let lastErrorMessage, !lastErrorMessage.isEmpty { return [lastErrorMessage] }
        return ["Engine failed"]
    }

    private func buildResult(
        taskID: Int,
        outcome: HeadlessResult.Outcome,
        startTime: Date,
        errors: [String] = []
    ) -> HeadlessResult {
        let task = orchestrator.loadedTask(taskID)
        let run = task.flatMap { $0.runs.last }
        let team = orchestrator.resolvedTeam(for: task)

        var roleResults: [HeadlessResult.RoleResult] = []
        if let run {
            for (stepID, status) in run.roleStatuses {
                let roleDef = team.roles.first(where: { $0.id == stepID })
                let step = run.steps.first(where: { $0.effectiveRoleID == stepID })
                let calls = step.map(Self.toolCallCounts(of:)) ?? (ran: 0, notRun: 0)
                roleResults.append(HeadlessResult.RoleResult(
                    stepID: stepID,
                    roleName: roleDef?.name ?? stepID,
                    status: status,
                    stepStatus: step?.status,
                    messageCount: step?.messages.count ?? 0,
                    toolCallCount: calls.ran,
                    toolCallsNotRun: calls.notRun
                ))
            }
        }

        var artifactResults: [HeadlessResult.ArtifactResult] = []
        if let run {
            for step in run.steps {
                for artifact in step.artifacts {
                    artifactResults.append(HeadlessResult.ArtifactResult(
                        name: artifact.name,
                        contentPreview: "",
                        fullContentLength: 0
                    ))
                }
            }
        }

        var totalInput = 0
        var totalOutput = 0
        if let run {
            for step in run.steps {
                if let usage = step.tokenUsage {
                    totalInput += usage.inputTokens
                    totalOutput += usage.outputTokens
                }
            }
        }

        return HeadlessResult(
            outcome: outcome,
            taskID: taskID,
            runID: run?.id,
            duration: Date().timeIntervalSince(startTime),
            roleResults: roleResults,
            artifacts: artifactResults,
            errors: errors,
            inputTokens: totalInput,
            outputTokens: totalOutput,
            prefixCacheMisses: HeadlessResult.PrefixCacheMissSummary(orchestrator.prefixCacheReporter)
        )
    }

    private func errorResult(_ message: String, startTime: Date) -> HeadlessResult {
        print("[HEADLESS] ERROR: \(message)")
        return HeadlessResult(
            outcome: .error,
            duration: Date().timeIntervalSince(startTime),
            roleResults: [],
            artifacts: [],
            errors: [message]
        )
    }
}
