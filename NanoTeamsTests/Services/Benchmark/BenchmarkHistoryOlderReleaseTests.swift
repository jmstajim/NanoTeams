import XCTest

@testable import NanoTeams

/// The benchmark history across a trip to the released 2.0.0 and back (DEBTS Q-20). 2.0.0 is
/// `Release200`: its prune — run after every measurement — and its "Clear history", modelled
/// from the `52e4397a` source.
///
/// The promise: a run on a provider 2.0.0 does not know, and every sample of it, is recorded in
/// files 2.0.0 never opens, so nothing 2.0.0 does to its own history can remove it; this build
/// reads, prunes, deletes and clears both.
final class BenchmarkHistoryOlderReleaseTests: XCTestCase {

    private var directory: URL!
    private var sut: BenchmarkHistoryStore!

    override func setUp() async throws {
        try await super.setUp()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("bench-q20-\(UUID().uuidString)", isDirectory: true)
        sut = BenchmarkHistoryStore(directory: directory)
    }

    override func tearDown() async throws {
        if let directory { try? FileManager.default.removeItem(at: directory) }
        sut = nil
        directory = nil
        try await super.tearDown()
    }

    private func record(_ provider: LLMProvider, at seconds: TimeInterval, samples: Int = 2) -> GenerationBenchmarkRun {
        let run = GenerationBenchmarkRun(
            startedAt: Date(timeIntervalSince1970: seconds),
            provider: provider,
            baseURLString: provider.defaultBaseURL,
            modelName: "\(provider.rawValue)-model",
            requestTimeoutSeconds: 600,
            promptID: "prose-ru-en",
            promptVersion: 1,
            repeats: samples,
            thermalState: BenchmarkThermalState.nominal,
            lowPowerMode: false,
            modelWasResident: true,
            appVersion: "2.1.0")
        sut.append(run: run)
        sut.append(samples: (0..<samples).map { index in
            GenerationBenchmarkSample(
                runID: run.id,
                recordedAt: Date(timeIntervalSince1970: seconds + Double(index)),
                phase: .measured,
                sampleIndex: index,
                inputTokens: 800,
                outputTokens: 400,
                timeToFirstTokenMs: 600,
                generationMs: 10_000,
                prefillMs: 400,
                prefillSource: .serverPromptEval)
        })
        return run
    }

    private func lineCount(_ url: URL) -> Int {
        ((try? String(contentsOf: url, encoding: .utf8)) ?? "")
            .split(separator: "\n", omittingEmptySubsequences: true).count
    }

    // MARK: - Through 2.0.0

    /// RED (before 2026-11-30): the Splash run was a line of `provenance.jsonl` 2.0.0 could not
    /// decode, and its first prune rewrote both files without it and without its samples.
    func testASplashRun_survives200sPrune_withItsSamples() throws {
        let splash = record(.splash, at: 1000)
        _ = record(.lmStudio, at: 2000)
        _ = record(.ollama, at: 3000)

        try Release200.pruneHistory(in: directory, limit: 1)

        XCTAssertEqual(Set(sut.loadRuns().map(\.provider)), [.splash, .ollama], "2.0.0 pruned only its own")
        XCTAssertEqual(sut.loadSamples().filter { $0.runID == splash.id }.count, 2)
        XCTAssertEqual(lineCount(sut.runsURL), 1)
    }

    /// 2.0.0's "Clear history" clears what 2.0.0 shows — its own runs. The Splash runs it never
    /// showed are here when the person returns.
    func testA200Clear_leavesTheRunsItNeverShowed() throws {
        let splash = record(.splash, at: 1000)
        _ = record(.lmStudio, at: 2000)

        try Release200.clearHistory(in: directory)

        XCTAssertEqual(sut.loadRuns().map(\.id), [splash.id])
        XCTAssertEqual(sut.loadSamples().count, 2)
    }

