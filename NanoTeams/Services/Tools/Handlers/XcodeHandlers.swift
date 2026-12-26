import Foundation

private typealias TN = ToolNames
private typealias JS = JSONSchema

nonisolated private protocol XcodeSweepToolHandler: ToolHandler {
    associatedtype SweepPayload: Encodable
    static var sweepAction: String { get }
    static var sweepTimeout: TimeInterval { get }
    var workFolderRoot: URL { get }
    var runner: any XcodebuildRunning { get }
    init(workFolderRoot: URL, runner: any XcodebuildRunning)
    static var aggregate: ([XcodeBuildRunner.SchemeRun], URL, TimeInterval, Int) -> (data: SweepPayload, truncated: Bool) { get }
}

nonisolated extension XcodeSweepToolHandler {
    static var category: ToolCategory { .xcode }
    /// `scheme` is the one argument models send here; the build reads it from the work
    /// folder's settings instead, so the call runs and says why the value was not used.
    static var undeclaredArguments: [String: UndeclaredArgument] {
        ["scheme": .ignored(reason: "the scheme comes from the work folder's settings")]
    }
    static var blockedInDefaultStorage: Bool { true }

    static func makeInstance(dependencies: ToolHandlerDependencies) -> Self {
        Self(workFolderRoot: dependencies.workFolderRoot, runner: SystemXcodebuildRunner())
    }

    /// The gate is taken HERE, around the whole sweep, rather than inside `XcodeBuildRunner`:
    /// `sweep` and `XcodebuildRunning.run` are synchronous by signature, so this `async`
    /// closure is the innermost frame that can suspend. Scheme discovery is inside the
    /// critical section on purpose — `xcodebuild -list` touches the same project state.
    func handle(context: ToolExecutionContext, args: [String: Any]) async -> ToolExecutionResult {
        await runXcodeSweep(
            context: context, args: args, toolName: Self.name,
            workFolderRoot: workFolderRoot, action: Self.sweepAction,
            timeout: Self.sweepTimeout, runner: runner,
            aggregate: Self.aggregate
        )
    }
}

// MARK: - run_xcodebuild

nonisolated struct RunXcodebuildTool: XcodeSweepToolHandler {
    static let name = TN.runXcodebuild
    static let schema = ToolSchema(
        name: TN.runXcodebuild,
        description: "Build the Xcode project.",
        parameters: JS.object(properties: [:])
    )
    static let sweepAction = "build"
    static let sweepTimeout = XcodeBuildRunner.buildTimeout
    static let aggregate = XcodeBuildRunner.aggregateBuild

    let workFolderRoot: URL
    /// No default: see `XcodebuildRunning` for why an inert one cannot exist.
    let runner: any XcodebuildRunning
}

// MARK: - run_xcodetests

nonisolated struct RunXcodetestsTool: XcodeSweepToolHandler {
    static let name = TN.runXcodetests
    static let schema = ToolSchema(
        name: TN.runXcodetests,
        description: "Run the Xcode test suite.",
        parameters: JS.object(properties: [:])
    )
    static let sweepAction = "test"
    static let sweepTimeout = XcodeBuildRunner.testTimeout
    static let aggregate = XcodeBuildRunner.aggregateTests

    let workFolderRoot: URL
    /// No default: see `XcodebuildRunning` for why an inert one cannot exist.
    let runner: any XcodebuildRunning
}

nonisolated private func runXcodeSweep<Data: Encodable>(
    context: ToolExecutionContext,
    args: [String: Any],
    toolName: String,
    workFolderRoot: URL,
    action: String,
    timeout: TimeInterval,
    runner: any XcodebuildRunning,
    aggregate: ([XcodeBuildRunner.SchemeRun], URL, TimeInterval, Int) -> (Data, Bool)
) async -> ToolExecutionResult {
    await ToolErrorHandler.execute(toolName: toolName, args: args) {
        // A `Result`, not a throw: the queue duration must reach the envelope of a
        // cancelled wait or a failed build too, and `ToolErrorHandler.envelope` is the
        // same ladder `execute` would have applied to a throw.
        let (gated, queued) = await XcodeBuildGate.withExclusiveAccess(
            key: context.stepKey
        ) {
            try XcodeBuildRunner.sweep(
                workFolderRoot: workFolderRoot,
                toolName: toolName, args: args,
                action: action,
                timeout: timeout,
                runner: runner
            )
        }
        let outcome: XcodeBuildRunner.SweepOutcome
        switch gated {
        case .failure(let error):
            return ToolErrorHandler.envelope(for: error, toolName: toolName, args: args)
                .withQueuedTime(queued)
        case .success(let swept):
            outcome = swept
        }
        switch outcome {
        case .error(let errorResult):
            return errorResult.withQueuedTime(queued)

        case .swept(let sweep):
            let (data, truncated) = aggregate(
                sweep.runs, workFolderRoot, sweep.duration, XcodeBuildRunner.defaultMaxLogLines
            )
            return makeSuccessResult(
                toolName: toolName, args: args,
                data: data,
                meta: ToolResultMeta(truncated: truncated)
            ).withQueuedTime(queued)
        }
    }
}