    /// Runs on providers 2.0.0 knows stay in its files, so a person who never measured Splash
    /// shares one history with 2.0.0 exactly as before.
    func testRunsOnProviders200Knows_stayIn200sFiles() {
        _ = record(.lmStudio, at: 1000)
        _ = record(.ollama, at: 2000)

        XCTAssertEqual(lineCount(sut.runsURL), 2)
        XCTAssertEqual(lineCount(sut.samplesURL), 4)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sut.newerProviderRunsURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: sut.newerProviderSamplesURL.path))
    }

    // MARK: - In this build, across both places

    func testLoad_readsBothPlaces_oldestFirst() {
        let a = record(.lmStudio, at: 1000)
        let b = record(.splash, at: 1500)
        let c = record(.ollama, at: 2000)

        XCTAssertEqual(sut.loadRuns().map(\.id), [a.id, b.id, c.id])
        XCTAssertEqual(sut.loadSamples().count, 6)
    }

    /// The limit counts every run this build can read, in either place; the oldest go, with their
    /// samples, from whichever place holds them.
    func testPrune_ranksAcrossBothPlaces() {
        let oldest = record(.splash, at: 1000)
        _ = record(.lmStudio, at: 2000)
        _ = record(.splash, at: 3000)

        sut.prune(limit: 2)

        XCTAssertFalse(sut.loadRuns().contains { $0.id == oldest.id })
        XCTAssertEqual(sut.loadRuns().count, 2)
        XCTAssertFalse(sut.loadSamples().contains { $0.runID == oldest.id })
        XCTAssertEqual(lineCount(sut.newerProviderRunsURL), 1)
        XCTAssertEqual(lineCount(sut.newerProviderSamplesURL), 2)
    }

    func testDelete_removesFromEitherPlace() {
        let lm = record(.lmStudio, at: 1000)
        let splash = record(.splash, at: 2000)
        let kept = record(.ollama, at: 3000)

        XCTAssertEqual(sut.delete(runIDs: [lm.id, splash.id]), .removed)

        XCTAssertEqual(sut.loadRuns().map(\.id), [kept.id])
        XCTAssertEqual(sut.loadSamples().map(\.runID), [kept.id, kept.id])
    }

    func testClear_removesBothPlaces() {
        _ = record(.lmStudio, at: 1000)
        _ = record(.splash, at: 2000)

        XCTAssertEqual(sut.clear(), .removed)

        for url in [sut.runsURL, sut.samplesURL, sut.newerProviderRunsURL, sut.newerProviderSamplesURL] {
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), url.lastPathComponent)
        }
    }

    /// The runs are in two places, so a delete can land in one and fail in the other. It says so,
    /// and the claim is true. RED: report `.nothingWritten` → the screen says nothing was deleted
    /// while the LM Studio run is gone.
    func testDelete_whenTheSecondPlaceResists_saysSomeRunsAreLeft() throws {
        let lm = record(.lmStudio, at: 1000)
        let splash = record(.splash, at: 2000)
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: sut.newerProviderRunsURL.path)
        defer {
            try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: sut.newerProviderRunsURL.path)
        }

        guard case .runsLeftBehind = sut.delete(runIDs: [lm.id, splash.id]) else {
            return XCTFail("expected .runsLeftBehind")
        }
        XCTAssertEqual(sut.loadRuns().map(\.id), [splash.id])
        XCTAssertEqual(sut.loadSamples().map(\.runID), [splash.id, splash.id], "its samples stay with it")
    }

    /// The first place resisting, the second matching nothing: nothing was written.
    func testDelete_whenTheOnlyMatchingPlaceResists_saysNothingWasWritten() throws {
        let lm = record(.lmStudio, at: 1000)
        _ = record(.splash, at: 2000)
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: sut.runsURL.path)
        defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: sut.runsURL.path) }

        guard case .nothingWritten = sut.delete(runIDs: [lm.id]) else {
            return XCTFail("expected .nothingWritten")
        }
        XCTAssertEqual(sut.loadRuns().count, 2)
    }

    /// A run a build from before the split recorded in 2.0.0's file is read where it is.
    func testASplashRunIn200sFile_fromAnUnreleasedBuild_isRead() throws {
        let run = record(.lmStudio, at: 1000)
        let text = try String(contentsOf: sut.runsURL, encoding: .utf8)
            .replacingOccurrences(of: #""provider":"lmStudio""#, with: #""provider":"splash""#)
        try text.write(to: sut.runsURL, atomically: true, encoding: .utf8)

        XCTAssertEqual(sut.loadRuns().map(\.provider), [.splash])
        XCTAssertEqual(sut.loadSamples().map(\.runID), [run.id, run.id])
    }

    /// A still newer build's run in the side file — on a provider this build does not know — is
    /// kept byte for byte by every rewrite here, and its samples with it.
    func testANewerBuildsRunInTheSideFile_isKeptByEveryRewrite() throws {
        let future = #"{"schemaVersion":1,"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","startedAt":"2020-01-01T00:00:00Z","provider":"warpdrive"}"#
        let futureSample = #"{"runID":"6F9619FF-8B86-D011-B42D-00C04FC964FF","sampleIndex":0}"#
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data((future + "\n").utf8).write(to: sut.newerProviderRunsURL)
        try Data((futureSample + "\n").utf8).write(to: sut.newerProviderSamplesURL)
        let old = record(.splash, at: 1000)
        _ = record(.splash, at: 2000)

        sut.prune(limit: 1)
        _ = sut.delete(runIDs: [old.id])

        let runs = try String(contentsOf: sut.newerProviderRunsURL, encoding: .utf8)
        let samples = try String(contentsOf: sut.newerProviderSamplesURL, encoding: .utf8)
        XCTAssertTrue(runs.contains(future), runs)
        XCTAssertTrue(samples.contains(futureSample), samples)
    }

    /// A run this build cannot read still owns samples it CAN read, so prune removes the EVICTED
    /// runs' samples rather than keeping only the survivors'. The test above cannot see that: its
    /// sample line does not decode either, and an undecodable line survives any rewrite.
    /// RED: keep only the survivors' samples → the newer build's measurement goes on the first
    /// prune here.
    func testPrune_keepsTheReadableSamplesOfARunItCannotRead() throws {
        let futureRunID = UUID()
        let future = #"{"schemaVersion":1,"id":"\#(futureRunID.uuidString)","startedAt":"2020-01-01T00:00:00Z","provider":"warpdrive"}"#
        let futureSample = GenerationBenchmarkSample(
            runID: futureRunID,
            recordedAt: Date(timeIntervalSince1970: 1_577_836_800),
            phase: .measured,
            sampleIndex: 0,
            inputTokens: 800,
            outputTokens: 400,
            timeToFirstTokenMs: 600,
            generationMs: 10_000,
            prefillMs: 400,
            prefillSource: .serverPromptEval)
        let sampleLine = try XCTUnwrap(
            String(data: JSONCoderFactory.makeJSONLEncoder().encode(futureSample), encoding: .utf8))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data((future + "\n").utf8).write(to: sut.newerProviderRunsURL)
        try Data((sampleLine + "\n").utf8).write(to: sut.newerProviderSamplesURL)
        _ = record(.splash, at: 1000)
        let kept = record(.splash, at: 2000)

        sut.prune(limit: 1)

        XCTAssertEqual(sut.loadRuns().map(\.id), [kept.id], "the oldest readable run was evicted")
        XCTAssertEqual(sut.loadSamples().filter { $0.runID == futureRunID }.count, 1)
    }
}
